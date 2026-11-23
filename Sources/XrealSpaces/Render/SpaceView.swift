import AppKit
import Metal
import QuartzCore
import simd
import XrealSpacesCore

/// Source of screen textures for the renderer. Called from the render thread: must be thread-safe.
protocol ScreenSource: AnyObject {
    var screenCount: Int { get }
    /// Latest frame plus a sequence number that changes whenever the content changes.
    func frame(for index: Int) -> (CVMetalTexture, MTLTexture, Int)?
    func aspect(for index: Int) -> Double
}

/// NSView backed by a CAMetalLayer that renders the virtual screens in 3D.
/// Rendering runs on a dedicated high-priority thread driven by CAMetalDisplayLink, so menu tracking,
/// timers and window updates on the main thread cannot delay frames.
final class SpaceView: NSView, CAMetalDisplayLinkDelegate {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let dummyTexture: MTLTexture
    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    private var metalLink: CAMetalDisplayLink?
    private var renderThread: Thread?
    private var renderRunning = false
    private let inflight = DispatchSemaphore(value: 2)

    // Shared with the render thread.
    private let configLock = NSLock()
    private weak var _source: ScreenSource?
    private var _layout = ScreenLayout()
    private var _diagonalFOV = 52.0
    private var _poseProvider: ((Double) -> simd_quatd)?
    private var _flat = false
    /// Flat mode: fraction of the canvas width kept free on each side (given the canvas width in px),
    /// and the current horizontal slide of the picture in pixels. Called on the render thread.
    var flatInsetProvider: ((Double) -> Double)?
    var flatPanProvider: (() -> Double)?
    /// Flat side-by-side composition (glasses-anchored mode): no head pose, screens fill the canvas.
    var flat: Bool { get { configLock.withLock { _flat } } set { configLock.withLock { _flat = newValue } } }
    var source: ScreenSource? { get { configLock.withLock { _source } } set { configLock.withLock { _source = newValue } } }
    var layout: ScreenLayout { get { configLock.withLock { _layout } } set { configLock.withLock { _layout = newValue } } }
    var diagonalFOV: Double { get { configLock.withLock { _diagonalFOV } } set { configLock.withLock { _diagonalFOV = newValue } } }
    /// Returns the head orientation to render for a target present time (CACurrentMediaTime clock).
    var poseProvider: ((Double) -> simd_quatd)? { get { configLock.withLock { _poseProvider } } set { configLock.withLock { _poseProvider = newValue } } }
    /// Called on the main thread.
    var onFrameStats: ((_ fps: Double, _ cpuMs: Double) -> Void)?

    // Mouse-drag simulated head pose for the preview window.
    var mouseLook = false
    private var simYaw = 0.0, simPitch = 0.0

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

