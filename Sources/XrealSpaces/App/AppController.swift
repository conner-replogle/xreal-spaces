import AppKit
import Carbon
import Metal
import QuartzCore
import ScreenCaptureKit
import simd
import XrealSpacesCore

/// Owns the virtual displays, capture streams, head tracking and output windows, plus the menu bar UI.
@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate, ScreenSource {
    private var settings = Settings.load()
    private let displays = VirtualDisplayManager()
    private var captures: [DisplayCapture] = []
    private let device = MTLCreateSystemDefaultDevice()!
    private let tracker = HeadTracker()
    private let imu = ImuStream()
    private let control = ControlChannel()
    private let macMotion = MacMotionSensor()
    private var statusItem: NSStatusItem!
    private var previewWindow: NSWindow?
    private var glassesWindow: NSWindow?
    private var hotKey: HotKey?
    private var imuState = "off"
    private var imuStarted = false
    private var renderStats = ""
    private let args = CommandLine.arguments

    // MARK: ScreenSource
    nonisolated var screenCount: Int { MainActor.assumeIsolated { captures.isEmpty ? settings.screenCount : captures.count } }
    nonisolated func frame(for index: Int) -> (CVMetalTexture, MTLTexture)? {
        MainActor.assumeIsolated { index < captures.count ? captures[index].currentFrame() : nil }
    }
    nonisolated func aspect(for index: Int) -> Double {
        MainActor.assumeIsolated {
            index < captures.count ? captures[index].contentAspect : Double(settings.pointsHigh) / Double(settings.pointsWide)
        }
    }

    // MARK: Lifecycle
    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.info("app", "launch args=\(args.dropFirst().joined(separator: " "))")
        tracker.setAxisMap(.xrealOne)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "visionpro", accessibilityDescription: "XREAL Spaces")
            ?? NSImage(systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: "XREAL Spaces")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        // ⌃⌥R = recenter, ⌃⌥P = toggle preview window.
        hotKey = HotKey(keyCode: UInt32(kVK_ANSI_R), modifiers: UInt32(controlKey | optionKey)) { [weak self] in
            MainActor.assumeIsolated { self?.recenter() }
        }

        imu.onSample = { [tracker] s, t in tracker.ingest(s, hostTime: t) }
        macMotion.onUpdate = { [tracker] yaw, rate in tracker.setVehicleYaw(yaw, rate: rate) }
        if let i = args.firstIndex(of: "--motion"), i + 1 < args.count, let m = MotionMode(rawValue: args[i + 1]) {
            settings.motionMode = m
            settings.save()
        }
        applyMotionMode()
        imu.onStateChange = { [weak self] st in DispatchQueue.main.async { self?.imuState = st } }

        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(screensDidWake),
                                                          name: NSWorkspace.screensDidWakeNotification, object: nil)

        if args.contains("--imu-probe") { startImuProbe(); return }
        if !args.contains("--no-displays") { createDisplays() }
        if args.contains("--preview") { showPreview() }
        if args.contains("--glasses") || GlassesLink.findGlassesDisplay(excluding: displays.displayIDs) != nil && !args.contains("--preview") {
            startGlasses()
        }
        logEnvironment()
    }

    func applicationWillTerminate(_ notification: Notification) {
        macMotion.stop()
        imu.stop()
        control.close()
        displays.destroyAll()
    }

    // MARK: Displays + capture
    private func createDisplays() {
        let spec = VirtualDisplayManager.Spec(pointsWide: settings.pointsWide, pointsHigh: settings.pointsHigh,
                                              hiDPI: settings.hiDPI, refreshRate: settings.refreshRate)
        let before = displays.displayIDs
        displays.ensure(count: settings.screenCount, spec: spec)
        if displays.displayIDs != before { restartCaptures() }
        if displays.displayIDs.count < settings.screenCount {
            // Creation fails while the display system is asleep; retry shortly (and on wake / screen changes).
            Log.info("vdisplay", "only \(displays.displayIDs.count)/\(settings.screenCount) displays; retrying")
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.createDisplays() }
        }
    }

    private func restartCaptures() {
        let old = captures
        captures = displays.displayIDs.map { DisplayCapture(displayID: $0, device: device) }
        let new = captures
        let fps = settings.refreshRate
        Task {
            for c in old { await c.stop() }
            // Let the mode switch to HiDPI settle before choosing the capture size.
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
                Log.info("capture", "Screen Recording permission not granted; showing placeholders")
                return
            }
            for c in new {
                do { try await c.start(fps: fps) } catch { Log.info("capture", "start failed for \(c.displayID): \(error.localizedDescription)") }
            }
        }
    }

    @objc private func screensDidWake() {
        Log.info("app", "screens woke")
        if !args.contains("--no-displays") { createDisplays() }
        if settings.motionMode == .vehicle, !macMotion.isRunning { applyMotionMode() }
    }

    @objc private func screensChanged() {
        Log.info("app", "screen parameters changed")
        logDisplays()
        if glassesWindow == nil, GlassesLink.findGlassesDisplay(excluding: displays.displayIDs) != nil, !args.contains("--preview") {
            // Glasses plugged in.
            startGlasses()
        } else if let w = glassesWindow, let target = glassesTarget(), let screen = GlassesLink.screen(for: target) {
            w.setFrame(screen.frame, display: true)
            logGlassesGeometry()
        } else if glassesWindow != nil, glassesTarget() == nil {
            Log.info("app", "glasses display gone")
            stopGlasses()
        }
    }

    // MARK: Glasses output
    private func glassesTarget() -> CGDirectDisplayID? {
        if let o = settings.outputDisplayOverride, GlassesLink.activeDisplays().contains(where: { $0.id == o }) { return o }
        return GlassesLink.findGlassesDisplay(excluding: displays.displayIDs)?.id
    }

    private func startGlasses() {
        guard glassesWindow == nil else { return }
        guard let id = glassesTarget(), let screen = GlassesLink.screen(for: id) else {
            alert("Glasses display not found", "Plug in the XREAL glasses and make sure they are set to extend (not mirror) the desktop in System Settings → Displays.")
            return
        }
        if CGDisplayIsInMirrorSet(id) != 0 {
            alert("Glasses are mirroring", "Set the glasses to \"Extended display\" in System Settings → Displays so XREAL Spaces can draw on them.")
        }
        // Note: the `screen:` initializer treats contentRect as screen-relative, so place it explicitly below.
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: screen.frame.size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        window.backgroundColor = .black
        window.isOpaque = true
        window.hasShadow = false
        window.ignoresMouseEvents = true
        guard let view = makeSpaceView(frame: NSRect(origin: .zero, size: screen.frame.size)) else { return }
        window.contentView = view
        window.setFrame(screen.frame, display: true)
        window.orderFrontRegardless()
        glassesWindow = window
        Log.info("app", "rendering on display \(id) \(screen.localizedName) \(screen.frame)")
        logGlassesGeometry()
        startImu()
    }

    private func logGlassesGeometry() {
        // NSScreen frames can be stale right after display changes; re-check shortly after.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, let w = self.glassesWindow else { return }
            if let id = self.glassesTarget(), let screen = GlassesLink.screen(for: id), w.frame != screen.frame {
                w.setFrame(screen.frame, display: true)
            }
            let layer = w.contentView?.layer as? CAMetalLayer
            Log.info("app", "glasses window \(w.frame) on \(w.screen?.localizedName ?? "?") view \(w.contentView?.bounds ?? .zero) drawable \(layer?.drawableSize ?? .zero)")
        }
    }

    private func stopGlasses() {
        (glassesWindow?.contentView as? SpaceView)?.stop()
        glassesWindow?.orderOut(nil)
        glassesWindow = nil
    }

    private func startImu() {
        guard !imuStarted else { return }
        imuStarted = true
        imu.start()
        guard settings.configureGlassesOnStart else { return }
        control.connect { [control] ok in
            guard ok else { Log.info("control", "control port unavailable"); return }
            control.get(.softwareVersion) { Log.info("control", "firmware: \($0)") }
            control.get(.getSpatialMode) { Log.info("control", "spatial mode before: \($0)") }
            // Follow mode + stabilizer off so the glasses don't reproject on top of our anchoring.
            control.set(.setSpatialMode, 1) { Log.info("control", "set Follow mode: \($0)") }
            control.set(.setStabilizer, 0) { Log.info("control", "stabilizer off: \($0)") }
        }
    }

    private func makeSpaceView(frame: NSRect) -> SpaceView? {
        do {
            let v = try SpaceView(frame: frame, device: device)
            v.source = self
            v.layout = settings.layout
            v.diagonalFOV = settings.diagonalFOV
            let extra = settings.extraPrediction
            v.poseProvider = { [tracker] target in
                tracker.pose(at: target + extra).predicted
            }
            v.onFrameStats = { [weak self] fps, cpu in
                let s = String(format: "%.0f fps, %.2f ms CPU", fps, cpu)
                self?.renderStats = s
                let frames = self?.captures.map { "\($0.frameCount)" }.joined(separator: "/") ?? ""
                Log.info("render", "\(s); captured frames \(frames)")
            }
            return v
        } catch {
            Log.info("render", "Metal setup failed: \(error)")
            return nil
        }
    }

    // MARK: Preview window (stage b)
    @objc private func showPreview() {
        if let w = previewWindow { w.makeKeyAndOrderFront(nil); NSApp.activate(); return }
        let rect = NSRect(x: 0, y: 0, width: 1280, height: 720)
        let w = NSWindow(contentRect: rect, styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = "XREAL Spaces Preview — drag to look around (uses glasses IMU when connected)"
        w.isReleasedWhenClosed = false
        guard let v = makeSpaceView(frame: rect) else { return }
        v.mouseLook = !imuStarted
        w.contentView = v
        w.center()
        w.makeKeyAndOrderFront(nil)
        NSApp.activate()
        previewWindow = w
    }

    // MARK: Actions
    @objc private func recenter() {
        tracker.recenter()
        control.set(.spatialRecenter, 1)   // harmless if unsupported
        Log.info("app", "recenter")
    }

    @objc private func toggleGlasses() {
        if glassesWindow == nil { startGlasses() } else { stopGlasses() }
    }

    @objc private func setScreenCount(_ sender: NSMenuItem) {
        settings.screenCount = sender.tag
        settings.save()
        createDisplays()
    }

    @objc private func setDistance(_ sender: NSMenuItem) {
        settings.layout.radius = Double(sender.tag) / 100
        applyLayout()
    }

    @objc private func setSize(_ sender: NSMenuItem) {
        settings.layout.screenSpanDegrees = Double(sender.tag)
        applyLayout()
    }

    @objc private func toggleCurved() {
        settings.layout.curvature = settings.layout.curvature > 0 ? 0 : 1
        applyLayout()
    }

    @objc private func setMotionMode(_ sender: NSMenuItem) {
        settings.motionMode = MotionMode.allCases[sender.tag]
        settings.save()
        applyMotionMode()
        tracker.recenter()
    }

    private func applyMotionMode() {
        switch settings.motionMode {
        case .world:
            macMotion.stop()
            tracker.setVehicleYaw(0, rate: 0)
            tracker.setFollow(timeConstant: nil)
        case .travel:
            macMotion.stop()
            tracker.setVehicleYaw(0, rate: 0)
            tracker.setFollow(timeConstant: settings.travelFollowSeconds)
        case .vehicle:
            if macMotion.start() {
                tracker.setFollow(timeConstant: settings.vehicleDriftSeconds)
            } else {
                // No MacBook IMU: fall back to travel mode behaviour.
                tracker.setFollow(timeConstant: settings.travelFollowSeconds)
            }
        }
        Log.info("motion", "mode \(settings.motionMode.rawValue)")
    }

    @objc private func resetTracking() {
        tracker.resetFusion()
    }

    @objc private func openScreenRecordingSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    @objc private func openLog() {
        NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/XrealSpaces.log"))
    }

    private func applyLayout() {
        settings.save()
        for w in [glassesWindow, previewWindow] { (w?.contentView as? SpaceView)?.layout = settings.layout }
    }

    // MARK: Menu
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let usb = GlassesLink.usbDevices()
        let st = tracker.currentStats
        menu.addItem(disabled(usb.isEmpty ? "Glasses: not connected" : "Glasses: \(usb.map(\.name).joined(separator: ", "))"))
        menu.addItem(disabled(String(format: "Head tracking: %@%@", imuState, st.sampleRate > 0 ? String(format: " · %.0f Hz", st.sampleRate) : "")))
        if !renderStats.isEmpty { menu.addItem(disabled("Render: \(renderStats)")) }
        if macMotion.isRunning {
            let m = macMotion.snapshot
            menu.addItem(disabled(String(format: "MacBook motion: %.0f Hz · heading %+.0f° · turning %+.1f°/s%@",
                                         m.rate, m.yaw * 180 / .pi, m.yawRate * 180 / .pi, m.calibrated ? "" : " · calibrating (keep still)")))
        }
        menu.addItem(.separator())
        menu.addItem(item(glassesWindow == nil ? "Show Screens in Glasses" : "Stop Showing in Glasses", #selector(toggleGlasses)))
        let rc = item("Recenter", #selector(recenter))
        rc.keyEquivalent = "r"; rc.keyEquivalentModifierMask = [.control, .option]
        menu.addItem(rc)
        menu.addItem(item("Preview Window", #selector(showPreview)))
        menu.addItem(.separator())

        menu.addItem(submenu("Screens", options: [(1, "1"), (2, "2"), (3, "3")], current: settings.screenCount, action: #selector(setScreenCount(_:))))
        menu.addItem(submenu("Distance", options: [(100, "Near (1.0 m)"), (150, "Medium (1.5 m)"), (220, "Far (2.2 m)")],
                             current: Int(settings.layout.radius * 100), action: #selector(setDistance(_:))))
        menu.addItem(submenu("Screen Size", options: [(30, "Small (30°)"), (40, "Medium (40°)"), (50, "Large (50°)"), (60, "Huge (60°)")],
                             current: Int(settings.layout.screenSpanDegrees), action: #selector(setSize(_:))))
        let motion = NSMenuItem(title: "Motion Compensation", action: nil, keyEquivalent: "")
        let motionMenu = NSMenu()
        let labels: [MotionMode: String] = [
            .world: "Off — anchored to the room (desk)",
            .vehicle: "Car — cancel car turns using MacBook sensors",
            .travel: "Travel — screens slowly re-center",
        ]
        for (i, mode) in MotionMode.allCases.enumerated() {
            let it = item(labels[mode]!, #selector(setMotionMode(_:)))
            it.tag = i
            it.state = settings.motionMode == mode ? .on : .off
            motionMenu.addItem(it)
        }
        motionMenu.addItem(.separator())
        motionMenu.addItem(disabled("Car mode: keep the MacBook still relative to the car"))
        motion.submenu = motionMenu
        menu.addItem(motion)
        let curved = item("Curved Layout", #selector(toggleCurved))
        curved.state = settings.layout.curvature > 0 ? .on : .off
        menu.addItem(curved)
        menu.addItem(.separator())
        menu.addItem(item("Reset Head Tracking", #selector(resetTracking)))
        if !CGPreflightScreenCaptureAccess() {
            menu.addItem(item("Grant Screen Recording Permission…", #selector(openScreenRecordingSettings)))
        }
        menu.addItem(item("Open Log", #selector(openLog)))
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit XREAL Spaces", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: ""); i.isEnabled = false; return i
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: ""); i.target = self; return i
    }

    private func submenu(_ title: String, options: [(Int, String)], current: Int, action: Selector) -> NSMenuItem {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for (tag, label) in options {
            let i = item(label, action); i.tag = tag; i.state = tag == current ? .on : .off
            sub.addItem(i)
        }
        parent.submenu = sub
        return parent
    }

    private func alert(_ title: String, _ text: String) {
        Log.info("app", "\(title): \(text)")
        let a = NSAlert(); a.messageText = title; a.informativeText = text
        NSApp.activate()
        a.runModal()
    }

    // MARK: Diagnostics
    private func logEnvironment() {
        Log.info("app", "screen recording permission: \(CGPreflightScreenCaptureAccess())")
        Log.info("app", "XREAL USB devices: \(GlassesLink.usbDevices().map { String(format: "%@ (0x%04X)", $0.name, $0.productID) })")
        logDisplays()
    }

    private func logDisplays() {
        for d in GlassesLink.activeDisplays() {
            Log.info("display", String(format: "id=%u '%@' vendor=0x%04X model=0x%04X %.0fx%.0f pts %dx%d px @%.0fHz builtin=%d mirrored=%d",
                                       d.id, d.name, d.vendor, d.model, d.bounds.width, d.bounds.height, d.pixelWidth, d.pixelHeight,
                                       d.refresh, d.isBuiltin ? 1 : 0, d.mirrored ? 1 : 0))
        }
    }

    /// `--imu-probe`: connect to the IMU and log rate / raw values every second (stage c).
    private func startImuProbe() {
        Log.info("probe", "IMU probe: connecting to 169.254.2.1:52998")
        logEnvironment()
        var last: ImuSample?
        var count = 0
        let lock = NSLock()
        imu.onSample = { [tracker] s, t in
            tracker.ingest(s, hostTime: t)
            lock.withLock { last = s; count += 1 }
        }
        imu.start()
        control.connect { [control] ok in
            Log.info("probe", "control port: \(ok ? "connected" : "unavailable")")
            guard ok else { return }
            control.get(.softwareVersion) { Log.info("probe", "firmware: \($0)") }
            control.get(.getSpatialMode) { Log.info("probe", "spatial mode: \($0)") }
            control.get(.getStabilizer) { Log.info("probe", "stabilizer: \($0)") }
        }
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [tracker, imu] _ in
            let (s, n) = lock.withLock { (last, count) }
            lock.withLock { count = 0 }
            let st = tracker.currentStats
            let fwd = tracker.pose(at: 0).pose.orientation.act(Frame.forward)
            let yaw = atan2(-fwd.x, -fwd.z) * 180 / .pi, pitch = asin(max(-1, min(1, fwd.y))) * 180 / .pi
            guard let s else { Log.info("probe", "no samples yet (bytes=\(imu.bytesReceived))"); return }
            Log.info("probe", String(format: "%d Hz | raw gyro %+.3f %+.3f %+.3f rad/s | raw accel %+.2f %+.2f %+.2f (|a|=%.2f) | yaw %+.1f° pitch %+.1f° | still=%d bias=%d temp=%.1f",
                                     n, s.gyro.x, s.gyro.y, s.gyro.z, s.accel.x, s.accel.y, s.accel.z, simd_length(s.accel),
                                     yaw, pitch, st.isStill ? 1 : 0, st.biasCalibrated ? 1 : 0, s.temperatureC))
        }
    }
}
