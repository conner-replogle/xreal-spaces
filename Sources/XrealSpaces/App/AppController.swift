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
    private let cursorGuard = CursorGuard()
    private let recorder = MotionRecorder()
    private let windowRescuer = WindowRescuer()
    private var statusItem: NSStatusItem!
    private var previewWindow: NSWindow?
    private var glassesWindow: NSWindow?
    private var hotKey: HotKey?
    private var stopHotKey: HotKey?
    private var latencyDownKey: HotKey?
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
    private var autoRecenterTimer: Timer?
    private var recenterBaseline = 0.0
    private var lastGlassesRecenter = 0.0
    private var steadySince: Double?
    private var imuState = "off"
    private var imuStarted = false
    private var renderStats = ""
    private let args = CommandLine.arguments

    // MARK: ScreenSource (called from the render thread; reads a lock-protected snapshot)
    private let sourceLock = NSLock()
    nonisolated(unsafe) private var sourceCaptures: [DisplayCapture] = []
    nonisolated(unsafe) private var sourcePlaceholderCount = 2
    nonisolated(unsafe) private var sourceDefaultAspect = 9.0 / 16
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

    nonisolated var screenCount: Int {
        sourceLock.withLock { sourceCaptures.isEmpty ? sourcePlaceholderCount : sourceCaptures.count }
    }
    nonisolated func frame(for index: Int) -> (CVMetalTexture, MTLTexture, Int)? {
        let c = sourceLock.withLock { index < sourceCaptures.count ? sourceCaptures[index] : nil }
        return c?.currentFrame()
    }
    nonisolated func aspect(for index: Int) -> Double {
        let c = sourceLock.withLock { index < sourceCaptures.count ? sourceCaptures[index] : nil }
        return c?.contentAspect ?? sourceLock.withLock { sourceDefaultAspect }
    }

    private func publishSourceSnapshot() {
        let caps = captures
        let placeholders = settings.screenCount + (settings.mirrorMainDisplay ? 1 : 0)
        let aspect = Double(settings.pointsHigh) / Double(settings.pointsWide)
        sourceLock.withLock {
            sourceCaptures = caps
            sourcePlaceholderCount = placeholders
            sourceDefaultAspect = aspect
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
        // ⌃⌥← / ⌃⌥→ = latency compensation −/+ 2 ms (tune while wearing the glasses).
        latencyDownKey = HotKey(keyCode: UInt32(kVK_LeftArrow), modifiers: UInt32(controlKey | optionKey)) { [weak self] in
            MainActor.assumeIsolated { self?.nudgeLatency(-2) }
        }
        latencyUpKey = HotKey(keyCode: UInt32(kVK_RightArrow), modifiers: UInt32(controlKey | optionKey)) { [weak self] in
            MainActor.assumeIsolated { self?.nudgeLatency(+2) }
        }
        // Start from the last saved gyro calibration so tracking does not drift even if the glasses are
        // put on immediately; keep it up to date whenever they rest still.
        if let b = settings.savedGyroBias, b.count == 3 {
            tracker.seedGyroBias(SIMD3(b[0], b[1], b[2]))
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
                self.statusMessage = "Stopped (⌃⌥X). Use the menu to show screens again."
                Log.info("app", "emergency stop")
            }
        }

        imu.onSample = { [tracker, recorder] s, t in
            tracker.ingest(s, hostTime: t)
            recorder.record("h", t, SIMD3(Double(s.gyro.x), Double(s.gyro.y), Double(s.gyro.z)),
                            SIMD3(Double(s.accel.x), Double(s.accel.y), Double(s.accel.z)))
        }
        macMotion.onSample = { [tracker, recorder] w, a, t in
            tracker.ingestCar(gyro: w, accel: a, hostTime: t)
            recorder.record("c", t, w, a)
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
        if args.contains("--glasses") || settings.autoStartOnPlug && GlassesLink.findGlassesDisplay(excluding: displays.displayIDs) != nil && !args.contains("--preview") {
            startGlasses()
        }
        logEnvironment()
    }

    func applicationWillTerminate(_ notification: Notification) {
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
        let spec = VirtualDisplayManager.Spec(pointsWide: settings.pointsWide, pointsHigh: settings.pointsHigh,
                                              hiDPI: settings.hiDPI, refreshRate: settings.refreshRate)
        let before = displays.displayIDs
        displays.ensure(count: settings.screenCount, spec: spec)
        if displays.displayIDs != before { restartCaptures() }
        if displays.displayIDs.count < settings.screenCount {
            // Creation fails while the display system is asleep; retry while the screens are wanted.
            Log.info("vdisplay", "only \(displays.displayIDs.count)/\(settings.screenCount) displays; retrying")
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
    private var screensWanted: Bool { glassesSession || glassesWindow != nil || previewWindow?.isVisible == true }

    private func destroyDisplays() {
        guard !displays.displayIDs.isEmpty || !captures.isEmpty else { return }
        Log.info("vdisplay", "removing virtual screens (macOS moves their windows back)")
        displays.destroyAll()
        restartCaptures()
    }

    /// The real screen to show straight ahead: the built-in display, else the main display.
    private func mirrorSourceID() -> CGDirectDisplayID? {
        guard settings.mirrorMainDisplay else { return nil }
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
        if glassesModeApplied != settings.outputMode, !wantWide {
            requestGlassesMode(.macTracked)   // Follow + stabilizer off (no display change needed)
        }
        glassesModeApplied = settings.outputMode
        // Create the extra screens first: macOS remembers an arrangement per set of displays, so adding
        // them can re-apply a saved "mirror" layout. Un-mirroring afterwards saves "extended" for this set.
        if displays.displayIDs.count < settings.screenCount {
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
        window.level = .screenSaver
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
        if settings.outputMode == .glassesAnchored { startAutoRecenter() }
        if settings.outputMode == .macTracked, settings.savedGyroBias == nil, tracker.gyroBiasMeasuredThisSession == nil {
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
        control.connect { [control] ok in
            guard ok else { return }
            control.get(.softwareVersion) { Log.info("control", "firmware: \($0)") }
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
            case .macTracked:
                control.set(.setUltraWide, 0) { Log.info("control", "UltraWide off: \($0)") }
                control.set(.setSpatialMode, 1) { Log.info("control", "Follow mode: \($0)") }
                control.set(.setStabilizer, 0) { Log.info("control", "stabilizer off: \($0)") }
            }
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
            v.layout = settings.layout
            v.diagonalFOV = settings.diagonalFOV
            v.flat = settings.outputMode == .glassesAnchored && previewWindow == nil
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
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.previewWindow = nil
                if !self.screensWanted { self.destroyDisplays() }
            }
        }
        createDisplays()
        restartCaptures()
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
        let mode = OutputMode.allCases[sender.tag]
        guard mode != settings.outputMode else { return }
        settings.outputMode = mode
        settings.save()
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

    @objc private func setScreenCount(_ sender: NSMenuItem) {
        settings.screenCount = sender.tag
        settings.save()
        publishSourceSnapshot()
        if screensWanted { createDisplays() }
    }

    @objc private func setDistance(_ sender: NSMenuItem) {
        settings.layout.radius = Double(sender.tag) / 100
        applyLayout()
    }

    @objc private func setSize(_ sender: NSMenuItem) {
        settings.layout.screenSpanDegrees = Double(sender.tag)
        applyLayout()
    }

    @objc private func setLatency(_ sender: NSMenuItem) {
        settings.extraPrediction = Double(sender.tag) / 1000
        settings.save()
        publishSourceSnapshot()
        Log.info("render", "latency compensation \(sender.tag) ms")
    }

    @objc private func toggleCurved() {
        settings.layout.curvature = settings.layout.curvature > 0 ? 0 : 1
        applyLayout()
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

    private func saveGyroCalibration() {
        guard let b = tracker.gyroBiasMeasuredThisSession else { return }
        let v = [b.x, b.y, b.z]
        if let old = settings.savedGyroBias, old.count == 3, zip(old, v).allSatisfy({ abs($0 - $1) < 0.0002 }) { return }
        settings.savedGyroBias = v
        settings.save()
        Log.info("tracking", String(format: "saved gyro calibration %.3f %.3f %.3f °/s", b.x * 57.3, b.y * 57.3, b.z * 57.3))
        if statusMessage.hasPrefix("Calibrating") { statusMessage = "" }
    }

    @objc private func toggleCarMode() {
        settings.motionMode = settings.motionMode == .vehicle ? .world : .vehicle
        settings.save()
        applyMotionMode()
        recenter()
        // Car mode changes the picture size (room to slide), so rebuild the layout.
        if let v = glassesWindow?.contentView as? SpaceView { v.layout = settings.layout }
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
            tracker.setSmoothing(minCutoff: settings.smoothingMinCutoff)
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
        let car = item("Car Mode", #selector(toggleCarMode))
        car.state = settings.motionMode == .vehicle ? .on : .off
        menu.addItem(car)
        if settings.motionMode == .vehicle {
            menu.addItem(disabled("   Keep the MacBook on a seat or console"))
        }
        menu.addItem(submenu("Extra Screens", options: [(0, "None"), (1, "1"), (2, "2")], current: settings.screenCount, action: #selector(setScreenCount(_:))))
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
        let modeLabels: [(OutputMode, String)] = [(.glassesAnchored, "Display: Glasses-anchored (recommended)"), (.macTracked, "Display: Mac-tracked 3D")]
        for (i, (m, label)) in modeLabels.enumerated() {
            let it = item(label, #selector(setOutputMode(_:)))
            it.tag = i
            it.state = settings.outputMode == m ? .on : .off
            am.addItem(it)
        }
        am.addItem(.separator())
        am.addItem(submenu("Car Turn Strength", options: [(80, "80%"), (90, "90%"), (100, "100% (default)"), (110, "110%"), (120, "120%")],
                           current: Int((settings.carCompensationStrength * 100).rounded()), action: #selector(setCarStrength(_:))))
        if settings.outputMode == .macTracked {
            am.addItem(.separator())
            am.addItem(submenu("Distance", options: [(100, "Near (1.0 m)"), (150, "Medium (1.5 m)"), (220, "Far (2.2 m)")],
                               current: Int(settings.layout.radius * 100), action: #selector(setDistance(_:))))
            am.addItem(submenu("Screen Size", options: [(30, "Small (30°)"), (40, "Medium (40°)"), (50, "Large (50°)"), (60, "Huge (60°)")],
                               current: Int(settings.layout.screenSpanDegrees), action: #selector(setSize(_:))))
            am.addItem(submenu("Latency Compensation", options: [(0, "0 ms"), (10, "10 ms"), (20, "20 ms"), (30, "30 ms"), (40, "40 ms")],
                               current: Int((settings.extraPrediction * 1000).rounded()), action: #selector(setLatency(_:))))
            let curved = item("Curved Layout", #selector(toggleCurved))
            curved.state = settings.layout.curvature > 0 ? .on : .off
            am.addItem(curved)
            let smooth = item("Steady Screens (smoothing)", #selector(toggleSmoothing))
            smooth.state = settings.smoothingMinCutoff != nil ? .on : .off
            am.addItem(smooth)
            am.addItem(item("Preview Window", #selector(showPreview)))
        }
        am.addItem(.separator())
        am.addItem(item(recorder.isRecording ? "Stop Recording Motion" : "Record Motion (for tuning)", #selector(toggleRecording)))
        am.addItem(item("Reset Head Tracking", #selector(resetTracking)))
        am.addItem(item("Open Log", #selector(openLog)))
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
