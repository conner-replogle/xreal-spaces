import AppKit
import simd
import XrealSpacesCore

/// "Virtual Glasses": an interactive viewer of the whole software state without the glasses.
///
/// - Camera: what the glasses would show (first person), or an overview from behind the viewer.
/// - Head: mouse/keyboard, the real glasses' tracking, or simulated motion played through the real
///   tracker (`PipelineSimulator`), where the world-locked grid shows the truth and the screens show what
///   our tracking would draw — jitter, swim and drift become visible.
/// - Interaction: the same space pointer, handles and drags as on the glasses.
@MainActor
final class PreviewController: NSObject, NSWindowDelegate, SpaceViewInputDelegate {
    enum CameraMode: Int { case glasses, overview }
    enum HeadMode: Equatable {
        case mouse, glasses
        case simulated(MotionScenario.Kind)
    }

    var onClose: (() -> Void)?
    var onResetLayout: (() -> Void)?
    private let space: SpaceController
    private let tracker: HeadTracker
    private let settingsProvider: () -> Settings?
    private var window: NSWindow!
    private var view: SpaceView!
    private let hud = NSTextField(labelWithString: "")
    private var hudTimer: Timer?

    // Render-thread state (lock protected).
    private struct RenderState {
        var camera = CameraMode.glasses
        var headMode = HeadMode.mouse
        var manual = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
        var orbitYaw = 20.0, orbitPitch = 18.0, orbitDistance = 3.2
        var frames: [PipelineSimulator.FrameRecord] = []
        /// Smoothed true head per frame: the viewer's camera, so the world looks steady (as you perceive it)
        /// and only our tracking error moves the screens.
        var cameraPath: [simd_quatd] = []
        var errorGain = 1.0
        var playStart = CACurrentMediaTime()
        var speed = 1.0
        var paused = false
        var pausedAt = 0.0
        var roomGrid = true
    }
    private let lock = NSLock()
    nonisolated(unsafe) private var rs = RenderState()

    // Main-thread interaction state.
    private var manualYaw = 0.0, manualPitch = 0.0
    private var lookDrag: NSPoint?
    private var handleDrag = false
    private var simMetrics: AnchorMetrics?
    private var simStatus = ""
    private var lastMouse: NSPoint?