    private struct MeshKey: Equatable { var layout: ScreenLayout; var count: Int; var aspects: [Double]; var flat: Bool; var canvasAspect: Double; var inset: Double }
    private var meshKey: MeshKey?
    private var meshBuffers: [(MTLBuffer, Int)] = []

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
        pipeline = try device.makeRenderPipelineState(descriptor: desc)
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
        let t = Thread { [weak self] in
            link.add(to: .current, forMode: .default)
            while self?.renderRunning == true {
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

    func stop() {
        renderRunning = false
        metalLink?.isPaused = true
        metalLink = nil
        renderThread = nil
    }

    override var acceptsFirstResponder: Bool { true }
    override func mouseDragged(with event: NSEvent) {
        guard mouseLook else { return }
        simYaw -= Double(event.deltaX) * 0.004
        simPitch = max(-1.2, min(1.2, simPitch - Double(event.deltaY) * 0.004))
    }

    private func simulatedPose() -> simd_quatd {
        simd_quatd(angle: simYaw, axis: SIMD3(0, 1, 0)) * simd_quatd(angle: simPitch, axis: SIMD3(1, 0, 0))
    }

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        render(drawable: update.drawable, targetTime: update.targetPresentationTimestamp)
    }

    private func render(drawable: CAMetalDrawable, targetTime: CFTimeInterval) {
        guard inflight.wait(timeout: .now() + 0.004) == .success else { return }
        guard let cmd = queue.makeCommandBuffer() else { inflight.signal(); return }
        let (source, layout, diagonalFOV, poseProvider, flat) = configLock.withLock { (_source, _layout, _diagonalFOV, _poseProvider, _flat) }
        let size = CGSize(width: drawable.texture.width, height: drawable.texture.height)

        // Refresh mipmapped copies of any screen whose content changed (GPU blit + mip generation).
        var held: [CVMetalTexture] = []
        let count = source?.screenCount ?? 2
        var screenTextures: [MTLTexture?] = []
        for i in 0..<count {
            guard let f = source?.frame(for: i) else { screenTextures.append(nil); continue }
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
            screenTextures.append(entry?.texture)
        }

        // Late latching: wait until just before the frame is due, then read the freshest head pose.
        let latchAt = targetTime - poseLeadTime - 0.002
        let wait = latchAt - CACurrentMediaTime()
        if wait > 0, wait < 0.012 { Thread.sleep(forTimeInterval: wait) }
        let t0 = CACurrentMediaTime()
        let orientation = mouseLook ? simulatedPose() : (poseProvider?(targetTime) ?? simd_quatd(ix: 0, iy: 0, iz: 0, r: 1))
        let aspect = Double(size.width / max(size.height, 1))
        let proj = Projection.perspective(fovY: Projection.verticalFOV(diagonal: diagonalFOV * .pi / 180, aspect: aspect), aspect: aspect)
        var vp = flat ? matrix_identity_float4x4 : proj * Projection.view(orientation: orientation)
        if flat, let pan = flatPanProvider?(), pan != 0 {
            vp.columns.3.x = Float(pan * 2 / Double(size.width))    // slide in NDC
        }
        let inset = flat ? (flatInsetProvider?(Double(size.width)) ?? 0) : 0

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)  // black = transparent on the glasses
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { inflight.signal(); return }
        enc.setRenderPipelineState(pipeline)

        let key = MeshKey(layout: layout, count: count, aspects: (0..<count).map { source?.aspect(for: $0) ?? 9.0 / 16 },
                          flat: flat, canvasAspect: aspect, inset: inset)
        if key != meshKey {
            meshKey = key
            let flatMeshes = flat ? FlatLayout.sideBySide(aspects: key.aspects, canvasAspect: aspect, inset: inset) : []
            meshBuffers = (0..<count).compactMap { i in
                let mesh = flat ? flatMeshes[i] : layout.mesh(index: i, count: count, aspect: key.aspects[i])
                return mesh.withUnsafeBytes { raw in
                    device.makeBuffer(bytes: raw.baseAddress!, length: raw.count, options: .storageModeShared).map { ($0, mesh.count) }
                }
            }
        }
        enc.setFragmentSamplerState(sampler, index: 0)
        for (i, (buffer, vertexCount)) in meshBuffers.enumerated() {
            let tex = i < screenTextures.count ? screenTextures[i] : nil
            var u = Uniforms(mvp: vp, tint: SIMD4(1, 1, 1, 1), edgeSoftness: 0.004, hasTexture: tex == nil ? 0 : 1)
            enc.setVertexBuffer(buffer, offset: 0, index: 0)
            enc.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
            enc.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
            enc.setFragmentTexture(tex ?? dummyTexture, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: vertexCount)
        }
        enc.endEncoding()
        let sem = inflight
        cmd.addCompletedHandler { _ in
            _ = held   // keep captured textures alive until the GPU is done
            sem.signal()
        }
        cmd.present(drawable)
        cmd.commit()

        cpuAccum += CACurrentMediaTime() - t0
        frameCounter += 1
        let now = CACurrentMediaTime()
        if now - statsStart >= 5 {
            let fps = Double(frameCounter) / (now - statsStart), cpu = cpuAccum / Double(frameCounter) * 1000
            DispatchQueue.main.async { [weak self] in self?.onFrameStats?(fps, cpu) }
            frameCounter = 0; cpuAccum = 0; statsStart = now
        }
    }
}

/// Must match `Uniforms` in Shaders.swift.
struct Uniforms {
    var mvp: simd_float4x4
    var tint: SIMD4<Float>
    var edgeSoftness: Float
    var hasTexture: Int32
}
