import AppKit
import Metal
import QuartzCore
import simd
import XrealSpacesCore

/// Source of screen textures for the renderer. Called from the render thread: must be thread-safe.
protocol TextureSource: AnyObject {
    var screenCount: Int { get }
    /// Latest frame plus a sequence number that changes whenever the content changes.
    func frame(for index: Int) -> (CVMetalTexture, MTLTexture, Int)?
    func aspect(for index: Int) -> Double
}

/// NSView backed by a CAMetalLayer that renders the space: placed screens, handles, the space pointer
/// and (in the preview) a room grid. Rendering runs on a dedicated high-priority thread driven by
/// CAMetalDisplayLink, so menu tracking, timers and window updates on the main thread cannot delay frames.
final class SpaceView: NSView, CAMetalDisplayLinkDelegate {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let solidPipeline: MTLRenderPipelineState
    private let dummyTexture: MTLTexture
    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    private var metalLink: CAMetalDisplayLink?
    private var renderThread: Thread?
    private var renderRunning = false
    nonisolated(unsafe) private var renderGeneration = 0
    /// When the display link last asked for a frame (a watchdog restarts it if it goes quiet).
    nonisolated(unsafe) private(set) var lastFrameTime = CACurrentMediaTime()
    private let inflight = DispatchSemaphore(value: 2)

    // Shared with the render thread.
    private let configLock = NSLock()
    private weak var _source: TextureSource?
    private var _diagonalFOV = 52.0
    private var _poseProvider: ((Double) -> simd_quatd)?
    private var _sceneProvider: ((Double) -> SceneState)?
    var source: TextureSource? { get { configLock.withLock { _source } } set { configLock.withLock { _source = newValue } } }
    var diagonalFOV: Double { get { configLock.withLock { _diagonalFOV } } set { configLock.withLock { _diagonalFOV = newValue } } }
    /// Head orientation for a target present time (CACurrentMediaTime clock).
    var poseProvider: ((Double) -> simd_quatd)? { get { configLock.withLock { _poseProvider } } set { configLock.withLock { _poseProvider = newValue } } }
    /// What to draw for a target present time. Must be cheap and thread-safe.
    var sceneProvider: ((Double) -> SceneState)? { get { configLock.withLock { _sceneProvider } } set { configLock.withLock { _sceneProvider = newValue } } }
    /// Called on the main thread.
    var onFrameStats: ((_ fps: Double, _ cpuMs: Double) -> Void)?

    /// Host render: the picture spans exactly these half-angle tangents (the glasses place each pixel at the
    /// angle the frame's record says), and `hostRecord` gives the record row (BGRA, drawable width) for the
    /// head orientation the frame was drawn from; it is written over the frame's top two rows.
    private var _hostTangents: (x: Double, y: Double)?
    private var _hostRecord: ((simd_quatd, Int) -> [UInt8]?)?
    /// Called after a record self-check: (decoded exactly, drawable width, height).
    var onRecordCheck: ((Bool, Int, Int) -> Void)?
    private var recordChecks = 0
    var hostTangents: (x: Double, y: Double)? { get { configLock.withLock { _hostTangents } } set { configLock.withLock { _hostTangents = newValue } } }
    var hostRecord: ((simd_quatd, Int) -> [UInt8]?)? {
        get { configLock.withLock { _hostRecord } }
        set {
            configLock.withLock { _hostRecord = newValue }
            metalLayer.framebufferOnly = newValue == nil      // the record is blitted into the drawable
        }
    }
    /// Mouse/keyboard events forwarded to the owner (preview window interaction).
    weak var inputDelegate: SpaceViewInputDelegate?

