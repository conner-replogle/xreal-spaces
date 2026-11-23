import AppKit
import Metal
import QuartzCore
import simd
import XrealSpacesCore

/// Source of screen textures for the renderer.
protocol ScreenSource: AnyObject {
    var screenCount: Int { get }
    func frame(for index: Int) -> (CVMetalTexture, MTLTexture)?
    func aspect(for index: Int) -> Double
}

/// NSView backed by a CAMetalLayer that renders the virtual screens in 3D, driven by CADisplayLink.
final class SpaceView: NSView {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let dummyTexture: MTLTexture
    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    private var displayLink: CADisplayLink?
    private let inflight = DispatchSemaphore(value: 2)

    weak var source: ScreenSource?
    var layout = ScreenLayout()
    var diagonalFOV = 52.0
    /// Returns the head orientation to render for a target present time (CACurrentMediaTime clock).
    var poseProvider: ((Double) -> simd_quatd)?
    var onFrameStats: ((_ fps: Double, _ cpuMs: Double) -> Void)?

    // Mouse-drag simulated head pose for the preview window.
    var mouseLook = false
    private var simYaw = 0.0, simPitch = 0.0

    private struct MeshKey: Equatable { var layout: ScreenLayout; var count: Int; var aspects: [Double] }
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
        displayLink?.invalidate()
        displayLink = nil
        guard window != nil else { return }
        let link = displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
        updateDrawableSize()
    }

    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); updateDrawableSize() }
    override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); updateDrawableSize() }

    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? 1
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
    }

    func stop() {
        displayLink?.invalidate()
        displayLink = nil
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

    @objc private func tick(_ link: CADisplayLink) {
        let t0 = CACurrentMediaTime()
        guard inflight.wait(timeout: .now()) == .success else { return }
        guard let drawable = metalLayer.nextDrawable(), let cmd = queue.makeCommandBuffer() else {
            inflight.signal(); return
        }
        let size = metalLayer.drawableSize
        let orientation = mouseLook ? simulatedPose() : (poseProvider?(link.targetTimestamp) ?? simd_quatd(ix: 0, iy: 0, iz: 0, r: 1))
        let aspect = Double(size.width / max(size.height, 1))
        let proj = Projection.perspective(fovY: Projection.verticalFOV(diagonal: diagonalFOV * .pi / 180, aspect: aspect), aspect: aspect)
        let vp = proj * Projection.view(orientation: orientation)

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)  // black = transparent on the glasses
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { inflight.signal(); return }
        enc.setRenderPipelineState(pipeline)

        var held: [CVMetalTexture] = []
        let count = source?.screenCount ?? 2
        let key = MeshKey(layout: layout, count: count, aspects: (0..<count).map { source?.aspect(for: $0) ?? 9.0 / 16 })
        if key != meshKey {
            meshKey = key
            meshBuffers = (0..<count).compactMap { i in
                let mesh = layout.mesh(index: i, count: count, aspect: key.aspects[i])
                return mesh.withUnsafeBytes { raw in
                    device.makeBuffer(bytes: raw.baseAddress!, length: raw.count, options: .storageModeShared).map { ($0, mesh.count) }
                }
            }
        }
        for (i, (buffer, vertexCount)) in meshBuffers.enumerated() {
            let frame = source?.frame(for: i)
            if let f = frame { held.append(f.0) }
            var u = Uniforms(mvp: vp, tint: SIMD4(1, 1, 1, 1), edgeSoftness: 0.004, hasTexture: frame == nil ? 0 : 1)
            enc.setVertexBuffer(buffer, offset: 0, index: 0)
            enc.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
            enc.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
            enc.setFragmentTexture(frame?.1 ?? dummyTexture, index: 0)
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
            onFrameStats?(Double(frameCounter) / (now - statsStart), cpuAccum / Double(frameCounter) * 1000)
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