    init(space: SpaceController, device: MTLDevice, source: TextureSource, tracker: HeadTracker, settings: @escaping () -> Settings?) {
        self.space = space
        self.tracker = tracker
        self.settingsProvider = settings
        super.init()
        let rect = NSRect(x: 0, y: 0, width: 1440, height: 900)
        window = NSWindow(contentRect: rect, styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "XREAL Spaces — Virtual Glasses"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.minSize = NSSize(width: 800, height: 520)

        let container = NSView(frame: rect)
        view = try! SpaceView(frame: rect, device: device)
        view.source = source
        view.inputDelegate = self
        view.autoresizingMask = [.width, .height]
        view.sceneProvider = { [weak self] t in self?.scene(at: t) ?? SceneState() }
        view.poseProvider = { [tracker] t in tracker.pose(at: t + 0.02).predicted }
        if CommandLine.arguments.contains("--host-render-selftest") {
            // Draws host render's frame record into the viewer too, and checks it reads back exactly.
            let counter = FrameCounter()
            view.hostRecord = { q, width in
                HostRender.recordRow(HostRender.xyzw(q), tanX: 0.3855, tanY: 0.2409, poseNs: 0, frame: counter.next(), named: true, width: width)
            }
            view.onRecordCheck = { ok, w, h in Log.info("hostrender", "viewer record check: \(ok ? "decodes exactly" : "FAILED") (\(w)x\(h))") }
        }
        container.addSubview(view)

        hud.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        hud.textColor = NSColor(white: 0.92, alpha: 1)
        hud.backgroundColor = NSColor(white: 0, alpha: 0.55)
        hud.drawsBackground = true
        hud.isBezeled = false
        hud.maximumNumberOfLines = 0
        hud.frame = NSRect(x: 12, y: rect.height - 12 - 300, width: 470, height: 300)
        hud.autoresizingMask = [.minYMargin]
        container.addSubview(hud)

        let bar = makeToolbar()
        bar.frame = NSRect(x: 0, y: 0, width: rect.width, height: 40)
        bar.autoresizingMask = [.width]
        container.addSubview(bar)
        view.frame = NSRect(x: 0, y: 40, width: rect.width, height: rect.height - 40)
        window.contentView = container
        space.alwaysShowHandles = true

        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refreshHUD() } }
        RunLoop.main.add(t, forMode: .common)
        hudTimer = t
    }

    func show() {
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        NSApp.activate()
    }

    func windowWillClose(_ notification: Notification) {
        hudTimer?.invalidate()
        view.stop()
        space.alwaysShowHandles = false
        space.pointer(ray: nil)
        onClose?()
    }

    // MARK: Head

    /// True when this window drives the head (mouse or simulation) rather than the real glasses.
    var isUsingSimulatedHead: Bool { lock.withLock { rs.headMode != .glasses } }

    /// The head pose for see-through / look-to-focus (main thread).
    var headPose: simd_quatd { headAndAnchor(at: CACurrentMediaTime()).head }

    /// Head pose the view is drawn from, and the rotation applied to anchored content (simulation error).
    nonisolated private func headAndAnchor(at t: Double) -> (head: simd_quatd, anchor: simd_quatd) {
        let s = lock.withLock { rs }
        switch s.headMode {
        case .mouse: return (s.manual, simd_quatd(ix: 0, iy: 0, iz: 0, r: 1))
        case .glasses: return (tracker.pose(at: t + 0.02).predicted, simd_quatd(ix: 0, iy: 0, iz: 0, r: 1))
        case .simulated:
            guard !s.frames.isEmpty else { return (s.manual, simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)) }
            let elapsed = (s.paused ? s.pausedAt : t - s.playStart) * s.speed
            let span = s.frames.last!.time - s.frames.first!.time
            let tt = s.frames.first!.time + elapsed.truncatingRemainder(dividingBy: max(span, 1))
            let i = min(s.frames.count - 1, max(0, Int((tt - s.frames.first!.time) * 120)))
            let f = s.frames[i]
            // The image was drawn for `rendered` but the eye was at `truth`, so anchored content lands at
            // truth × rendered⁻¹ in the world. The camera is the smoothed head, so the grid stays steady.
            var err = f.truth * f.rendered.inverse
            if s.errorGain != 1 {
                if err.real < 0 { err = simd_quatd(vector: -err.vector) }
                err = simd_quatd(angle: err.angle * s.errorGain, axis: err.angle > 1e-12 ? err.axis : SIMD3(0, 1, 0))
            }
            let cam = i < s.cameraPath.count ? s.cameraPath[i] : f.truth
            return (cam, err)
        }
    }

    nonisolated private func scene(at t: Double) -> SceneState {
        let (head, anchor) = headAndAnchor(at: t)
        let s = lock.withLock { rs }
        var scene = space.scene(roomGrid: s.roomGrid, headOverride: head)
        scene.anchorRotation = anchor
        if s.camera == .overview {
            let y = s.orbitYaw * .pi / 180, p = s.orbitPitch * .pi / 180
            let eye = SIMD3(sin(y) * cos(p), sin(p), cos(y) * cos(p)) * s.orbitDistance
            scene.cameraView = Projection.lookAt(eye: eye, target: SIMD3(0, 0, -0.6))
            scene.cameraFOV = 55
            scene.headMarker = head
        }
        return scene
    }

    private func setManual(yaw: Double, pitch: Double) {
        manualYaw = yaw
        manualPitch = max(-80, min(80, pitch))
        let q = simd_quatd(angle: -manualYaw * .pi / 180, axis: SIMD3(0, 1, 0)) * simd_quatd(angle: manualPitch * .pi / 180, axis: SIMD3(1, 0, 0))
        lock.withLock { rs.manual = q }
    }

    // MARK: Simulation playback

    private func startSimulation(_ kind: MotionScenario.Kind) {
        simStatus = "simulating \(kind.rawValue)…"
        simMetrics = nil
        let settings = settingsProvider()
        var c = PipelineConfig()
        c.tuning = tracker.currentTuning
        c.predictionOffset = settings?.extraPrediction ?? 0.02
        c.displayLatency = c.predictionOffset            // assume the setting matches the real latency
        c.vehicleMode = (kind == .car || kind == .carLooking) && settings?.motionMode == .vehicle
        let carMode = c.vehicleMode
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let truth = MotionScenario(kind: kind, duration: 45).generate()
            let (m, frames) = PipelineSimulator.run(truth: truth, config: c)
            let cameraPath = Self.smoothed(frames.map(\.truth), timeConstant: 0.25)
            DispatchQueue.main.async {
                guard let self else { return }
                self.lock.withLock {
                    self.rs.frames = frames
                    self.rs.cameraPath = cameraPath
                    self.rs.playStart = CACurrentMediaTime()
                    self.rs.paused = false
                }
                self.simMetrics = m
                self.simStatus = "\(kind.rawValue)\(carMode ? " (car mode)" : "") — grid = real world, screens = our tracking"
            }
        }
    }

    /// Zero-phase (forward + backward) exponential smoothing of orientations sampled at 120 Hz.
    nonisolated static func smoothed(_ qs: [simd_quatd], timeConstant: Double) -> [simd_quatd] {
        guard var acc = qs.first else { return [] }
        let a = min(1, (1.0 / 120) / timeConstant)
        var fwd: [simd_quatd] = []
        fwd.reserveCapacity(qs.count)
        for q in qs { acc = simd_slerp(acc, q, a); fwd.append(acc) }
        var out = fwd
        acc = fwd.last!
        for i in stride(from: fwd.count - 1, through: 0, by: -1) { acc = simd_slerp(acc, fwd[i], a); out[i] = acc }
        return out
    }

    // MARK: Input

    /// View ray (anchored frame) through a point of the view, for the glasses camera.
    private func ray(at p: NSPoint) -> SIMD3<Double>? {
        let s = lock.withLock { rs }
        guard s.camera == .glasses else { return nil }
        let w = Double(view.bounds.width), h = Double(view.bounds.height)
        let aspect = w / max(h, 1)
        let fovY = Projection.verticalFOV(diagonal: view.diagonalFOV * .pi / 180, aspect: aspect)
        let ty = tan(fovY / 2), tx = ty * aspect
        let x = (2 * Double(p.x) / w - 1) * tx, y = (2 * Double(p.y) / h - 1) * ty
        let (head, anchor) = headAndAnchor(at: CACurrentMediaTime())
        // Undo the simulated error so the pointer lands where the screens are drawn.
        return anchor.inverse.act(head.act(simd_normalize(SIMD3(x, y, -1))))
    }

    func spaceView(_ v: SpaceView, mouse event: NSEvent, phase: MousePhase) {
        let p = v.convert(event.locationInWindow, from: nil)
        lastMouse = p
        switch phase {
        case .moved:
            space.pointer(ray: ray(at: p))
        case .down:
            if space.pointerDown() { handleDrag = true; return }
            lookDrag = p
        case .dragged:
            if handleDrag { space.pointer(ray: ray(at: p)); return }
            guard let start = lookDrag else { return }
            let dx = Double(p.x - start.x), dy = Double(p.y - start.y)
            lookDrag = p
            let cam = lock.withLock { rs.camera }
            if cam == .overview {
                lock.withLock { rs.orbitYaw -= dx * 0.3; rs.orbitPitch = max(-10, min(80, rs.orbitPitch - dy * 0.3)) }
            } else {
                setManual(yaw: manualYaw - dx * 0.08, pitch: manualPitch - dy * 0.08)
                space.pointer(ray: ray(at: p))
            }
        case .up:
            if handleDrag { space.pointerUp(); handleDrag = false }
            lookDrag = nil
        }
    }

    func spaceView(_ v: SpaceView, scroll event: NSEvent) {
        let cam = lock.withLock { rs.camera }
        if cam == .overview {
            lock.withLock { rs.orbitDistance = max(1.2, min(8, rs.orbitDistance * (1 - Double(event.scrollingDeltaY) * 0.01))) }
            return
        }
        if case .content = space.hover {
            space.scroll(deltaY: Double(event.scrollingDeltaY))
        } else {
            setManual(yaw: manualYaw - Double(event.scrollingDeltaX) * 0.15, pitch: manualPitch + Double(event.scrollingDeltaY) * 0.15)
            if let p = lastMouse { space.pointer(ray: ray(at: p)) }
        }
    }

    func spaceView(_ v: SpaceView, key event: NSEvent) -> Bool {
        let step = 3.0
        switch event.keyCode {
        case 123: setManual(yaw: manualYaw - step, pitch: manualPitch); return true   // ←
        case 124: setManual(yaw: manualYaw + step, pitch: manualPitch); return true   // →
        case 125: setManual(yaw: manualYaw, pitch: manualPitch - step); return true   // ↓
        case 126: setManual(yaw: manualYaw, pitch: manualPitch + step); return true   // ↑
        default: break
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "r": setManual(yaw: 0, pitch: 0); return true
        case "c": setCamera(lock.withLock { rs.camera } == .glasses ? .overview : .glasses); return true
        case "h": hud.isHidden.toggle(); return true
        case "g": lock.withLock { rs.roomGrid.toggle() }; return true
        case " ": lock.withLock {
                if rs.paused { rs.playStart = CACurrentMediaTime() - rs.pausedAt; rs.paused = false }
                else { rs.pausedAt = CACurrentMediaTime() - rs.playStart; rs.paused = true }
            }; return true
        case let c? where ("1"..."6").contains(c):
            let i = Int(c)! - 1
            if i < SpaceLayoutPreset.builtIn.count { space.setLayout(SpaceLayoutPreset.builtIn[i]) }
            return true
        default: return false
        }
    }

    // MARK: Toolbar

    private var cameraControl: NSSegmentedControl!
    private var headPopup: NSPopUpButton!
    private var speedPopup: NSPopUpButton!
    private var layoutPopup: NSPopUpButton!

    private func makeToolbar() -> NSView {
        let bar = NSStackView()
        bar.orientation = .horizontal
        bar.spacing = 14
        bar.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)
        bar.wantsLayer = true
        bar.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor

        cameraControl = NSSegmentedControl(labels: ["Glasses view", "Overview"], trackingMode: .selectOne, target: self, action: #selector(cameraChanged))
        cameraControl.selectedSegment = 0
        headPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        headPopup.addItems(withTitles: ["Head: mouse / keys", "Head: real glasses", "Sim: holding still", "Sim: desk", "Sim: car", "Sim: car + looking"])
        headPopup.target = self; headPopup.action = #selector(headChanged)
        speedPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        speedPopup.addItems(withTitles: ["1×", "½×", "¼×"])
        speedPopup.target = self; speedPopup.action = #selector(speedChanged)
        layoutPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        layoutPopup.target = self; layoutPopup.action = #selector(layoutChanged)
        rebuildLayoutPopup()
        let reset = NSButton(title: "Reset Layout", target: self, action: #selector(resetLayoutPressed))
        reset.bezelStyle = .rounded
        let grid = NSButton(checkboxWithTitle: "Room grid", target: self, action: #selector(gridToggled(_:)))
        grid.state = .on
        let gain = NSButton(checkboxWithTitle: "Error ×5", target: self, action: #selector(gainToggled(_:)))
        gain.toolTip = "Exaggerate tracking error 5× in simulations so small jitter/swim is easy to see"
        let help = NSTextField(labelWithString: "drag empty space: look · drag handles: move/resize · scroll on screen: distance · 1–6 presets · C camera · Space pause")
        help.font = .systemFont(ofSize: 10)
        help.textColor = .secondaryLabelColor
        for v in [cameraControl, headPopup, speedPopup, layoutPopup, reset, grid, gain, help] as [NSView] { bar.addArrangedSubview(v) }
        return bar
    }

    private func rebuildLayoutPopup() {
        layoutPopup.removeAllItems()
        let saved = settingsProvider()?.savedLayouts ?? []
        for p in SpaceLayoutPreset.builtIn + saved {
            layoutPopup.addItem(withTitle: "Layout: \(p.name)")
            layoutPopup.lastItem?.representedObject = p
        }
        layoutPopup.selectItem(withTitle: "Layout: \(space.layout.name)")
    }

    private func setCamera(_ c: CameraMode) {
        lock.withLock { rs.camera = c }
        cameraControl.selectedSegment = c.rawValue
        if c == .overview { space.pointer(ray: nil) }
    }

    @objc private func cameraChanged() { setCamera(CameraMode(rawValue: cameraControl.selectedSegment) ?? .glasses) }

    @objc private func headChanged() {
        let modes: [HeadMode] = [.mouse, .glasses, .simulated(.stationary), .simulated(.desk), .simulated(.car), .simulated(.carLooking)]
        let m = modes[headPopup.indexOfSelectedItem]
        lock.withLock { rs.headMode = m; rs.frames = []; rs.cameraPath = [] }
        simMetrics = nil
        simStatus = ""
        if case .simulated(let k) = m { startSimulation(k) }
    }

    @objc private func speedChanged() {
        let speeds = [1.0, 0.5, 0.25]
        let now = CACurrentMediaTime()
        lock.withLock {
            let elapsed = (rs.paused ? rs.pausedAt : now - rs.playStart) * rs.speed
            rs.speed = speeds[speedPopup.indexOfSelectedItem]
            rs.playStart = now - elapsed / rs.speed
        }
    }

    @objc private func layoutChanged() {
        if let p = layoutPopup.selectedItem?.representedObject as? SpaceLayoutPreset { space.setLayout(p) }
        window.makeFirstResponder(view)
    }

    @objc private func resetLayoutPressed() {
        onResetLayout?()
        setManual(yaw: 0, pitch: 0)
        window.makeFirstResponder(view)
    }

    @objc private func gridToggled(_ b: NSButton) { lock.withLock { rs.roomGrid = b.state == .on } }
    @objc private func gainToggled(_ b: NSButton) { lock.withLock { rs.errorGain = b.state == .on ? 5 : 1 } }

    // MARK: HUD

    private func refreshHUD() {
        if layoutPopup.titleOfSelectedItem != "Layout: \(space.layout.name)" { rebuildLayoutPopup() }
        let settings = settingsProvider()
        var lines: [String] = []
        let head = headPose
        let gaze = SpaceGeometry.angles(of: head.act(SIMD3(0, 0, -1)))
        lines.append(String(format: "HEAD  yaw %+6.1f°  pitch %+5.1f°   (%@)", gaze.yaw, gaze.pitch, headPopup.titleOfSelectedItem ?? ""))
        if let s = settings {
            lines.append("MODE  \("host render")  ·  motion \(s.motionMode.rawValue)  ·  latency \(Int(s.extraPrediction * 1000)) ms")
            lines.append(String(format: "      level  pitch %+.1f°  roll %+.1f°", s.levelPitch, s.levelRoll))
            lines.append("      look-to-focus \(s.lookToFocus ? "on" : "off")  ·  see-through \(s.seeThrough ? "on" : "off")\(space.isFadedOut ? "  [faded: looking down]" : "")")
        }
        let st = tracker.currentStats
        lines.append(String(format: "IMU   %@", st.sampleRate > 0 ? String(format: "%.0f Hz · bias %@", st.sampleRate, st.biasCalibrated ? "calibrated" : "not calibrated") : "no glasses"))
        lines.append("")
        lines.append("LAYOUT  \(space.layout.name)  (\(space.layout.screens.count) screens, \(space.layout.virtualCount) virtual)")
        for s in space.layout.screens {
            let src: String
            switch s.source { case .mainDisplay: src = "MacBook"; case .virtual(let i): src = "Virtual \(i + 1)"; case .window: src = s.window?.appName ?? "Window" }
            let res = s.resolution.map { "\($0.width)×\($0.height)" } ?? "native"
            lines.append(String(format: "  %-10@ yaw %+5.0f° pitch %+4.0f°  %4.1f m  %3.0f° wide  %@", src, s.yaw, s.pitch, s.distance, s.widthDegrees, res))
        }
        lines.append("")
        let hover: String
        switch space.hover {
        case .none: hover = "empty space"
        case .content(let id, let uv): hover = String(format: "screen %@ content (%.2f, %.2f)", name(id), uv.x, uv.y)
        case .moveHandle(let id): hover = "move bar of \(name(id))"
        case .close(let id): hover = "close button of \(name(id))"
        case .resizeHandle(let id, let h, let v): hover = "resize \(["left", "", "right"][h + 1])\(h != 0 && v != 0 ? "-" : "")\(["bottom", "", "top"][v + 1]) edge of \(name(id))"
        }
        lines.append("POINTER  \(space.cursor == nil ? "outside view" : hover)\(space.isDragging ? "  [dragging]" : "")")
        if let m = simMetrics {
            lines.append("")
            lines.append("SIM  \(simStatus)")
            lines.append(String(format: "     jitter %.2f px · swim %.2f px · drift %.0f px (60 s)", m.jitterRMS, m.swimRMS, m.driftP2P))
        } else if !simStatus.isEmpty {
            lines.append("")
            lines.append("SIM  \(simStatus)")
        }
        hud.stringValue = lines.joined(separator: "\n")
        let size = hud.sizeThatFits(NSSize(width: 520, height: 1000))
        hud.frame = NSRect(x: 12, y: (hud.superview?.bounds.height ?? 900) - 12 - size.height, width: max(470, size.width + 8), height: size.height)
    }

    private func name(_ id: UUID) -> String {
        guard let s = space.layout.screens.first(where: { $0.id == id }) else { return "?" }
        switch s.source { case .mainDisplay: return "MacBook"; case .virtual(let i): return "Virtual \(i + 1)"; case .window: return s.window?.appName ?? "Window" }
    }
}