    /// Mipmapped copies of the captured screens (render thread only). Minifying ~2x without mipmaps
    /// makes text shimmer under sub-pixel head motion.
    private var mipTextures: [Int: (texture: MTLTexture, seq: Int)] = [:]
    private lazy var sampler: MTLSamplerState = {
        let d = MTLSamplerDescriptor()
        d.minFilter = .linear; d.magFilter = .linear; d.mipFilter = .linear
        d.maxAnisotropy = 8
        d.sAddressMode = .clampToEdge; d.tAddressMode = .clampToEdge
        return device.makeSamplerState(descriptor: d)!
    }()
    /// Sample the head pose this long before the frame's present time (late latching).
    var poseLeadTime = 0.003

    private struct MeshKey: Equatable { var placement: ScreenPlacement; var aspect: Double }
    private var meshCache: [UUID: (key: MeshKey, buffer: MTLBuffer, count: Int)] = [:]
    private lazy var gridBuffer: (MTLBuffer, Int)? = {
        let g = OverlayGeometry.referenceSphere()
        return g.withUnsafeBytes { raw in device.makeBuffer(bytes: raw.baseAddress!, length: raw.count, options: .storageModeShared).map { ($0, g.count) } }
    }()

    /// Measured delay between the frame's target time and when it was actually presented (s), averaged.
    private let presentLock = NSLock()
    private var presentDelaySum = 0.0, presentDelayCount = 0, presentDelayMax = 0.0
    private var lateFrames = 0
    private var gpuSum = 0.0, gpuMax = 0.0, gpuCount = 0, blitFrames = 0
    /// Called (main thread) every 5 s with (mean present delay, max, late-frame count).
    var onPresentStats: ((_ meanMs: Double, _ maxMs: Double, _ late: Int) -> Void)?

    static let samples = 4
    /// Screen corner radius as a fraction of its width (visionOS-like soft corners).
    static let cornerRadius: Float = 0.018
    private var msaa: MTLTexture?
    private var frameCounter = 0
    private var statsStart = CACurrentMediaTime()
    private var cpuAccum = 0.0

