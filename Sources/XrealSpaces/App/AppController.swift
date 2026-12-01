import AppKit
import Carbon
import Metal
import QuartzCore
import ScreenCaptureKit
import simd
import XrealSpacesCore

/// Owns the virtual displays, capture streams, head tracking and output windows, plus the menu bar UI.
@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate, TextureSource {
    private var settings = Settings.load()
    private let displays = VirtualDisplayManager()
    private var captures: [DisplayCapture] = []
    private let device = MTLCreateSystemDefaultDevice()!
    private let tracker = HeadTracker()
    private let imu = ImuStream()
    private let control = ControlChannel()
    private let macMotion = MacMotionSensor()
    private let cursorGuard = CursorGuard()
    private let recorder = MotionRecorder()
    private let windowRescuer = WindowRescuer()
    private lazy var space = SpaceController(layout: settings.space)
    private lazy var spacePointer: SpacePointer = {
        let p = SpacePointer(space: space)
        p.displayFor = { [weak self] src in self?.displayID(for: src) }
        p.glassesDisplay = { [weak self] in self?.glassesTarget() }
        p.glassesWindow = { [weak self] in self?.glassesWindow }
        p.setGuardEnabled = { [weak self] on in self?.cursorGuard.paused = !on }
        return p
    }()
    private var headUpdateTimer: Timer?
    private var preview: PreviewController?
    private let settingsWindow = SettingsWindowController()
    private var statusItem: NSStatusItem!
    private var glassesWindow: NSWindow?
    private var hotKey: HotKey?
    private var stopHotKey: HotKey?
    private var latencyDownKey: HotKey?
    private var levelKey: HotKey?
    private var latencyUpKey: HotKey?
    private var biasSaveTimer: Timer?
    private var titleResetWork: DispatchWorkItem?
    private var statusMessage = ""
    private var unmirrorAttempts = 0
    /// True while we intend to show the glasses view (virtual screens may exist during start-up).
    private var glassesSession = false
    private var startAttempts = 0
    private var lastScreenChange = CACurrentMediaTime()
    private var watchdog: Timer?
    // Glasses-anchored mode.
    private var glassesModeRequestedAt: Double?
    private var glassesModeApplied: OutputMode?
    // Host render (late warp by the glasses' X1).
    private let hostLink = HostRenderLink()
    private var netLog: GlassesNetLog?
    private var hostStatsTimer: Timer?
    private var hostEngageWork: DispatchWorkItem?
    private var glassesFirmware: String?
    private var firmwareAsked = 0.0
    private var calibrationAsked = false
    private var hostModeSetAt = 0.0
    private var hostHeld: Bool?
    private var hostCalibrationAskedAt = 0.0
    private var hostModeTries = 0
    private static let hostRenderFlag = "hostRenderEngaged"
    private var autoRecenterTimer: Timer?
    private var recenterBaseline = 0.0
    private var lastGlassesRecenter = 0.0
    private var steadySince: Double?
    private var imuState = "off"
    private var imuStarted = false
    private var renderStats = ""
    private let args = CommandLine.arguments

    // MARK: TextureSource (called from the render thread; reads a lock-protected snapshot)
    private let sourceLock = NSLock()
    nonisolated(unsafe) private var sourceCaptures: [DisplayCapture] = []
    /// Extra head-pose prediction (seconds) on top of the display link's target time; read per frame.
    nonisolated(unsafe) private var predictionOffset = 0.020
    /// Glasses-anchored car mode: slide of the picture inside the anchored canvas (render thread reads).
    nonisolated(unsafe) private var pan = CanvasPan()
    nonisolated(unsafe) private var panActive = false
    nonisolated(unsafe) private var panGain = 1.0
    nonisolated(unsafe) private var panPxPerDegree = 41.5
    nonisolated(unsafe) private var panMarginDegrees = 6.0

    /// Pixels to slide the picture right (+) inside the canvas; clamped to the margin.
    nonisolated func panPixels() -> Double {
        let (active, p, gain, pxPerDeg, margin) = sourceLock.withLock { (panActive, pan, panGain, panPxPerDegree, panMarginDegrees) }
        guard active else { return 0 }
        let deg = p.offset(carHeading: tracker.vehicleHeading) * 180 / .pi * gain
        // + offset = picture moves left (toward a left turn) → negative x.
        return -max(-margin, min(margin, deg)) * pxPerDeg
    }

    nonisolated var screenCount: Int { sourceLock.withLock { sourceCaptures.count } }
    nonisolated func frame(for index: Int) -> (CVMetalTexture, MTLTexture, Int)? {
        let c = sourceLock.withLock { index < sourceCaptures.count ? sourceCaptures[index] : nil }
        return c?.currentFrame()
    }
    nonisolated func aspect(for index: Int) -> Double {
        let c = sourceLock.withLock { index < sourceCaptures.count ? sourceCaptures[index] : nil }
        return c?.contentAspect ?? 9.0 / 16
    }

    private func publishSourceSnapshot() {
        let caps = captures
        sourceLock.withLock {
            sourceCaptures = caps
            predictionOffset = settings.extraPrediction
            panActive = settings.outputMode == .glassesAnchored && settings.motionMode == .vehicle
            panGain = settings.carCompensationStrength
            panPxPerDegree = settings.canvasPixelsPerDegree
            panMarginDegrees = settings.carSlideMarginDegrees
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
        // ⌃⌥L = level the screens (hold your head level and look straight ahead).
        levelKey = HotKey(keyCode: UInt32(kVK_ANSI_L), modifiers: UInt32(controlKey | optionKey)) { [weak self] in
            MainActor.assumeIsolated { self?.levelNow() }
        }
        tracker.setLevel(pitch: settings.levelPitch, roll: settings.levelRoll)
        applyFilterChoice()
        // ⌃⌥← / ⌃⌥→ = latency compensation −/+ 2 ms (tune while wearing the glasses).
        latencyDownKey = HotKey(keyCode: UInt32(kVK_LeftArrow), modifiers: UInt32(controlKey | optionKey)) { [weak self] in
            MainActor.assumeIsolated { self?.nudgeLatency(-2) }
        }
        latencyUpKey = HotKey(keyCode: UInt32(kVK_RightArrow), modifiers: UInt32(controlKey | optionKey)) { [weak self] in
            MainActor.assumeIsolated { self?.nudgeLatency(+2) }
        }
        // Start from the last saved gyro calibration so tracking does not drift even if the glasses are
        // put on immediately; keep it up to date whenever they rest still.
        if settings.savedGyroBias != nil, (settings.calibrationVersion ?? 0) < 2 {
            Log.info("tracking", "discarding gyro calibration from the old estimator (may include head motion)")
            settings.savedGyroBias = nil
            settings.savedBiasPerDegree = nil
            settings.save()
        }
        if let b = settings.savedGyroBias, b.count == 3 {
            let k = settings.savedBiasPerDegree.flatMap { $0.count == 3 ? SIMD3($0[0], $0[1], $0[2]) : nil }
            tracker.seedGyroBias(SIMD3(b[0], b[1], b[2]), perDegree: k)
            Log.info("tracking", String(format: "using saved gyro calibration %.3f %.3f %.3f °/s", b[0] * 57.3, b[1] * 57.3, b[2] * 57.3))
        }
        let saver = Timer(timeInterval: 20, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveGyroCalibration() }
        }
        RunLoop.main.add(saver, forMode: .common)
        biasSaveTimer = saver
        // ⌃⌥X = emergency stop: take the 3D view off the glasses immediately.
        stopHotKey = HotKey(keyCode: UInt32(kVK_ANSI_X), modifiers: UInt32(controlKey | optionKey)) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.userStopped = true
                self.stopGlasses()
                CursorVisibility.show()
                self.statusMessage = "Stopped (⌃⌥X). Use the menu to show screens again."
                Log.info("app", "emergency stop")
            }
        }

        space.seeThroughEnabled = settings.seeThrough
        space.lookToFocusEnabled = settings.lookToFocus
        space.aspectProvider = { [weak self] s in
            guard let self else { return 9.0 / 16 }
            let idx = self.space.textureIndex(for: s.source)
            if idx < self.captures.count { return self.captures[idx].contentAspect }
            if s.source == .mainDisplay, let id = self.mirrorSourceID() {
                let b = CGDisplayBounds(id); return b.width > 0 ? b.height / b.width : 10.0 / 16
            }
            return s.resolution?.aspect ?? 9.0 / 16
        }
        space.onLayoutChanged = { [weak self] layout, structural in
            guard let self else { return }
            self.settings.space = layout
            self.settings.save()
            if structural, self.screensWanted {
                Log.info("space", "layout \(layout.name): \(layout.screens.count) screens (\(layout.virtualCount) virtual)")
                self.createDisplays()
                self.restartCaptures()
            }
        }
        space.onLookFocus = { [weak self] s in self?.focusScreen(s) }
        imu.onSample = { [tracker, recorder, hostLink] s, t in
            tracker.ingest(s, hostTime: t)
            if hostLink.isRunning {
                let (q, ready) = tracker.latestOrientation
                if ready { hostLink.sendPose(HostRender.xyzw(q), timestampNs: s.timestampNs) }
            }
            recorder.record("h", t, SIMD3(Double(s.gyro.x), Double(s.gyro.y), Double(s.gyro.z)),
                            SIMD3(Double(s.accel.x), Double(s.accel.y), Double(s.accel.z)), temperature: Double(s.temperatureC))
        }
        macMotion.onSample = { [tracker, recorder] w, a, t in
            tracker.ingestCar(gyro: w, accel: a, hostTime: t)
            recorder.record("c", t, w, a)
        }
        if let i = args.firstIndex(of: "--output-mode"), i + 1 < args.count, let m = OutputMode(rawValue: args[i + 1]) {
            settings.outputMode = m
            settings.save()
        }
        if let i = args.firstIndex(of: "--motion"), i + 1 < args.count, let m = MotionMode(rawValue: args[i + 1]) {
            settings.motionMode = m
            settings.save()
        }
        applyMotionMode()
        publishSourceSnapshot()
        imu.onStateChange = { [weak self] st in DispatchQueue.main.async { self?.imuState = st } }

        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(screensDidWake),
                                                          name: NSWorkspace.screensDidWakeNotification, object: nil)

        if args.contains("--imu-probe") { startImuProbe(); return }
        if args.contains("--preview") { showPreview() }
        if args.contains("--settings") { showSettings() }
        if args.contains("--glasses") || settings.autoStartOnPlug && GlassesLink.findGlassesDisplay(excluding: displays.displayIDs) != nil && !args.contains("--preview") {
            startGlasses()
        }
        logEnvironment()
    }

    func applicationWillTerminate(_ notification: Notification) {
        leaveHostRender()
        spacePointer.stop()
        CursorVisibility.show()
        if glassesModeApplied == .glassesAnchored { control.setAndWait(.setUltraWide, 0) }
        recorder.stop()
        cursorGuard.stop()
        macMotion.stop()
        imu.stop()
        control.close()
        displays.destroyAll()
    }

    // MARK: Displays + capture
    private func createDisplays() {
        let layout = space.layout
        let specs = (0..<layout.virtualCount).map { i -> VirtualDisplayManager.Spec in
            let r = layout.resolution(ofVirtual: i)
            return VirtualDisplayManager.Spec(pointsWide: r.width, pointsHigh: r.height, hiDPI: r.hiDPI, refreshRate: settings.refreshRate)
        }
        let before = displays.displayIDs
        displays.ensure(specs: specs)
        if displays.displayIDs != before { restartCaptures() }
        if displays.displayIDs.count < specs.count {
            // Creation fails while the display system is asleep; retry while the screens are wanted.
            Log.info("vdisplay", "only \(displays.displayIDs.count)/\(specs.count) displays; retrying")
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self, self.screensWanted else { return }
                self.createDisplays()
            }
        }
        if let g = glassesWindow.flatMap({ _ in glassesTarget() }) {
            DisplayArranger.arrange(virtualIDs: displays.displayIDs, glassesID: g)
        }
    }

    /// Virtual screens exist only while something shows them, so windows are never stranded.
    private var screensWanted: Bool { glassesSession || glassesWindow != nil || preview != nil }

    private func destroyDisplays() {
        guard !displays.displayIDs.isEmpty || !captures.isEmpty else { return }
        Log.info("vdisplay", "removing virtual screens (macOS moves their windows back)")
        displays.destroyAll()
        restartCaptures()
    }

    /// The real screen to show straight ahead: the built-in display, else the main display.
    private func mirrorSourceID() -> CGDirectDisplayID? {
        guard space.hasMainDisplay else { return nil }
        let glasses = glassesTarget()
        let all = GlassesLink.activeDisplays().filter { $0.id != glasses && !displays.isOurs($0.id) && $0.vendor != VirtualDisplayManager.vendorID }
        return (all.first(where: \.isBuiltin) ?? all.first(where: { $0.id == CGMainDisplayID() }) ?? all.first)?.id
    }

    private func restartCaptures() {
        let old = captures
        let sources = (screensWanted ? [mirrorSourceID()].compactMap { $0 } : []) + displays.displayIDs
        captures = sources.map { DisplayCapture(displayID: $0, device: device) }
        publishSourceSnapshot()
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
        if screensWanted { createDisplays() }
        if settings.motionMode == .vehicle, !macMotion.isRunning { applyMotionMode() }
    }

    @objc private func screensChanged() {
        lastScreenChange = CACurrentMediaTime()
        checkGlassesSafety()
        Log.info("app", "screen parameters changed")
        logDisplays()
        if glassesTarget() == nil, GlassesLink.usbDevices().isEmpty {
            // Glasses unplugged: the next plug-in starts fresh even after an emergency stop.
            userStopped = false
            unmirrorAttempts = 0
            statusMessage = ""
        }
        if settings.autoStartOnPlug, glassesWindow == nil, !glassesSession, !userStopped,
           GlassesLink.findGlassesDisplay(excluding: displays.displayIDs) != nil, !args.contains("--preview") {
            // Glasses plugged in.
            startGlasses()
        } else if let w = glassesWindow, let target = glassesTarget(), let screen = GlassesLink.screen(for: target) {
            cursorGuard.blockedDisplay = target
            // Re-apply after macOS restores a remembered arrangement (no-op when already correct).
            DisplayArranger.arrange(virtualIDs: displays.displayIDs, glassesID: target)
            w.setFrame(screen.frame, display: true)
            logGlassesGeometry()
        } else if glassesSession, glassesTarget() == nil {
            if GlassesLink.usbDevices().isEmpty {
                Log.info("app", "glasses unplugged")
                stopGlasses()
            } else {
                // Display reconnecting while the glasses stay on USB (mode switch): pause and retry.
                Log.info("app", "glasses display reconnecting")
                removeGlassesView()
                retryStart(after: 1)
            }
        }
    }

    // MARK: Glasses output
    private func glassesTarget() -> CGDirectDisplayID? {
        if let o = settings.outputDisplayOverride, GlassesLink.activeDisplays().contains(where: { $0.id == o }) { return o }
        return GlassesLink.findGlassesDisplay(excluding: displays.displayIDs)?.id
    }

    /// Set by the emergency stop / menu so plugging events don't immediately restart rendering.
    private var userStopped = false

    /// Begins a glasses session. The view is only drawn once the display setup is safe and stable.
    private func startGlasses() {
        guard glassesWindow == nil, !glassesSession, !userStopped else { return }
        glassesSession = true
        startAttempts = 0
        unmirrorAttempts = 0
        glassesModeRequestedAt = nil
        control.connect { ok in Log.info("control", ok ? "connected" : "control port unavailable") }
        tryStartGlasses()
    }

    private var retryPending = false

    /// Schedules the next start step; at most one is pending so attempts are counted once.
    private func retryStart(after seconds: Double = 0.5) {
        guard !retryPending else { return }
        retryPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            self?.retryPending = false
            self?.tryStartGlasses()
        }
    }

    /// Step-by-step start: un-mirror → create virtual screens → wait for a stable arrangement →
    /// verify it is safe → draw. Gives up cleanly after ~15 s.
    private func tryStartGlasses() {
        guard glassesSession, glassesWindow == nil, !userStopped else { return }
        startAttempts += 1
        guard startAttempts <= 40 else {
            abortGlasses("Could not set up the glasses as a separate display. Set them to Extended in System Settings → Displays, then choose Show Screens in Glasses.")
            return
        }
        guard let id = glassesTarget() else {
            // Still on USB: the display is reconnecting (e.g. switching UltraWide) — wait for it.
            if !GlassesLink.usbDevices().isEmpty { retryStart(); return }
            abortGlasses("Glasses display not found")
            return
        }
        // Put the glasses in the spatial mode the output needs. UltraWide makes the 1S re-advertise as a
        // 3840x1080 display, which takes a couple of seconds and a reconnect.
        // Judge by shape, not width: macOS may run the 3840x1080 panel as a 1920x540-point Retina mode.
        let b = CGDisplayBounds(id)
        let isWide = b.height > 0 && b.width / b.height > 2.5
        let wantWide = settings.outputMode == .glassesAnchored
        if isWide != wantWide {
            let now = CACurrentMediaTime()
            // Request once per session (re-sending UltraWide while it is switching toggles it back off);
            // only retry after a long wait.
            if glassesModeRequestedAt == nil || now - glassesModeRequestedAt! > 12 {
                glassesModeRequestedAt = now
                requestGlassesMode(settings.outputMode)
            }
            statusMessage = wantWide ? "Switching the glasses to UltraWide anchor…" : "Switching the glasses to Follow mode…"
            retryStart()
            return
        }
        if settings.outputMode == .hostRender, !prepareHostRender(id) { retryStart(); return }
        if glassesModeApplied != settings.outputMode, !wantWide {
            requestGlassesMode(.macTracked)   // Follow + stabilizer off (no display change needed)
        }
        glassesModeApplied = settings.outputMode
        // Create the extra screens first: macOS remembers an arrangement per set of displays, so adding
        // them can re-apply a saved "mirror" layout. Un-mirroring afterwards saves "extended" for this set.
        if displays.displayIDs.count < space.layout.virtualCount {
            createDisplays()
            retryStart()
            return
        }
        if CGDisplayIsInMirrorSet(id) != 0 || CGDisplayIsMain(id) != 0 {
            if unmirrorAttempts < 3 {
                unmirrorAttempts += 1
                makeGlassesExtended(id)
            }
            retryStart()
            return
        }
        guard CACurrentMediaTime() - lastScreenChange >= 1.5 else { retryStart(); return }
        guard isSafeToCover(id), let screen = GlassesLink.screen(for: id) else { retryStart(); return }

        statusMessage = ""
        unmirrorAttempts = 0
        // Note: the `screen:` initializer treats contentRect as screen-relative, so place it explicitly below.
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: screen.frame.size), styleMask: [.borderless], backing: .buffered, defer: false)
        // Experiment switches for the compositor bypass ("direct to display"): --glasses-level normal|floating
        if let i = args.firstIndex(of: "--glasses-level"), i + 1 < args.count {
            window.level = ["normal": .normal, "floating": .floating, "status": .statusBar][args[i + 1]] ?? .screenSaver
        } else {
            window.level = .screenSaver
        }
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        window.backgroundColor = .black
        window.isOpaque = true
        window.hasShadow = false
        window.ignoresMouseEvents = true
        guard let view = makeSpaceView(frame: NSRect(origin: .zero, size: screen.frame.size)) else {
            abortGlasses("Metal setup failed")
            return
        }
        window.contentView = view
        window.setFrame(screen.frame, display: true)
        window.orderFrontRegardless()
        if args.contains("--glasses-fullscreen-mode") {
            // AppKit's dedicated full-screen view mode (may allow macOS to skip compositing).
            view.enterFullScreenMode(screen, withOptions: [.fullScreenModeAllScreens: false, .fullScreenModeApplicationPresentationOptions: 0])
        }
        glassesWindow = window
        Log.info("app", "rendering on display \(id) \(screen.localizedName) \(screen.frame) after \(startAttempts) steps")
        DisplayArranger.arrange(virtualIDs: displays.displayIDs, glassesID: id)
        cursorGuard.blockedDisplay = id
        cursorGuard.fallbackDisplay = mirrorSourceID() ?? CGMainDisplayID()
        cursorGuard.start()
        // Windows that open on the (covered) glasses display get moved to the MacBook screen.
        windowRescuer.hiddenDisplay = id
        windowRescuer.targetDisplay = mirrorSourceID() ?? CGMainDisplayID()
        windowRescuer.onUnmovable = { [weak self] apps in
            self?.statusMessage = "Hidden window(s) from \(apps.joined(separator: ", ")) — allow Accessibility so XREAL Spaces can move them"
        }
        windowRescuer.start()
        startWatchdog()
        if settings.outputMode == .glassesAnchored { startAutoRecenter() } else { startHeadUpdates(); spacePointer.start() }
        if settings.outputMode == .hostRender { scheduleHostRender() }
        if settings.outputMode.rendersFromHead, settings.savedGyroBias == nil, tracker.gyroBiasMeasuredThisSession == nil {
            statusMessage = "Calibrating: set the glasses down for 3 seconds once"
        }
        restartCaptures()
        logGlassesGeometry()
        startImu()
    }

    private func startWatchdog() {
        watchdog?.invalidate()
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkGlassesSafety() }
        }
        RunLoop.main.add(t, forMode: .common)
        watchdog = t
    }

    /// Pulls the view (and cursor guard) off the glasses the moment the setup becomes unsafe,
    /// e.g. macOS switching back to mirroring. Then tries to start again.
    private func checkGlassesSafety() {
        guard let w = glassesWindow else { return }
        let id = glassesTarget()
        let onRightScreen = id.map { target in (w.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == target } ?? false
        if let id, isSafeToCover(id), onRightScreen || w.screen == nil { return }
        Log.info("app", "WATCHDOG: display setup became unsafe; removing glasses view")
        removeGlassesView()
        if glassesSession { retryStart(after: 1) }
    }

    /// Takes the 3D view and cursor guard down but keeps the session (and virtual screens).
    private func removeGlassesView() {
        spacePointer.stop()
        cursorGuard.paused = false
        watchdog?.invalidate()
        watchdog = nil
        autoRecenterTimer?.invalidate()
        autoRecenterTimer = nil
        cursorGuard.stop()
        cursorGuard.blockedDisplay = nil
        windowRescuer.stop()
        (glassesWindow?.contentView as? SpaceView)?.stop()
        glassesWindow?.orderOut(nil)
        glassesWindow = nil
        leaveHostRender()
    }

    private func abortGlasses(_ message: String) {
        statusMessage = message
        Log.info("app", "giving up: \(message)")
        stopGlasses()
    }

    /// Never cover the built-in, the main display, or anything mirrored; require another usable screen.
    private func isSafeToCover(_ id: CGDirectDisplayID) -> Bool {
        guard CGDisplayIsBuiltin(id) == 0, CGDisplayIsMain(id) == 0, CGDisplayIsInMirrorSet(id) == 0 else { return false }
        let others = GlassesLink.activeDisplays().filter { $0.id != id && !displays.isOurs($0.id) && $0.vendor != VirtualDisplayManager.vendorID }
        return !others.isEmpty
    }

    /// Turns off mirroring involving the glasses and makes the built-in display main (this session only).
    private func makeGlassesExtended(_ glasses: CGDirectDisplayID) {
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &ids, &count)
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return }
        for d in ids where CGDisplayIsInMirrorSet(d) != 0 || d == glasses {
            CGConfigureDisplayMirrorOfDisplay(config, d, kCGNullDirectDisplay)
        }
        if let builtin = ids.first(where: { CGDisplayIsBuiltin($0) != 0 }) {
            // Main display = the one at the origin; put the glasses to its left.
            CGConfigureDisplayOrigin(config, builtin, 0, 0)
            CGConfigureDisplayOrigin(config, glasses, -Int32(CGDisplayPixelsWide(glasses)), 0)
        }
        // Permanent, like choosing "Extended" in System Settings; otherwise macOS re-applies its saved
        // mirror arrangement as soon as the set of displays changes.
        let err = CGCompleteDisplayConfiguration(config, .permanently)
        Log.info("app", "switched glasses \(glasses) from mirroring to extended: \(err.rawValue)")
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
        glassesSession = false
        removeGlassesView()
        if glassesModeApplied == .glassesAnchored, glassesTarget() != nil {
            control.set(.setUltraWide, 0) { Log.info("control", "UltraWide off: \($0)") }
        }
        glassesModeApplied = nil
        if !screensWanted { destroyDisplays() }
    }

    private func startImu() {
        guard !imuStarted else { return }
        imuStarted = true
        imu.start()
        control.connect { [control, weak self] ok in
            guard ok else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.recoverHostRenderIfNeeded() } }
            control.get(.softwareVersion) { [weak self] r in
                Log.info("control", "firmware: \(r)")
                if case .string(let v) = r { DispatchQueue.main.async { self?.glassesFirmware = v } }
            }
        }
    }

    /// Glasses-anchored: Anchor + UltraWide (3840x1080 canvas anchored by the glasses' chip).
    /// Mac-tracked: UltraWide off, Follow mode, stabilizer off (so the chip does not move the image).
    private func requestGlassesMode(_ mode: OutputMode) {
        guard settings.configureGlassesOnStart else { return }
        control.connect { [control] ok in
            guard ok else { Log.info("control", "control port unavailable"); return }
            switch mode {
            case .glassesAnchored:
                control.set(.setSpatialMode, 0) { Log.info("control", "Anchor mode: \($0)") }
                control.get(.getUltraWide) { state in
                    // Reply is empty (0) when off, or a value of 1 when on. Only switch it on if it is off.
                    if case .number(let v) = state, v == 1 {
                        Log.info("control", "UltraWide already on")
                    } else {
                        control.set(.setUltraWide, 1) { Log.info("control", "UltraWide on: \($0)") }
                    }
                }
            case .macTracked, .hostRender:
                control.set(.setUltraWide, 0) { Log.info("control", "UltraWide off: \($0)") }
                control.set(.setSpatialMode, 1) { Log.info("control", "Follow mode: \($0)") }
                control.set(.setStabilizer, 0) { Log.info("control", "stabilizer off: \($0)") }
            }
        }
    }

    // MARK: Host render (the glasses' X1 late-warps what we draw)
    //
    // We draw every screen from our head pose into a 1920x1200@60 frame, write the pose into the frame's top
    // two rows, and stream our head pose to the glasses' remote tracker per IMU sample. In scene mode 1 the X1
    // turns each 32-line strip from the frame's pose to the newest head pose as it lights up, so our render
    // latency and prediction error drop out, and screens can be anywhere: nothing ever recenters.

    /// Gets the glasses ready for host render; false = not yet (the caller retries).
    private func prepareHostRender(_ id: CGDirectDisplayID) -> Bool {
        let now = CACurrentMediaTime()
        // 1. Firmware: host render is known on 2.1.0+ (older firmware may not have it, and unknown messages can
        //    hang the glasses' control port).
        guard let firmware = glassesFirmware else {
            if now - firmwareAsked > 3 {
                firmwareAsked = now
                control.connect { [weak self, control] ok in
                    guard ok else { return }
                    control.get(.softwareVersion) { r in
                        let v: String = { if case .string(let v) = r { return v }; return "unknown" }()
                        DispatchQueue.main.async { self?.glassesFirmware = v }
                    }
                }
            }
            statusMessage = "Checking the glasses' firmware…"
            return false
        }
        if !HostRender.firmwareSupportsHostRender(firmware), !args.contains("--force-host-render") {
            Log.info("hostrender", "firmware \(firmware) predates host render (needs 2.1.0+); using glasses-anchored")
            settings.outputMode = .glassesAnchored
            settings.save()
            glassesModeRequestedAt = nil
            statusMessage = "Host render needs glasses firmware 2.1.0+ (you have \(firmware)). Update in the XREAL app; using Glasses-anchored for now."
            return false
        }
        // 2. The displays' real field of view, from the factory calibration (once).
        if settings.hostRenderTanX == nil {
            if !calibrationAsked {
                calibrationAsked = true
                hostCalibrationAskedAt = now
                control.connect { [weak self, control] ok in
                    guard ok else { return }
                    control.get(.config) { r in
                        var t: Double?
                        if case .string(let json) = r { t = HostRender.tanX(fromCalibration: Data(json.utf8)) }
                        DispatchQueue.main.async {
                            guard let self else { return }
                            if let t {
                                self.settings.hostRenderTanX = t
                                self.settings.save()
                                Log.info("hostrender", String(format: "factory calibration: displays %.1f° wide (tan %.4f)", 2 * atan(t) * 180 / .pi, t))
                            } else {
                                Log.info("hostrender", "no display calibration from the glasses; using \(HostRender.defaultTanX)")
                            }
                        }
                    }
                }
            }
            if now - hostCalibrationAskedAt < 4 { statusMessage = "Reading the glasses' calibration…"; return false }
        }
        // 3. 1920x1200, unscaled, at 60 Hz (host render takes 60 or 72 Hz only).
        if !GlassesLink.runs(id, width: 1920, height: 1200, hz: 60) {
            if now - hostModeSetAt > 4 {
                hostModeSetAt = now
                hostModeTries += 1
                let result = GlassesLink.setMode(id, width: 1920, height: 1200, hz: 60)
                Log.info("hostrender", "glasses display: \(result)")
                if hostModeTries > 4 {
                    hostModeTries = 0
                    abortGlasses("The glasses don't offer 1920x1200 at 60 Hz (\(result))")
                    return false
                }
            }
            statusMessage = "Setting the glasses to 1920x1200 at 60 Hz…"
            return false
        }
        hostModeTries = 0
        return true
    }

    /// Host render goes on once the frames carry their records.
    private func scheduleHostRender() {
        hostEngageWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.engageHostRender() }
        hostEngageWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: w)
    }

    private func engageHostRender() {
        guard glassesWindow != nil, settings.outputMode == .hostRender, !hostLink.isRunning else { return }
        UserDefaults.standard.set(true, forKey: Self.hostRenderFlag)      // undone next launch if we die
        hostHeld = nil
        let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        let log = GlassesNetLog()
        log.onStatus = { [weak self] held, line in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.hostRenderStatus(held: held, line: line) } }
        }
        let logging = log.start(path: logs.appendingPathComponent("XrealSpaces-glasses-\(stamp).log").path)
        netLog = logging ? log : nil
        if !logging { Log.info("hostrender", "can't listen for the glasses' log (port 51989); status won't be checked") }
        hostLink.start()
        DispatchQueue.global(qos: .userInitiated).async { [hostLink, weak self] in
            if logging { hostLink.setNetLog(true) }
            hostLink.enter { status in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        if status == 0 {
                            Log.info("hostrender", "host render on: scene mode 1, glasses mode LSR")
                            self.statusMessage = ""
                        } else {
                            Log.info("hostrender", "the glasses refused host render: \(status.map { "status \($0)" } ?? "no answer")")
                            self.statusMessage = "The glasses refused host render (\(status.map { "\($0)" } ?? "no answer"))"
                            self.leaveHostRender()
                        }
                    }
                }
            }
        }
        hostStatsTimer?.invalidate()
        let t = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let (sent, failed) = self.hostLink.takeStats()
                let held = self.hostHeld.map { $0 ? "holding" : "NOT holding" } ?? "unknown"
                Log.info("hostrender", String(format: "%.0f poses/s, %d not sent; glasses %@", Double(sent) / 5, failed, held))
            }
        }
        RunLoop.main.add(t, forMode: .common)
        hostStatsTimer = t
    }

    /// The compositor's status line (every 1000 frames): scene 1 with the remote tracker = holding.
    private func hostRenderStatus(held: Bool, line: String) {
        guard held != hostHeld else { return }
        hostHeld = held
        if held {
            Log.info("hostrender", "the glasses are holding the picture (scene 1, remote tracker)")
            statusMessage = ""
        } else {
            Log.info("hostrender", "the glasses are NOT holding the picture: \(line)")
            statusMessage = "The glasses aren't holding the picture — stop (⌃⌥X) and start again"
        }
    }

    /// Scene mode 0 and the glasses' log off; the pose stream closed.
    private func leaveHostRender() {
        hostEngageWork?.cancel()
        hostEngageWork = nil
        hostStatsTimer?.invalidate()
        hostStatsTimer = nil
        guard hostLink.isRunning else { return }
        if netLog != nil { hostLink.setNetLog(false) }
        hostLink.leave()
        hostLink.stop()
        netLog?.stop()
        netLog = nil
        UserDefaults.standard.set(false, forKey: Self.hostRenderFlag)
        Log.info("hostrender", "host render off: scene mode 0")
    }

    /// A run that died in host render left the glasses' pilot in scene mode 1 (menu off, recenter refused).
    private func recoverHostRenderIfNeeded() {
        guard UserDefaults.standard.bool(forKey: Self.hostRenderFlag), !hostLink.isRunning else { return }
        UserDefaults.standard.set(false, forKey: Self.hostRenderFlag)
        DispatchQueue.global().async {
            let l = HostRenderLink()
            l.start()
            l.setNetLog(false)
            l.leave(timeout: 3)
            l.stop()
            Log.info("hostrender", "undid a host render session that didn't finish (scene mode 0)")
        }
    }

    // MARK: Glasses-anchored recentering (car / travel)
    private func startAutoRecenter() {
        autoRecenterTimer?.invalidate()
        resetPan()
        let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.autoRecenterTick() }
        }
        RunLoop.main.add(t, forMode: .common)
        autoRecenterTimer = t
    }

    /// Car mode (glasses-anchored): the picture slides inside the canvas as the car turns. Once the slide
    /// nears the margin, the glasses recenter on the head and the slide is re-based on the head's angle
    /// relative to the car — so there is no overshoot and no snap during the turn itself.
    private func autoRecenterTick() {
        guard settings.outputMode == .glassesAnchored, settings.motionMode == .vehicle, glassesWindow != nil else { return }
        let now = CACurrentMediaTime()
        guard now - lastGlassesRecenter > 1.0 else { return }
        let (pose, _, age) = tracker.pose(at: now)
        guard age < 0.25 else { return }
        let headYaw = HeadTracker.yaw(of: pose.orientation)          // relative to car-forward (vehicle mode)
        let f = pose.orientation.act(Frame.forward)
        let pitchDeg = asin(max(-1, min(1, f.y))) * 180 / .pi
        let speed = simd_length(pose.angularVelocity) * 180 / .pi
        let p = sourceLock.withLock { pan }
        let slideDeg = p.offset(carHeading: tracker.vehicleHeading) * 180 / .pi * settings.carCompensationStrength
        let margin = settings.carSlideMarginDegrees
        // Re-anchor only when the slide uses most of the margin AND the head is looking straight ahead —
        // level (the glasses recenter on pitch too) and near car-forward — and has been steady for 0.5 s.
        let headReady = abs(headYaw * 180 / .pi) < 0.6 * margin && abs(pitchDeg) < 6 && speed < 8
        if !headReady { steadySince = nil; return }
        if steadySince == nil { steadySince = now }
        guard abs(slideDeg) > 0.7 * margin, now - steadySince! >= 0.5 else { return }
        steadySince = nil
        glassesRecenter(reason: String(format: "slide %.1f°, head yaw %.1f° pitch %.1f°", slideDeg, headYaw * 180 / .pi, pitchDeg), headYaw: headYaw)
    }

    private func resetPan() {
        sourceLock.withLock { pan.glassesRecentered(carHeading: tracker.vehicleHeading, headYawRelativeToCar: 0) }
    }

    /// Re-anchors the glasses' canvas at the current head direction and re-bases the slide to match.
    private func glassesRecenter(reason: String, headYaw: Double) {
        lastGlassesRecenter = CACurrentMediaTime()
        let car = tracker.vehicleHeading
        control.recenterGlasses { [weak self] r in
            Log.info("control", "recenter (\(reason)): \(r)")
            // Apply the new slide when the glasses confirm (they re-anchor on receipt).
            DispatchQueue.main.async {
                guard let self else { return }
                self.sourceLock.withLock { self.pan.glassesRecentered(carHeading: car, headYawRelativeToCar: headYaw) }
            }
        }
    }

    private func makeSpaceView(frame: NSRect) -> SpaceView? {
        do {
            let v = try SpaceView(frame: frame, device: device)
            v.source = self
            v.diagonalFOV = settings.diagonalFOV
            v.sceneProvider = { [space] _ in space.scene() }
            if settings.outputMode == .hostRender {
                // The frame spans the displays' real angle (1920x1200: tanY = tanX * 1200 / 1920); the record
                // carries the pose each frame was drawn from, naming our pose stream only while it is fed.
                let tx = settings.hostRenderTanX ?? HostRender.defaultTanX
                let size = (GlassesLink.screen(for: glassesTarget() ?? 0)?.frame.size).map { ($0.width, $0.height) } ?? (1920, 1200)
                let ty = tx * Double(size.1) / Double(size.0)
                v.hostTangents = (tx, ty)
                let counter = FrameCounter()
                v.hostRecord = { [hostLink] q, width in
                    let named = hostLink.isFed
                    return HostRender.recordRow(named ? HostRender.xyzw(q) : SIMD4(0, 0, 0, 1), tanX: Float(tx), tanY: Float(ty),
                                                poseNs: 0, frame: counter.next(), named: named, width: width)
                }
                v.onRecordCheck = { ok, w, h in
                    Log.info("hostrender", ok ? "frame record check: decodes exactly (\(w)x\(h) drawable)"
                                              : "frame record check FAILED on a \(w)x\(h) drawable: the glasses can't read it")
                }
                Log.info("hostrender", String(format: "picture spans %.1f° x %.1f° (tan %.4f x %.4f)", 2 * atan(tx) * 180 / .pi, 2 * atan(ty) * 180 / .pi, tx, ty))
            }
            v.flat = settings.outputMode == .glassesAnchored
            v.flatInsetProvider = { [weak self] canvasWidthPx in
                guard let self else { return 0 }
                let (active, margin, ppd) = self.sourceLock.withLock { (self.panActive, self.panMarginDegrees, self.panPxPerDegree) }
                return active ? min(0.3, margin * ppd / canvasWidthPx) : 0
            }
            v.flatPanProvider = { [weak self] in self?.panPixels() ?? 0 }
            v.poseProvider = { [tracker, weak self] target in
                let extra = self?.sourceLock.withLock { self?.predictionOffset ?? 0.02 } ?? 0.02
                return tracker.pose(at: target + extra).predicted
            }
            if let i = args.firstIndex(of: "--latch-lead"), i + 1 < args.count, let ms = Double(args[i + 1]) {
                v.poseLeadTime = ms / 1000      // experiment: how long before the target the pose is read
            }
            v.onPresentStats = { mean, mx, late in
                Log.info("render", String(format: "present delay vs target: mean %.2f ms, max %.2f ms, late frames %d", mean, mx, late))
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

    // MARK: Preview window ("virtual glasses": test layouts, handles and tracking without the glasses)
    @objc private func showPreview() {
        if let p = preview { p.show(); return }
        let p = PreviewController(space: space, device: device, source: self, tracker: tracker, settings: { [weak self] in self?.settings })
        p.onResetLayout = { [weak self] in self?.resetLayout() }
        p.onClose = { [weak self] in
            guard let self else { return }
            self.preview = nil
            if !self.screensWanted { self.destroyDisplays() }
        }
        preview = p
        p.show()
        startHeadUpdates()
        let before = displays.displayIDs
        createDisplays()
        if displays.displayIDs == before { restartCaptures() }   // createDisplays restarts them when displays change
    }

    /// Feeds the head pose to the space (see-through, look-to-focus) ~60 times a second.
    private func startHeadUpdates() {
        guard headUpdateTimer == nil else { return }
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let p = self.preview, p.isUsingSimulatedHead {
                    self.space.update(head: p.headPose)
                } else if self.glassesWindow != nil, self.settings.outputMode.rendersFromHead {
                    self.space.update(head: self.tracker.pose(at: CACurrentMediaTime()).pose.orientation)
                }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        headUpdateTimer = t
    }

    /// Look-to-focus: move the pointer to the screen you are looking at and give its window focus.
    private func focusScreen(_ s: ScreenPlacement) {
        guard let id = displayID(for: s.source) else { return }
        let b = CGDisplayBounds(id)
        let mouse = CGEvent(source: nil)?.location ?? .zero
        if b.contains(mouse) { return }                       // already there
        lastPointer[displayKey(for: s.source)] = lastPointer[displayKey(for: s.source)] ?? CGPoint(x: b.midX, y: b.midY)
        // Remember where the pointer was on the screen we leave, and return to the last spot on the new one.
        for src in space.layout.screens.map(\.source) {
            if let d = displayID(for: src), CGDisplayBounds(d).contains(mouse) { lastPointer[displayKey(for: src)] = mouse }
        }
        let target = lastPointer[displayKey(for: s.source)]!
        CGWarpMouseCursorPosition(target)
        CGAssociateMouseAndMouseCursorPosition(1)
        WindowFocus.focusWindow(at: target)
        Log.info("space", "look-to-focus → \(s.source)")
    }
    private var lastPointer: [String: CGPoint] = [:]
    private func displayKey(for source: ScreenSource) -> String { "\(source)" }

    /// The real display showing a screen source.
    private func displayID(for source: ScreenSource) -> CGDirectDisplayID? {
        switch source {
        case .mainDisplay: return mirrorSourceID()
        case .virtual(let i): return i < displays.displayIDs.count ? displays.displayIDs[i] : nil
        }
    }

    // MARK: Actions
    @objc private func recenter() {
        tracker.recenter()      // defines car-forward = where you look now
        if settings.outputMode == .glassesAnchored, glassesWindow != nil {
            glassesRecenter(reason: "manual", headYaw: 0)
        }
        Log.info("app", "recenter")
    }

    @objc private func setOutputMode(_ sender: NSMenuItem) {
        applyOutputMode(OutputMode.allCases[sender.tag])
    }

    private func applyOutputMode(_ mode: OutputMode) {
        guard mode != settings.outputMode else { return }
        settings.outputMode = mode
        settings.save()
        applyMotionMode()
        Log.info("app", "output mode \(mode.rawValue)")
        if glassesSession {
            // Restart the session in the new mode (switches the glasses' mode too).
            removeGlassesView()
            startAttempts = 0
            glassesModeRequestedAt = nil
            retryStart(after: 0.2)
        }
    }

    @objc private func toggleGlasses() {
        if glassesWindow == nil && !glassesSession {
            userStopped = false
            startGlasses()
        } else {
            userStopped = true
            stopGlasses()
        }
    }

    @objc private func selectLayout(_ sender: NSMenuItem) {
        guard let preset = sender.representedObject as? SpaceLayoutPreset else { return }
        space.setLayout(preset)
    }

    /// Puts every screen back where the layout starts (built-in presets), or the Dual default for custom layouts.
    @objc func resetLayout() {
        let preset = SpaceLayoutPreset.builtIn.first { $0.name == space.layout.name } ?? .dual
        space.setLayout(preset)
        tracker.recenter()
        Log.info("space", "layout reset to \(preset.name)")
    }

    @objc private func saveLayoutFromMenu() {
        let a = NSAlert()
        a.messageText = "Save Layout"
        a.informativeText = "Name for the current arrangement of screens:"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = space.layout.name.hasPrefix("My ") ? space.layout.name : "My Layout"
        a.accessoryView = field
        a.addButton(withTitle: "Save"); a.addButton(withTitle: "Cancel")
        NSApp.activate()
        guard a.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty else { return }
        var l = space.layout
        l.name = field.stringValue
        settings.savedLayouts.removeAll { $0.name == l.name }
        settings.savedLayouts.append(l)
        settings.save()
        space.setLayout(l)
    }

    @objc private func deleteLayout(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        settings.savedLayouts.removeAll { $0.name == name }
        settings.save()
    }

    @objc private func showSettings() { settingsWindow.show(actions: self) }

    @objc private func toggleSeeThrough() {
        settings.seeThrough.toggle(); settings.save()
        space.seeThroughEnabled = settings.seeThrough
    }

    @objc private func toggleLookToFocus() {
        settings.lookToFocus.toggle(); settings.save()
        space.lookToFocusEnabled = settings.lookToFocus
    }

    @objc private func setLatency(_ sender: NSMenuItem) {
        settings.extraPrediction = Double(sender.tag) / 1000
        settings.save()
        publishSourceSnapshot()
        Log.info("render", "latency compensation \(sender.tag) ms")
    }

    @objc private func toggleCurved() {
        let curved = space.layout.screens.first?.curvature ?? 1 > 0
        space.setCurvature(curved ? 0 : 1)
    }

    private func nudgeLatency(_ deltaMs: Int) {
        let ms = max(0, min(60, Int((settings.extraPrediction * 1000).rounded()) + deltaMs))
        settings.extraPrediction = Double(ms) / 1000
        settings.save()
        publishSourceSnapshot()
        Log.info("render", "latency compensation \(ms) ms")
        // Show the value in the menu bar (visible in the glasses on the MacBook screen) for 3 s.
        statusItem.button?.title = " \(ms) ms"
        titleResetWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.statusItem.button?.title = "" }
        titleResetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    /// Levels the screens to the current head pose (hold your head level, look straight ahead).
    @objc func levelNow() {
        if settings.outputMode == .glassesAnchored, glassesWindow != nil {
            glassesRecenter(reason: "level", headYaw: 0)       // the glasses re-level their own canvas
            flashTitle(" level")
            return
        }
        guard let c = tracker.levelCorrectionForCurrentPose() else { flashTitle(" no tracking"); return }
        setLevel(pitch: c.pitch, roll: c.roll)
        tracker.recenter()
        Log.info("tracking", String(format: "leveled: pitch %+.1f° roll %+.1f°", c.pitch, c.roll))
        flashTitle(String(format: " level %+.1f° / %+.1f°", c.pitch, c.roll))
    }

    func applyFilterChoice() {
        var t = tracker.currentTuning
        t.useESKF = !settings.classicFilter
        tracker.setTuning(t)
        Log.info("tracking", "filter: \(settings.classicFilter ? "classic" : "Kalman")")
    }

    func setLevel(pitch: Double, roll: Double) {
        settings.levelPitch = pitch
        settings.levelRoll = roll
        settings.save()
        tracker.setLevel(pitch: pitch, roll: roll)
    }

    /// Shows a short message next to the menu bar icon (visible in the glasses on the MacBook screen).
    private func flashTitle(_ text: String) {
        statusItem.button?.title = text
        titleResetWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.statusItem.button?.title = "" }
        titleResetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    private func saveGyroCalibration() {
        guard let b = tracker.gyroBiasMeasuredThisSession else { return }
        let v = [b.x, b.y, b.z]
        let k = tracker.temperatureSlope
        let kv = [k.x, k.y, k.z]
        let slopeChanged = kv != (settings.savedBiasPerDegree ?? [0, 0, 0]) && simd_length(k) > 0
        if let old = settings.savedGyroBias, old.count == 3, zip(old, v).allSatisfy({ abs($0 - $1) < 0.0002 }), !slopeChanged { return }
        settings.savedGyroBias = v
        settings.calibrationVersion = 2
        if simd_length(k) > 0 { settings.savedBiasPerDegree = kv }
        settings.save()
        Log.info("tracking", String(format: "saved gyro calibration %.3f %.3f %.3f °/s", b.x * 57.3, b.y * 57.3, b.z * 57.3))
        if statusMessage.hasPrefix("Calibrating") { statusMessage = "" }
    }

    @objc private func toggleCarMode() {
        settings.motionMode = settings.motionMode == .vehicle ? .world : .vehicle
        settings.save()
        applyMotionMode()
        recenter()
    }

    @objc private func setCarStrength(_ sender: NSMenuItem) {
        settings.carCompensationStrength = Double(sender.tag) / 100
        settings.save()
        publishSourceSnapshot()
    }

    private func applyMotionMode() {
        switch settings.motionMode {
        case .world:
            if !recorder.isRecording { macMotion.stop() }
            tracker.setVehicleMode(false)
            tracker.setFollow(timeConstant: nil)
            tracker.setSmoothing(minCutoff: nil)
        case .vehicle:
            tracker.setVehicleMode(true)
            tracker.setCarRotationCutoff(hz: settings.carRotationCutoffHz)   // 0 = none (best in simulation)
            // Host render: the glasses warp to the pose we stream, so it must be the true head (never smoothed).
            tracker.setSmoothing(minCutoff: settings.outputMode == .hostRender ? nil : settings.smoothingMinCutoff)
            if !macMotion.start() { Log.info("motion", "MacBook motion sensors unavailable") }
            tracker.setFollow(timeConstant: settings.vehicleDriftSeconds > 0 ? settings.vehicleDriftSeconds : nil)
        }
        resetPan()
        publishSourceSnapshot()
        Log.info("motion", "mode \(settings.motionMode.rawValue)")
    }

    @objc private func toggleSmoothing() {
        settings.smoothingMinCutoff = settings.smoothingMinCutoff == nil ? 1.2 : nil
        settings.save()
        applyMotionMode()
    }

    @objc private func toggleRecording() {
        if recorder.isRecording {
            recorder.stop()
            Log.info("record", "saved \(recorder.url?.path ?? "?")")
            applyMotionMode()   // may stop the MacBook sensors again
        } else if let u = recorder.start() {
            macMotion.start()   // record the MacBook stream in every mode
            Log.info("record", "recording to \(u.path)")
        }
    }

    @objc private func resetTracking() {
        tracker.resetFusion()
    }

    @objc private func openScreenRecordingSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    @objc private func openAccessibilitySettings() {
        windowRescuer.requestPermission()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    @objc private func openLogFile() {
        NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/XrealSpaces.log"))
    }


    // MARK: Menu
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let usb = GlassesLink.usbDevices()
        let st = tracker.currentStats
        menu.addItem(disabled(usb.isEmpty ? "Glasses: not connected" : "Glasses: \(usb.map(\.name).joined(separator: ", "))"))
        menu.addItem(disabled(String(format: "Head tracking: %@%@", imuState, st.sampleRate > 0 ? String(format: " · %.0f Hz", st.sampleRate) : "")))
        if !renderStats.isEmpty { menu.addItem(disabled("Render: \(renderStats)")) }
        if !statusMessage.isEmpty { menu.addItem(disabled("⚠︎ \(statusMessage)")) }
        if macMotion.isRunning {
            let m = macMotion.snapshot
            let car = tracker.carStats
            let tilt = acos(min(1, car.mountUp.y)) * 180 / .pi
            menu.addItem(disabled(String(format: "MacBook motion: %.0f Hz · turning %+.1f°/s · laptop tilt %.0f°%@%@",
                                         m.rate, m.turnRate * 180 / .pi, tilt, car.active ? " · compensating" : "",
                                         car.calibrated ? "" : " · calibrating")))
        }
        menu.addItem(.separator())
        menu.addItem(item(glassesWindow == nil && !glassesSession ? "Show Screens in Glasses" : "Stop Showing in Glasses", #selector(toggleGlasses)))
        let rc = item("Recenter  (⌃⌥R)", #selector(recenter))
        menu.addItem(rc)
        menu.addItem(item("Level Screens  (⌃⌥L — head level, look straight)", #selector(levelNow)))
        let car = item("Car Mode", #selector(toggleCarMode))
        car.state = settings.motionMode == .vehicle ? .on : .off
        menu.addItem(car)
        if settings.motionMode == .vehicle {
            menu.addItem(disabled("   Keep the MacBook on a seat or console"))
        }
        // Layouts: presets and saved arrangements.
        let layoutItem = NSMenuItem(title: "Layout: \(space.layout.name)", action: nil, keyEquivalent: "")
        let lm = NSMenu()
        for p in SpaceLayoutPreset.builtIn {
            let it = item(p.name, #selector(selectLayout(_:)))
            it.representedObject = p
            it.state = space.layout.name == p.name ? .on : .off
            lm.addItem(it)
        }
        if !settings.savedLayouts.isEmpty {
            lm.addItem(.separator())
            for p in settings.savedLayouts {
                let it = item(p.name, #selector(selectLayout(_:)))
                it.representedObject = p
                it.state = space.layout.name == p.name ? .on : .off
                lm.addItem(it)
            }
            let del = NSMenuItem(title: "Delete Saved Layout", action: nil, keyEquivalent: "")
            let dm = NSMenu()
            for p in settings.savedLayouts {
                let it = item(p.name, #selector(deleteLayout(_:)))
                it.representedObject = p.name
                dm.addItem(it)
            }
            del.submenu = dm
            lm.addItem(del)
        }
        lm.addItem(.separator())
        lm.addItem(item("Reset Layout", #selector(resetLayout)))
        lm.addItem(item("Save Current Layout…", #selector(saveLayoutFromMenu)))
        let curved = item("Curved Screens", #selector(toggleCurved))
        curved.state = (space.layout.screens.first?.curvature ?? 1) > 0 ? .on : .off
        lm.addItem(curved)
        layoutItem.submenu = lm
        menu.addItem(layoutItem)
        let ltf = item("Look to Focus", #selector(toggleLookToFocus))
        ltf.state = settings.lookToFocus ? .on : .off
        menu.addItem(ltf)
        let seeThroughItem = item("See-Through When Looking Down", #selector(toggleSeeThrough))
        seeThroughItem.state = settings.seeThrough ? .on : .off
        menu.addItem(seeThroughItem)
        menu.addItem(item("Virtual Glasses (preview & arrange)", #selector(showPreview)))
        let prefs = item("Settings…", #selector(showSettings))
        prefs.keyEquivalent = ","
        menu.addItem(prefs)
        if settings.outputMode == .macTracked {
            menu.addItem(disabled(String(format: "Latency: %.0f ms   (⌃⌥← / ⌃⌥→ to tune)", settings.extraPrediction * 1000)))
        }
        menu.addItem(disabled("Emergency stop: ⌃⌥X"))
        if !CGPreflightScreenCaptureAccess() {
            menu.addItem(item("Grant Screen Recording Permission…", #selector(openScreenRecordingSettings)))
        }
        if !WindowRescuer.isTrusted {
            menu.addItem(item("Allow Accessibility (rescues hidden windows)…", #selector(openAccessibilitySettings)))
        }
        menu.addItem(.separator())

        // Everything else lives under Advanced.
        let adv = NSMenuItem(title: "Advanced", action: nil, keyEquivalent: "")
        let am = NSMenu()
        let modeLabels: [(OutputMode, String)] = [(.hostRender, "Display: Host render — screens anywhere (recommended)"), (.glassesAnchored, "Display: Glasses-anchored canvas"), (.macTracked, "Display: Mac-tracked 3D")]
        for (m, label) in modeLabels {
            let it = item(label, #selector(setOutputMode(_:)))
            it.tag = OutputMode.allCases.firstIndex(of: m) ?? 0
            it.state = settings.outputMode == m ? .on : .off
            am.addItem(it)
        }
        am.addItem(.separator())
        am.addItem(submenu("Car Turn Strength", options: [(80, "80%"), (90, "90%"), (100, "100% (default)"), (110, "110%"), (120, "120%")],
                           current: Int((settings.carCompensationStrength * 100).rounded()), action: #selector(setCarStrength(_:))))
        if settings.outputMode == .macTracked {
            am.addItem(.separator())
            am.addItem(submenu("Latency Compensation", options: [(0, "0 ms"), (10, "10 ms"), (20, "20 ms"), (30, "30 ms"), (40, "40 ms")],
                               current: Int((settings.extraPrediction * 1000).rounded()), action: #selector(setLatency(_:))))
            let smooth = item("Steady Screens (smoothing)", #selector(toggleSmoothing))
            smooth.state = settings.smoothingMinCutoff != nil ? .on : .off
            am.addItem(smooth)
        }
        am.addItem(.separator())
        am.addItem(item(recorder.isRecording ? "Stop Recording Motion" : "Record Motion (for tuning)", #selector(toggleRecording)))
        am.addItem(item("Reset Head Tracking", #selector(resetTracking)))
        am.addItem(item("Open Log", #selector(openLogFile)))
        adv.submenu = am
        menu.addItem(adv)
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

// MARK: - Settings window

extension AppController: SettingsActions {
    var currentSettings: Settings { settings }
    var currentLayout: SpaceLayoutPreset { space.layout }

    var calibrationStatus: String {
        if tracker.gyroBiasMeasuredThisSession != nil { return "Calibrated this session" }
        if settings.savedGyroBias != nil { return "Using saved calibration" }
        return "Not yet — set the glasses down for 3 s"
    }

    var glassesStatus: String {
        let usb = GlassesLink.usbDevices()
        guard let g = usb.first else { return "Not connected" }
        return glassesWindow != nil ? "\(g.name) — showing screens" : "\(g.name) — connected"
    }

    func apply(_ change: (inout Settings) -> Void) {
        var new = settings
        change(&new)
        let old = settings
        let targetMode = new.outputMode
        new.outputMode = old.outputMode           // applied below through the safe session restart
        settings = new
        settings.save()
        if new.motionMode != old.motionMode || new.smoothingMinCutoff != old.smoothingMinCutoff { applyMotionMode() }
        if new.classicFilter != old.classicFilter { applyFilterChoice() }
        space.lookToFocusEnabled = settings.lookToFocus
        space.seeThroughEnabled = settings.seeThrough
        publishSourceSnapshot()
        if targetMode != old.outputMode { applyOutputMode(targetMode) }
    }

    func chooseLayout(_ p: SpaceLayoutPreset) { space.setLayout(p) }

    func saveLayout(named name: String) {
        guard !name.isEmpty else { return }
        var l = space.layout
        l.name = name
        settings.savedLayouts.removeAll { $0.name == name }
        settings.savedLayouts.append(l)
        settings.save()
        space.setLayout(l)
    }

    func deleteLayout(named name: String) {
        settings.savedLayouts.removeAll { $0.name == name }
        settings.save()
    }

    func setGlassesBrightness(_ level: Int) {
        control.connect { [control] ok in
            guard ok else { return }
            control.set(.brightness, UInt32(max(0, min(9, level)))) { Log.info("control", "brightness \(level): \($0)") }
        }
    }

    func showVirtualGlasses() { showPreview() }
    func levelFromCurrentPose() { levelNow() }
    func resetCurrentLayout() { resetLayout() }

    func recalibrateGyro() {
        settings.savedGyroBias = nil
        settings.savedBiasPerDegree = nil
        settings.save()
        tracker.clearGyroCalibration()
        statusMessage = "Calibrating: set the glasses down for 3 seconds once"
        Log.info("tracking", "gyro calibration cleared — waiting for a rest")
    }
    func openLog() { openLogFile() }
}

/// Frame numbers for host render records (render thread).
final class FrameCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n: UInt64 = 0
    func next() -> UInt64 { lock.withLock { n += 1; return n } }
}