    init(frame: NSRect, device: MTLDevice) throws {
        self.device = device
        guard let q = device.makeCommandQueue() else { throw NSError(domain: "SpaceView", code: 1) }
        queue = q
        let lib = try device.makeLibrary(source: shaderSource, options: nil)
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = lib.makeFunction(name: "screen_vertex")
        desc.fragmentFunction = lib.makeFunction(name: "screen_fragment")
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        desc.rasterSampleCount = Self.samples
        desc.colorAttachments[0].isBlendingEnabled = true          // premultiplied: rounded, anti-aliased edges
        desc.colorAttachments[0].sourceRGBBlendFactor = .one
        desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        desc.colorAttachments[0].sourceAlphaBlendFactor = .one
        desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        pipeline = try device.makeRenderPipelineState(descriptor: desc)
        let sd = MTLRenderPipelineDescriptor()
        sd.vertexFunction = lib.makeFunction(name: "solid_vertex")
        sd.fragmentFunction = lib.makeFunction(name: "solid_fragment")
        sd.colorAttachments[0].pixelFormat = .bgra8Unorm
        sd.rasterSampleCount = Self.samples
        sd.colorAttachments[0].isBlendingEnabled = true
        sd.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        sd.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        solidPipeline = try device.makeRenderPipelineState(descriptor: sd)
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
        dummyTexture = device.makeTexture(descriptor: td)!
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func makeBackingLayer() -> CALayer {
        let l = CAMetalLayer()
        l.device = device
        l.pixelFormat = .bgra8Unorm
        l.framebufferOnly = true
        l.maximumDrawableCount = 3
        l.displaySyncEnabled = true
        l.isOpaque = true
        l.colorspace = nil      // no colour matching: host render's record must reach the glasses as pure black/white
        return l
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stop()
        guard window != nil else { return }
        updateDrawableSize()
        startRenderThread()
    }

    private func startRenderThread() {
        let link = CAMetalDisplayLink(metalLayer: metalLayer)
        link.delegate = self
        link.preferredFrameLatency = 1          // lowest latency: present on the next vsync
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        metalLink = link
        renderRunning = true
        renderGeneration += 1
        let gen = renderGeneration
        lastFrameTime = CACurrentMediaTime()
        let t = Thread { [weak self] in
            link.add(to: .current, forMode: .default)
            while self?.renderRunning == true, self?.renderGeneration == gen {
                _ = RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.25))
            }
            link.invalidate()
        }
        t.name = "xreal.render"
        t.qualityOfService = .userInteractive
        renderThread = t
        t.start()
    }

    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); updateDrawableSize() }
    override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); updateDrawableSize() }

    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? 1
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
    }

    /// A fresh display link (macOS sometimes stops asking for frames, e.g. around Space switches).
    func restartRendering() {
        metalLink?.isPaused = true
        startRenderThread()                                  // the old thread sees a new generation and ends
    }

    func stop() {
        renderRunning = false
        metalLink?.isPaused = true
        metalLink = nil
        renderThread = nil
    }

    // MARK: Input (preview window)
    override var acceptsFirstResponder: Bool { true }
    override func mouseMoved(with event: NSEvent) { inputDelegate?.spaceView(self, mouse: event, phase: .moved) }
    override func mouseDown(with event: NSEvent) { inputDelegate?.spaceView(self, mouse: event, phase: .down) }
    override func mouseDragged(with event: NSEvent) { inputDelegate?.spaceView(self, mouse: event, phase: .dragged) }
    override func mouseUp(with event: NSEvent) { inputDelegate?.spaceView(self, mouse: event, phase: .up) }
    override func scrollWheel(with event: NSEvent) { inputDelegate?.spaceView(self, scroll: event) }
    override func keyDown(with event: NSEvent) {
        if inputDelegate?.spaceView(self, key: event) != true { super.keyDown(with: event) }
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    /// Projection used by the renderer (exposed so input code can turn view points into rays).
    func projection(aspect: Double) -> simd_float4x4 {
        if let t = hostTangents { return Projection.perspective(fovY: 2 * atan(t.y), aspect: t.x / t.y) }
        return Projection.perspective(fovY: Projection.verticalFOV(diagonal: diagonalFOV * .pi / 180, aspect: aspect), aspect: aspect)
    }

    // MARK: Rendering
    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        lastFrameTime = CACurrentMediaTime()
        render(drawable: update.drawable, targetTime: update.targetPresentationTimestamp)
    }

    /// A flat quad mesh for chrome and panels (small: rebuilt per frame).
    private func quad(_ p: ScreenPlacement, aspect: Double) -> (MTLBuffer, Int)? {
        var flat = p
        flat.curvature = 0
        let m = flat.mesh(aspect: aspect, segments: 1)
        return makeBuffer(m).map { ($0, m.count) }
    }

    private func drawChrome(_ c: SceneChrome, enc: MTLRenderCommandEncoder, mvp: simd_float4x4) {
        guard let b = quad(c.placement, aspect: c.aspect) else { return }
        var u: Uniforms
        switch c.shape {
        case .fill(let r): u = Uniforms(mvp: mvp, tint: c.color, radius: r, aspect: Float(c.aspect), hasTexture: 2)
        case .outline(let r): u = Uniforms(mvp: mvp, tint: c.color, radius: r, aspect: Float(c.aspect), hasTexture: 4)
        case .cornerArc(let side): u = Uniforms(mvp: mvp, tint: c.color, radius: 0.30, aspect: 1, hasTexture: 3, pad: Int32(side))
        }
        enc.setRenderPipelineState(pipeline)
        enc.setVertexBuffer(b.0, offset: 0, index: 0)
        enc.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
        enc.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
        enc.setFragmentTexture(dummyTexture, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: b.1)
    }

    private func makeBuffer<T>(_ items: [T]) -> MTLBuffer? {
        guard !items.isEmpty else { return nil }
        return items.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }
    }

    private func render(drawable: CAMetalDrawable, targetTime: CFTimeInterval) {
        guard inflight.wait(timeout: .now() + 0.004) == .success else { return }
        guard let cmd = queue.makeCommandBuffer() else { inflight.signal(); return }
        let (source, poseProvider, sceneProvider) = configLock.withLock { (_source, _poseProvider, _sceneProvider) }
        let size = CGSize(width: drawable.texture.width, height: drawable.texture.height)

        // Refresh mipmapped copies of any screen whose content changed (GPU blit + mip generation).
        var held: [CVMetalTexture] = []
        let textureCount = source?.screenCount ?? 0
        var textures: [MTLTexture?] = []
        for i in 0..<textureCount {
            guard let f = source?.frame(for: i) else { textures.append(nil); continue }
            let src = f.1
            var entry = mipTextures[i]
            if entry == nil || entry!.texture.width != src.width || entry!.texture.height != src.height {
                let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: src.width, height: src.height, mipmapped: true)
                d.usage = [.shaderRead]
                d.storageMode = .private
                entry = device.makeTexture(descriptor: d).map { ($0, -1) }
            }
            if var e = entry, e.seq != f.2, let blit = cmd.makeBlitCommandEncoder() {
                blit.copy(from: src, sourceSlice: 0, sourceLevel: 0, to: e.texture, destinationSlice: 0, destinationLevel: 0, sliceCount: 1, levelCount: 1)
                blit.generateMipmaps(for: e.texture)
                blit.endEncoding()
                held.append(f.0)
                e.seq = f.2
                entry = e
            }
            mipTextures[i] = entry
            textures.append(entry?.texture)
        }

        // Late latching: wait until just before the frame is due, then read the freshest head pose.
        let latchAt = targetTime - poseLeadTime - 0.002
        let wait = latchAt - CACurrentMediaTime()
        if wait > 0, wait < 0.012 { Thread.sleep(forTimeInterval: wait) }
        let t0 = CACurrentMediaTime()
        let scene = sceneProvider?(targetTime) ?? SceneState()
        let head = scene.headOverride ?? poseProvider?(targetTime) ?? simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
        let aspect = Double(size.width / max(size.height, 1))
        let viewProj: simd_float4x4
        if let cam = scene.cameraView {
            viewProj = Projection.perspective(fovY: scene.cameraFOV * .pi / 180, aspect: aspect) * cam
        } else {
            viewProj = projection(aspect: aspect) * Projection.view(orientation: head)
        }
        let anchored = viewProj * simd_float4x4(simd_quatf(vector: SIMD4<Float>(scene.anchorRotation.vector)))

        let pass = MTLRenderPassDescriptor()
        // 4× multisampling, resolved into the drawable: smooth edges on every shape and line.
        let w = drawable.texture.width, h = drawable.texture.height
        if msaa == nil || msaa!.width != w || msaa!.height != h {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
            d.textureType = .type2DMultisample
            d.sampleCount = Self.samples
            d.usage = .renderTarget
            d.storageMode = .private
            msaa = device.makeTexture(descriptor: d)
        }
        pass.colorAttachments[0].texture = msaa
        pass.colorAttachments[0].resolveTexture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .multisampleResolve
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)  // black = transparent on the glasses
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { inflight.signal(); return }

        // Room grid (preview / simulator): locked to the real world, so it uses the true head only.
        if scene.roomGrid, let (grid, n) = gridBuffer {
            enc.setRenderPipelineState(solidPipeline)
            var m = viewProj
            enc.setVertexBuffer(grid, offset: 0, index: 0)
            enc.setVertexBytes(&m, length: MemoryLayout<simd_float4x4>.stride, index: 1)
            enc.drawPrimitives(type: .line, vertexStart: 0, vertexCount: n)
        }

        // Head marker (overview camera): the glasses' field of view.
        if let h = scene.headMarker, let b = makeBuffer(OverlayGeometry.viewFrustum(head: h)) {
            enc.setRenderPipelineState(solidPipeline)
            var m = viewProj
            enc.setVertexBuffer(b, offset: 0, index: 0)
            enc.setVertexBytes(&m, length: MemoryLayout<simd_float4x4>.stride, index: 1)
            enc.drawPrimitives(type: .line, vertexStart: 0, vertexCount: b.length / MemoryLayout<ColoredVertex>.stride)
        }

        enc.setRenderPipelineState(pipeline)
        enc.setFragmentSamplerState(sampler, index: 0)
        do {
            for s in scene.screens {
                let tex = s.textureIndex < textures.count ? textures[s.textureIndex] : nil
                let a = (s.textureIndex < textureCount ? source?.aspect(for: s.textureIndex) : nil) ?? s.aspect
                let key = MeshKey(placement: s.placement, aspect: a)
                if meshCache[s.placement.id]?.key != key {
                    let mesh = s.placement.mesh(aspect: a)
                    if let b = makeBuffer(mesh) { meshCache[s.placement.id] = (key, b, mesh.count) }
                }
                guard let m = meshCache[s.placement.id] else { continue }
                var u = Uniforms(mvp: anchored, tint: SIMD4(1, 1, 1, s.alpha), radius: Self.cornerRadius, aspect: Float(a),
                                 hasTexture: tex == nil ? 0 : 1)
                enc.setVertexBuffer(m.buffer, offset: 0, index: 0)
                enc.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
                enc.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
                enc.setFragmentTexture(tex ?? dummyTexture, index: 0)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: m.count)
            }
            if meshCache.count > scene.screens.count * 2 + 8 {
                let live = Set(scene.screens.map(\.placement.id))
                meshCache = meshCache.filter { live.contains($0.key) }
            }

            // Arrange layer: chrome (slot ghosts, window bars, close buttons, corner arcs), panels, pointer.
            for c in scene.chrome { drawChrome(c, enc: enc, mvp: anchored) }
            for p in scene.panels {
                guard let b = quad(p.placement, aspect: p.aspect) else { continue }
                var u = Uniforms(mvp: anchored, tint: SIMD4(1, 1, 1, 1), radius: p.radius, aspect: Float(p.aspect), hasTexture: 1, pad: 1)
                enc.setVertexBuffer(b.0, offset: 0, index: 0)
                enc.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
                enc.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
                enc.setFragmentTexture(p.texture, index: 0)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: b.1)
            }
            if let dot = scene.pointerDot { drawChrome(dot, enc: enc, mvp: anchored) }
            if let p = scene.macPointer, let b = quad(p.placement, aspect: p.aspect) {
                var u = Uniforms(mvp: anchored, tint: SIMD4(1, 1, 1, 1), radius: 0, aspect: Float(p.aspect), hasTexture: 1, pad: 1)
                enc.setVertexBuffer(b.0, offset: 0, index: 0)
                enc.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
                enc.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
                enc.setFragmentTexture(p.texture, index: 0)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: b.1)
            }
        }
        enc.endEncoding()
        // Host render: the pose this frame was drawn from, as the record over the top two rows.
        if let record = configLock.withLock({ _hostRecord }), scene.cameraView == nil,
           let row = record(head, drawable.texture.width), row.count == drawable.texture.width * 4,
           let buf = device.makeBuffer(bytes: row + row, length: row.count * 2, options: .storageModeShared),
           let blit = cmd.makeBlitCommandEncoder() {
            let w = drawable.texture.width
            blit.copy(from: buf, sourceOffset: 0, sourceBytesPerRow: w * 4, sourceBytesPerImage: w * 4 * 2,
                      sourceSize: MTLSize(width: w, height: 2, depth: 1), to: drawable.texture,
                      destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.endEncoding()
            // Self-check now and then: read the drawn row back and decode it (proves our half of the path).
            recordChecks += 1
            if recordChecks % 600 == 10, let check = device.makeBuffer(length: w * 4, options: .storageModeShared),
               let rb = cmd.makeBlitCommandEncoder() {
                rb.copy(from: drawable.texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 1, z: 0),
                        sourceSize: MTLSize(width: w, height: 1, depth: 1), to: check, destinationOffset: 0,
                        destinationBytesPerRow: w * 4, destinationBytesPerImage: w * 4)
                rb.endEncoding()
                let expected = row
                cmd.addCompletedHandler { [weak self] _ in
                    let p = check.contents().bindMemory(to: UInt8.self, capacity: w * 4)
                    let got = (0..<w).map { p[$0 * 4 + 1] > 127 ? UInt8(1) : 0 }
                    let want = (0..<w).map { expected[$0 * 4] > 127 ? UInt8(1) : 0 }
                    let ok = got == want && HostRender.decode(bits: got) != nil
                    self?.onRecordCheck?(ok, w, drawable.texture.height)
                }
            }
        }
        let sem = inflight
        let blitted = !held.isEmpty
        cmd.addCompletedHandler { [weak self] cb in
            _ = held   // keep captured textures alive until the GPU is done
            sem.signal()
            let gpu = cb.gpuEndTime - cb.gpuStartTime
            if let self, gpu > 0 {
                self.presentLock.withLock {
                    self.gpuSum += gpu; self.gpuCount += 1; self.gpuMax = max(self.gpuMax, gpu)
                    if blitted { self.blitFrames += 1 }
                }
            }
        }
        // Measure when the frame really reached the display (macOS may add a compositor frame).
        let target = targetTime
        drawable.addPresentedHandler { [weak self] d in
            guard let self, d.presentedTime > 0 else { return }
            let delay = d.presentedTime - target
            self.presentLock.withLock {
                self.presentDelaySum += delay; self.presentDelayCount += 1
                self.presentDelayMax = max(self.presentDelayMax, delay)
                if delay > 0.004 { self.lateFrames += 1 }
            }
        }
        cmd.present(drawable)
        cmd.commit()

        cpuAccum += CACurrentMediaTime() - t0
        frameCounter += 1
        let now = CACurrentMediaTime()
        if now - statsStart >= 5 {
            let fps = Double(frameCounter) / (now - statsStart), cpu = cpuAccum / Double(frameCounter) * 1000
            DispatchQueue.main.async { [weak self] in self?.onFrameStats?(fps, cpu) }
            let (mean, mx, late, gMean, gMax, blits) = presentLock.withLock { () -> (Double, Double, Int, Double, Double, Int) in
                defer { presentDelaySum = 0; presentDelayCount = 0; presentDelayMax = 0; lateFrames = 0; gpuSum = 0; gpuMax = 0; gpuCount = 0; blitFrames = 0 }
                return (presentDelayCount > 0 ? presentDelaySum / Double(presentDelayCount) : 0, presentDelayMax, lateFrames,
                        gpuCount > 0 ? gpuSum / Double(gpuCount) : 0, gpuMax, blitFrames)
            }
            DispatchQueue.main.async { [weak self] in
                self?.onPresentStats?(mean * 1000, mx * 1000, late)
                Log.info("render", String(format: "GPU per frame: mean %.2f ms, max %.2f ms; frames with texture updates: %d", gMean * 1000, gMax * 1000, blits))
            }
            frameCounter = 0; cpuAccum = 0; statsStart = now
        }
    }
}

enum MousePhase { case moved, down, dragged, up }

/// Receives input from a SpaceView (used by the preview window / virtual glasses).
protocol SpaceViewInputDelegate: AnyObject {
    func spaceView(_ view: SpaceView, mouse event: NSEvent, phase: MousePhase)
    func spaceView(_ view: SpaceView, scroll event: NSEvent)
    /// Return true if handled.
    func spaceView(_ view: SpaceView, key event: NSEvent) -> Bool
}

/// Must match `Uniforms` in Shaders.swift.
struct Uniforms {
    var mvp: simd_float4x4
    var tint: SIMD4<Float>
    /// Corner radius as a fraction of the screen's width; content aspect (height / width).
    var radius: Float
    var aspect: Float
    var hasTexture: Int32
    var pad: Int32 = 0
}
