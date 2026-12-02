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
    /// The fixed 3×3 grid of screens with the Mac's screen below (screens never move; windows do).
    private lazy var space = SpaceController(layout: NineGrid.layout(macSize: CGDisplayBounds(CGMainDisplayID()).size))
    private lazy var spacePointer: SpacePointer = {
        let p = SpacePointer(space: space)
        p.displayFor = { [weak self] src in self?.displayID(for: src) }
        p.onTearOut = { [weak self] w in self?.addWindowItem(w) }
        p.shownRect = { [weak self] s in self?.shownRect(for: s) }
        // Focus follows clicks (sent on to the window), not the pointer passing over.
        p.onMacPointer = { [weak self] hit in self?.drawMacPointer(hit) }
        p.glassesDisplay = { [weak self] in self?.glassesTarget() }
        p.glassesWindow = { [weak self] in self?.glassesWindow }
        p.setGuardEnabled = { [weak self] on in self?.cursorGuard.paused = !on }
        p.gaze = { [weak self] in
            guard let self else { return (0, 0) }
            let f = self.tracker.pose(at: CACurrentMediaTime()).pose.orientation.act(SIMD3(0, 0, -1))
            return SpaceGeometry.angles(of: f)
        }
        return p
    }()
    private let windowPlacer = WindowPlacer()
    private var headUpdateTimer: Timer?
    private var preview: PreviewController?
    private let settingsWindow = SettingsWindowController()
    private var statusItem: NSStatusItem!
    private var glassesWindow: NSWindow?
    private var hotKey: HotKey?
    private var stopHotKey: HotKey?
    private var gridHotKey: HotKey?
    private var debugKeys: [HotKey] = []
    /// Debug switches: frame prediction (render thread reads it), raw gyro tracking.
    private let framePrediction = Locked(true)
    private var gyroOnly = false
    /// The world-locked reference sphere (render thread reads it).
    private let showReferenceGrid = Locked(false)
    private var biasSaveTimer: Timer?
    private var titleResetWork: DispatchWorkItem?
    private var statusMessage = ""
    private var unmirrorAttempts = 0
    /// True while we intend to show the glasses view (virtual screens may exist during start-up).
    private var glassesSession = false
    private var startAttempts = 0
    private var lastScreenChange = CACurrentMediaTime()
    private var watchdog: Timer?
    private var glassesModeRequestedAt: Double?
    private var shapeRequestedAt = 0.0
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
    private var recovering = false
    /// Record tangent scale (render thread reads it every frame) and the tangents we render with.
    /// The half-angle tangents we draw each frame for and write in its record (render thread reads them).
    private let frameTangents = Locked((HostRender.defaultTanX, HostRender.defaultTanX * 1200 / 1920))
    /// From the factory calibration (the displays' real angle), and the picture as the glasses place it.
    private var calibratedTangents = (HostRender.defaultTanX, HostRender.defaultTanX * 1200 / 1920)
    private var quadTangents: (Double, Double)?
    /// ⌃⌥F: draw for the picture size the glasses actually use (their status line's quad).
    private var fitToQuad = false
    /// The warp's stable plane, as XREAL's SDK sends it: 100 km ahead, i.e. rotation only. At 1.6 m (the reference
    /// implementation) the glasses add a per-eye parallax correction our centre-drawn frames don't match: the
    /// screens folded toward the wearer as they moved (fixed 2026-12-01). ⌃⌥D switches back to compare.
    private let planeDistance = Locked<Float>(100_000)
    private static let hostRenderFlag = "hostRenderEngaged"
    private var imuState = "off"
    private var imuStarted = false
    private var renderStats = ""
    private let args = CommandLine.arguments

    // MARK: TextureSource (called from the render thread; reads a lock-protected snapshot)
    private let sourceLock = NSLock()
    nonisolated(unsafe) private var sourceCaptures: [DisplayCapture] = []
    /// Extra head-pose prediction (seconds) on top of the display link's target time; read per frame.
    nonisolated(unsafe) private var predictionOffset = 0.020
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
        }
    }

    // MARK: Lifecycle
    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.info("app", "launch args=\(args.dropFirst().joined(separator: " "))")
        // One instance only: two would fight over the displays and the pointer. A start for the glasses
        // replaces another instance; a plain start leaves the running one alone.
        let me = NSRunningApplication.current
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0.processIdentifier != me.processIdentifier }
        if !others.isEmpty {
            if args.contains("--glasses") {
                Log.info("app", "another instance was running; closing it")
                others.forEach { $0.forceTerminate() }
            } else {
                Log.info("app", "already running; this start quits")
                NSApp.terminate(nil)
                return
            }
        }
        if args.contains("--reset-space") {
            // Windows on our displays went back to the Mac's screen when the last run's displays went away.
            settings.space = Self.macScreenOnly
            settings.save()
            Log.info("space", "reset: only the Mac's screen")
        }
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
        if settings.levelPitch != 0 || settings.levelRoll != 0 {
            // The old camera "level" tilted the camera away from the displays: screens swayed as the head
            // turned. Gravity defines level; the setting is gone.
            settings.levelPitch = 0; settings.levelRoll = 0; settings.save()
            Log.info("tracking", "removed the old level correction (a camera tilt)")
        }
        if let r = settings.displayRotation, r.count == 4 { applyFactoryMount(SIMD4(r[0], r[1], r[2], r[3]), firstTime: false) }
        applyTemperatureTable(settings.gyroTemperatureTable, save: false)
        applyFilterChoice()
        // Start from the last saved gyro calibration so tracking does not drift even if the glasses are
        // put on immediately; keep it up to date whenever they rest still.
        if settings.savedGyroBias != nil, (settings.calibrationVersion ?? 0) < 2 {
            Log.info("tracking", "discarding gyro calibration from the old estimator (may include head motion)")
            settings.savedGyroBias = nil
            settings.savedBiasPerDegree = nil
            settings.save()
        }
        if let b = settings.savedGyroBias, b.count == 3 {
            let k = settings.gyroTemperatureTable != nil ? nil : settings.savedBiasPerDegree.flatMap { $0.count == 3 ? SIMD3($0[0], $0[1], $0[2]) : nil }
            tracker.seedGyroBias(SIMD3(b[0], b[1], b[2]), perDegree: k)
            Log.info("tracking", String(format: "using saved gyro calibration %.3f %.3f %.3f °/s", b[0] * 57.3, b[1] * 57.3, b[2] * 57.3))
        }
        let saver = Timer(timeInterval: 20, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveGyroCalibration() }
        }
        RunLoop.main.add(saver, forMode: .common)
        biasSaveTimer = saver
        // ⌃⌥G = reference grid sphere (judge stability and distortion against it).
        gridHotKey = HotKey(keyCode: UInt32(kVK_ANSI_G), modifiers: UInt32(controlKey | optionKey)) { [weak self] in
            MainActor.assumeIsolated { self?.toggleReferenceGrid() }
        }
        // Debug while wearing the glasses: ⌃⌥P frame prediction on/off, ⌃⌥T raw gyro on/off, ⌃⌥M mark "I see it now".
        // ⌃⌥1…9: the front window onto screen 1…9 (row by row from the top left; 5 = straight ahead), filling it.
        sectionKeys = [UInt32(kVK_ANSI_1), UInt32(kVK_ANSI_2), UInt32(kVK_ANSI_3), UInt32(kVK_ANSI_4), UInt32(kVK_ANSI_5),
                       UInt32(kVK_ANSI_6), UInt32(kVK_ANSI_7), UInt32(kVK_ANSI_8), UInt32(kVK_ANSI_9)].enumerated().compactMap { i, key in
            HotKey(keyCode: key, modifiers: UInt32(controlKey | optionKey)) { [weak self] in
                MainActor.assumeIsolated { self?.moveFrontWindow(toScreen: i) }
            }
        }
        debugKeys = [
            HotKey(keyCode: UInt32(kVK_ANSI_P), modifiers: UInt32(controlKey | optionKey)) { [weak self] in
                MainActor.assumeIsolated { self?.toggleFramePrediction() }
            },
            HotKey(keyCode: UInt32(kVK_ANSI_T), modifiers: UInt32(controlKey | optionKey)) { [weak self] in
                MainActor.assumeIsolated { self?.toggleGyroOnly() }
            },
            HotKey(keyCode: UInt32(kVK_ANSI_M), modifiers: UInt32(controlKey | optionKey)) { [weak self] in
                MainActor.assumeIsolated { self?.markNow() }
            },
            HotKey(keyCode: UInt32(kVK_ANSI_F), modifiers: UInt32(controlKey | optionKey)) { [weak self] in
                MainActor.assumeIsolated { self?.toggleFitToQuad() }
            },
            HotKey(keyCode: UInt32(kVK_ANSI_D), modifiers: UInt32(controlKey | optionKey)) { [weak self] in
                MainActor.assumeIsolated { self?.togglePlane() }
            },
        ].compactMap { $0 }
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
        space.gridPlacement = settings.gridPlacement
        if !UserDefaults.standard.bool(forKey: "flatGridIntroduced2") {
            // The redesign (2026-12-01): flat panels edge to edge in a template, once.
            UserDefaults.standard.set(true, forKey: "flatGridIntroduced2")
            space.setCurvature(0)
            space.arrangeInTemplate()
            settings.space = space.layout
            settings.save()
        }
        space.aspectProvider = { [weak self] s in
            guard let self else { return 9.0 / 16 }
            if s.source == .window, let f = self.windowPlacer.frame(of: s.id), f.width > 0 { return f.height / f.width }
            let idx = self.space.textureIndex(for: s)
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
            // Moving items changes nothing on the Mac: the pointer crosses between items by the space (SpacePointer).
            // A new item's display is made once it has been put down: making a display reconfigures every
            // screen, which mid-carry made the first seconds stutter.
            if structural, self.holdDisplays { self.displaysPending = true; return }
            if self.displaysPending, !self.space.carrying, !self.space.isDragging {
                self.displaysPending = false
                self.holdDisplays = false
                self.makePendingDisplays()
                return
            }
            if structural, self.screensWanted {
                Log.info("space", "layout \(layout.name): \(layout.screens.count) screens (\(layout.virtualCount) virtual)")
                self.createDisplays()
                self.restartCaptures()
            }
        }
        space.onLookFocus = { [weak self] s in self?.focusScreen(s) }
        // The arrange layer (hold Fn): toolbar, window picker, templates, closing items.
        let ui = ArrangeUI(device: device)
        ui.listWindows = { [weak self] in
            WindowPlacer.openWindows(excluding: Set(self?.space.layout.screens.compactMap(\.window) ?? []))
        }
        ui.onAction = { [weak self] action in self?.arrangeAction(action) }
        space.ui = ui
        space.template = SpaceTemplate.builtIn.first { $0.name == settings.templateName } ?? .grid3x3
        space.onCloseItem = { [weak self] item in self?.closeItem(item) }
        windowPlacer.desk = { [weak self] in self?.displays.deskID }
        windowPlacer.afterSync = { [weak self] in
            guard let self else { return }
            for c in self.captures { if let item = c.item, let f = self.windowPlacer.frame(of: item) { c.followSize(f.size) } }
        }
        windowPlacer.items = { [weak self] in
            guard let self else { return [] }
            return self.space.layout.screens.compactMap { s in
                guard s.source == .window, let b = s.window else { return nil }
                let r = s.resolution ?? VirtualResolution(width: 1400, height: 900)
                return (s.id, b, CGSize(width: r.width, height: r.height))
            }
        }
        imu.onSample = { [tracker, recorder, hostLink] s, t in
            tracker.ingest(s, hostTime: t)
            if hostLink.isRunning {
                let (q, ready) = tracker.latestOrientation
                if ready {
                    let x = HostRender.xyzw(q)
                    hostLink.sendPose(x, timestampNs: s.timestampNs)
                    recorder.recordPose(t, x)
                }
            }
            recorder.record("h", t, SIMD3(Double(s.gyro.x), Double(s.gyro.y), Double(s.gyro.z)),
                            SIMD3(Double(s.accel.x), Double(s.accel.y), Double(s.accel.z)), temperature: Double(s.temperatureC))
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
        if !space.windowItems.isEmpty { displays.ensureDesk(refreshRate: settings.refreshRate) }
        Self.blackWallpaper(on: displays.displayIDs)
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
            arrangeDisplays(glassesID: g)
        }
    }

    /// The Mac's displays arranged like the space: the pointer crosses to the item in the direction it moves.
    /// Every rearrangement is a display reconfiguration that stalls all screens for a moment: none while an
    /// item is being moved or carried (once when it's put down), and bursts of requests become one.
    private func arrangeDisplays(glassesID: CGDirectDisplayID?) {
        arrangeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.space.isDragging || self.space.carrying { return }      // pointerUp asks again
            self.arrangeNow(glassesID: glassesID)
        }
        arrangeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }
    private var arrangeWork: DispatchWorkItem?

    private func arrangeNow(glassesID: CGDirectDisplayID?) {
        if displays.displayIDs.count == 8 {
            DisplayArranger.arrangeGrid(virtual: displays.displayIDs, glassesID: glassesID)   // the same grid as the space
        } else {
            DisplayArranger.arrange(virtualIDs: displays.displayIDs + [displays.deskID].compactMap { $0 }, glassesID: glassesID)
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
        // Asked on every mouse movement: remembered for a second (listing displays is slow).
        let now = CACurrentMediaTime()
        if let c = mirrorCache, now - c.time < 1 { return c.id }
        let id = findMirrorSource()
        mirrorCache = (id, now)
        return id
    }
    private var mirrorCache: (id: CGDirectDisplayID?, time: Double)?

    private func findMirrorSource() -> CGDirectDisplayID? {
        guard space.hasMainDisplay else { return nil }
        let glasses = glassesTarget()
        let all = GlassesLink.activeDisplays().filter { $0.id != glasses && !displays.isOurs($0.id) && $0.vendor != VirtualDisplayManager.vendorID }
        return (all.first(where: \.isBuiltin) ?? all.first(where: { $0.id == CGMainDisplayID() }) ?? all.first)?.id
    }

    /// Streams for every shown display. Streams that already show the right thing keep running (restarting
    /// them all blanked every screen for seconds whenever one item was added).
    private func restartCaptures() {
        enum Source: Equatable { case display(CGDirectDisplayID), window(UUID) }
        let displaySources = (screensWanted ? [mirrorSourceID()].compactMap { $0 } : []) + displays.displayIDs
        let sources: [Source] = displaySources.map { .display($0) }
            + (screensWanted && displays.deskID != nil ? space.windowItems.map { .window($0.id) } : [])
        var reusable = captures
        captures = sources.map { src in
            switch src {
            case .display(let id):
                if let i = reusable.firstIndex(where: { $0.displayID == id && $0.item == nil && !$0.failed }) { return reusable.remove(at: i) }
                // The screens around the Mac's show windows only (no desktop, menu bar or anything else).
                return DisplayCapture(displayID: id, device: device, windowsOnly: displays.isOurs(id))
            case .window(let item):
                if let i = reusable.firstIndex(where: { $0.item == item && !$0.failed }) { return reusable.remove(at: i) }
                return DisplayCapture(displayID: displays.deskID ?? 0, device: device, item: item,
                                      windowID: { [weak self] in self?.windowPlacer.windowID(of: item) })
            }
        }
        let old = reusable
        publishSourceSnapshot()
        let new = captures.filter { !$0.started }
        new.forEach { $0.started = true }
        let fps = settings.refreshRate
        Task {
            for c in old { await c.stop() }
            guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
                Log.info("capture", "Screen Recording permission not granted; showing placeholders")
                return
            }
            // Windows start right away; new displays get a moment for their HiDPI mode to settle first.
            for c in new where c.item != nil {
                do { try await c.start(fps: fps) } catch { Log.info("capture", "window stream failed: \(error.localizedDescription)") }
            }
            if new.contains(where: { $0.item == nil }) { try? await Task.sleep(nanoseconds: 1_500_000_000) }
            for c in new where c.item == nil {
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
        mirrorCache = nil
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
            arrangeDisplays(glassesID: target)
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
            // Still on USB: the display is reconnecting (e.g. changing shape) — wait for it.
            if !GlassesLink.usbDevices().isEmpty { retryStart(); return }
            abortGlasses("Glasses display not found")
            return
        }
        if !prepareHostRender(id) { retryStart(); return }
        // Create the extra screens first: macOS remembers an arrangement per set of displays, so adding
        // them can re-apply a saved "mirror" layout. Un-mirroring afterwards saves "extended" for this set.
        if displays.displayIDs.count < space.layout.virtualCount || (!space.windowItems.isEmpty && displays.deskID == nil) {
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
        arrangeDisplays(glassesID: id)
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
        startHeadUpdates()
        // The ordinary Mac pointer: the displays are arranged exactly like the screens in the space.
        captureRateTimer?.invalidate()
        let rt = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.updateCaptureRates() } }
        RunLoop.main.add(rt, forMode: .common)
        captureRateTimer = rt
        tiler.screens = { [weak self] in self?.displays.displayIDs ?? [] }
        tiler.macScreen = { [weak self] in self?.mirrorSourceID() }
        tiler.onOccupied = { [weak self] ids in
            guard let self else { return }
            self.space.occupiedVirtual = Set(self.displays.displayIDs.indices.filter { ids.contains(self.displays.displayIDs[$0]) })
        }
        tiler.start()
        fence.blocked = { [weak self] in
            guard let self else { return [] }
            let occupied = self.space.occupiedVirtual ?? Set(self.displays.displayIDs.indices)
            var out = self.displays.displayIDs.indices.filter { !occupied.contains($0) }.map { CGDisplayBounds(self.displays.displayIDs[$0]) }
            if let g = self.glassesTarget() { out.append(CGDisplayBounds(g)) }
            return out
        }
        fence.onWindowDrag = { [weak self] on in self?.space.showDropTargets = on }
        fence.onDisplay = { [weak self] id in
            guard let self else { return }
            self.space.focusedSource = id == self.mirrorSourceID() ? .mainDisplay
                : self.displays.displayIDs.firstIndex(of: id).map { .virtual($0) }
        }
        fence.start()
        appRefreshTimer?.invalidate()
        let at = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let caps = self.captures
                Task { for c in caps { await c.refreshApps() } }
            }
        }
        RunLoop.main.add(at, forMode: .common)
        appRefreshTimer = at
        windowPlacer.start()
        scheduleHostRender()
        if settings.savedGyroBias == nil, tracker.gyroBiasMeasuredThisSession == nil {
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
        tiler.stop()
        fence.stop()
        appRefreshTimer?.invalidate()
        appRefreshTimer = nil
        captureRateTimer?.invalidate()
        captureRateTimer = nil
        windowPlacer.stop()
        windowPlacer.releaseAll(to: CGMainDisplayID())
        removeGlassesView()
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
            abortGlasses("XREAL Spaces needs glasses firmware 2.1.0 or later (you have \(firmware)). Update in the XREAL app.")
            return false
        }
        // 2. The displays' real field of view, from the factory calibration (once).
        if settings.hostRenderTanX == nil || settings.displayRotation == nil || settings.gyroTemperatureTable == nil {
            if !calibrationAsked {
                calibrationAsked = true
                hostCalibrationAskedAt = now
                control.connect { [weak self, control] ok in
                    guard ok else { return }
                    control.get(.config) { r in
                        var t: Double?, rot: SIMD4<Double>?
                        if case .string(let json) = r {
                            t = HostRender.tanX(fromCalibration: Data(json.utf8))
                            rot = HostRender.displayRotation(fromCalibration: Data(json.utf8))
                            let table = HostRender.gyroTemperatureTable(fromCalibration: Data(json.utf8))
                            DispatchQueue.main.async { self?.applyTemperatureTable(table?.map { [$0.t, $0.bias.x, $0.bias.y, $0.bias.z] }, save: true) }
                            try? json.write(to: FileManager.default.homeDirectoryForCurrentUser
                                .appendingPathComponent("Library/Logs/XrealSpaces-factory-calibration.json"), atomically: true, encoding: .utf8)
                        }
                        DispatchQueue.main.async {
                            guard let self else { return }
                            if let rot { self.applyFactoryMount(rot, firstTime: true) }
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
        // 3. The panel's own 16:10 shape (1920x1200), set the way XREAL's software does (SET_ASPECT slot 4).
        let b = CGDisplayBounds(id)
        if b.height > 0, abs(b.width / b.height - 1.6) > 0.02 {
            if now - shapeRequestedAt > 12 {
                shapeRequestedAt = now
                control.connect { [control] ok in
                    guard ok else { return }
                    control.set(.setAspect, 4) { Log.info("control", "16:10 shape: \($0)") }
                }
            }
            statusMessage = "Switching the glasses to 16:10…"
            return false
        }
        // 4. Follow mode with the stabilizer off (stabilizer first: on the 1S it drops Anchor to Follow).
        if glassesModeRequestedAt == nil, settings.configureGlassesOnStart {
            glassesModeRequestedAt = now
            control.connect { [control] ok in
                guard ok else { return }
                control.set(.setStabilizer, 0) { Log.info("control", "stabilizer off: \($0)") }
                control.set(.setSpatialMode, 1) { Log.info("control", "Follow mode: \($0)") }
            }
        }
        // 5. 1920x1200, unscaled, at 60 Hz (host render takes 60 or 72 Hz only).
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

    /// The factory's gyro-offset-vs-temperature table (replaces the slope the filter learned itself).
    private func applyTemperatureTable(_ rows: [[Double]]?, save: Bool) {
        guard let rows, rows.count >= 2, rows.allSatisfy({ $0.count == 4 }) else { return }
        tracker.setGyroTemperatureTable(rows.map { ($0[0], SIMD3($0[1], $0[2], $0[3])) })
        if save {
            settings.gyroTemperatureTable = rows
            settings.savedBiasPerDegree = nil
            settings.save()
            let span = rows.map { $0[0] }
            Log.info("tracking", String(format: "gyro offset follows the factory temperature table (%d points, %.0f–%.0f °C)", rows.count, span.min() ?? 0, span.max() ?? 0))
        }
    }

    /// Draw with the displays' own axes (factory calibration), not the motion sensor's.
    private func applyFactoryMount(_ rot: SIMD4<Double>, firstTime: Bool) {
        let q = HeadTracker.renderMount(fromDisplayToIMU: rot)
        tracker.setFactoryMount(q)
        let f = q.act(SIMD3<Double>(0, 0, -1))
        Log.info("tracking", String(format: "displays' axes from the factory calibration: %.2f° from the sensor (forward pitched %+.2f°, yawed %+.2f°)",
                                    2 * acos(min(1, abs(q.real))) * 180 / .pi, asin(max(-1, min(1, f.y))) * 180 / .pi, atan2(f.x, -f.z) * 180 / .pi))
        if firstTime {
            settings.displayRotation = [rot.x, rot.y, rot.z, rot.w]
            settings.save()
            tracker.recenter()
        }
    }

    /// Host render goes on once the frames carry their records.
    private func scheduleHostRender() {
        hostEngageWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.engageHostRender() }
        hostEngageWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: w)
    }

    private func engageHostRender() {
        guard glassesWindow != nil, !hostLink.isRunning else { return }
        if recovering { scheduleHostRender(); return }      // the last session's clean-up first
        UserDefaults.standard.set(true, forKey: Self.hostRenderFlag)      // undone next launch if we die
        hostHeld = nil
        let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        let log = GlassesNetLog()
        log.onStatus = { [weak self] held, line in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.hostRenderStatus(held: held, line: line) } }
        }
        log.onQuad = { [weak self] w, h, z, fov in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.hostRenderQuad(width: w, height: h, distance: z, fov: fov) } }
        }
        let logging = log.start(path: logs.appendingPathComponent("XrealSpaces-glasses-\(stamp).log").path)
        netLog = logging ? log : nil
        if !logging { Log.info("hostrender", "can't listen for the glasses' log (port 51989); status won't be checked") }
        hostLink.start()
        let normalizeSize = args.contains("--glasses-size-1")      // experiment; it did not change the sway
        DispatchQueue.global(qos: .userInitiated).async { [hostLink, weak self] in
            if logging { hostLink.setNetLog(true) }
            // The glasses apply their own screen-size setting on top of the picture; at anything but 1.00 the
            // late warp's perspective no longer matches what we drew (edges sway as you turn). Set 1.00 for the
            // session and put theirs back at the end (or on the next launch, after a crash).
            if normalizeSize, let size = hostLink.screenSize() {
                Log.info("hostrender", String(format: "glasses' own screen size: %.3f", size))
                if abs(size - 1) > 0.001 {
                    UserDefaults.standard.set(Double(size), forKey: AppController.savedSizeKey)
                    let ok = hostLink.setScreenSize(1)
                    Log.info("hostrender", "glasses' screen size set to 1.00 for host render: \(ok ? "ok" : "refused")")
                    Thread.sleep(forTimeInterval: 0.3)
                }
            }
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

    /// The glasses place our picture as a quad (status line). It must span exactly the angle we render, or
    /// the picture is magnified about the view centre and screens stretch and shift as you look around. The
    /// glasses multiply the record's tangents by their own screen-size setting, so the record carries ours
    /// divided by what they add; checked again on every status line and kept for next time.
    private func hostRenderQuad(width: Double, height: Double, distance: Double, fov: Double) {
        guard distance > 0.1 else { return }
        let (tx, ty) = frameTangents.withLock { $0 }
        let q = (width / 2 / distance, height / 2 / distance)
        let changed = quadTangents.map { abs($0.0 - q.0) > 0.001 || abs($0.1 - q.1) > 0.001 } ?? true
        quadTangents = q
        if fitToQuad, changed { applyFrameTangents() }
        Log.info("hostrender", String(format: "glasses place the picture %.1f° x %.1f° (we draw %.1f° x %.1f°; their size factor %.2f)",
                                      2 * atan(width / 2 / distance) * 180 / .pi, 2 * atan(height / 2 / distance) * 180 / .pi,
                                      2 * atan(tx) * 180 / .pi, 2 * atan(ty) * 180 / .pi, fov))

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
        Self.restoreGlassesSize(hostLink)
        hostLink.stop()
        netLog?.stop()
        netLog = nil
        UserDefaults.standard.set(false, forKey: Self.hostRenderFlag)
        Log.info("hostrender", "host render off: scene mode 0")
    }

    nonisolated static let savedSizeKey = "glassesSizeBeforeHostRender"

    /// Puts the glasses' own screen size back to what it was before host render.
    nonisolated static func restoreGlassesSize(_ link: HostRenderLink) {
        let v = UserDefaults.standard.double(forKey: savedSizeKey)
        guard v > 0 else { return }
        let ok = link.setScreenSize(Float(v))
        Log.info("hostrender", String(format: "glasses' screen size back to %.3f: %@", v, ok ? "ok" : "refused"))
        if ok { UserDefaults.standard.removeObject(forKey: savedSizeKey) }
    }

    /// A run that died in host render left the glasses' pilot in scene mode 1 (menu off, recenter refused).
    private func recoverHostRenderIfNeeded() {
        guard UserDefaults.standard.bool(forKey: Self.hostRenderFlag) || UserDefaults.standard.double(forKey: Self.savedSizeKey) > 0,
              !hostLink.isRunning else { return }
        UserDefaults.standard.set(false, forKey: Self.hostRenderFlag)
        recovering = true
        DispatchQueue.global().async { [weak self] in
            defer { DispatchQueue.main.async { self?.recovering = false } }
            let l = HostRenderLink()
            l.start()
            l.setNetLog(false)
            l.leave(timeout: 3)
            AppController.restoreGlassesSize(l)
            l.stop()
            Log.info("hostrender", "undid a host render session that didn't finish (scene mode 0)")
        }
    }

    private func makeSpaceView(frame: NSRect) -> SpaceView? {
        do {
            let v = try SpaceView(frame: frame, device: device)
            v.source = self
            v.diagonalFOV = settings.diagonalFOV
            v.sceneProvider = { [space, showReferenceGrid] _ in space.scene(roomGrid: showReferenceGrid.withLock { $0 }) }
            do {
                // The frame spans the displays' real angle (1920x1200: tanY = tanX * 1200 / 1920); the record
                // carries the pose each frame was drawn from, naming our pose stream only while it is fed.
                let tx = settings.hostRenderTanX ?? HostRender.defaultTanX
                let size = (GlassesLink.screen(for: glassesTarget() ?? 0)?.frame.size).map { ($0.width, $0.height) } ?? (1920, 1200)
                let ty = tx * Double(size.1) / Double(size.0)
                calibratedTangents = (tx, ty)
                let t = fitToQuad ? (quadTangents ?? (tx, ty)) : (tx, ty)
                frameTangents.withLock { $0 = t }
                v.hostTangents = t
                let counter = FrameCounter()
                v.hostRecord = { [hostLink, frameTangents, planeDistance] q, width in
                    let named = hostLink.isFed
                    let (fx, fy) = frameTangents.withLock { $0 }
                    return HostRender.recordRow(named ? HostRender.xyzw(q) : SIMD4(0, 0, 0, 1), tanX: Float(fx), tanY: Float(fy),
                                                poseNs: 0, frame: counter.next(), named: named, width: width,
                                                planeDistance: planeDistance.withLock { $0 })
                }
                v.onRecordCheck = { ok, w, h in
                    Log.info("hostrender", ok ? "frame record check: decodes exactly (\(w)x\(h) drawable)"
                                              : "frame record check FAILED on a \(w)x\(h) drawable: the glasses can't read it")
                }
                Log.info("hostrender", String(format: "picture spans %.1f° x %.1f° (tan %.4f x %.4f)", 2 * atan(tx) * 180 / .pi, 2 * atan(ty) * 180 / .pi, tx, ty))
            }
            v.poseProvider = { [tracker, weak self] target in
                guard self?.framePrediction.withLock({ $0 }) ?? true else { return tracker.pose(at: target).pose.orientation }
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
                } else if self.glassesWindow != nil {
                    self.space.update(head: self.tracker.pose(at: CACurrentMediaTime()).pose.orientation)
                }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        headUpdateTimer = t
    }

    /// Look-to-focus: move the pointer to the item you are looking at (its last spot there) and focus it.
    private func focusScreen(_ s: ScreenPlacement) {
        spacePointer.focus(s)                                // the pointer goes back to its spot on that item
    }

    private var lastPointer: [UUID: CGPoint] = [:]

    /// The pointer arrived on an item: its window comes to the front (and gets the keyboard).
    private func enterItem(_ s: ScreenPlacement, at p: CGPoint) {
        if s.source == .window { windowPlacer.raise(item: s.id) } else { WindowFocus.focusWindow(at: p) }
    }

    private lazy var pointerImage = PointerImage(device: device)

    /// The Mac pointer drawn in the space at the spot it is on its item, the size it has there.
    private func drawMacPointer(_ hit: (ScreenPlacement, CGRect, CGPoint)?) {
        guard let (s, b, loc) = hit, b.width > 0, b.height > 0 else { if space.macPointer != nil { space.macPointer = nil }; return }
        pointerImage.refresh()
        guard let tex = pointerImage.texture else { return }
        let size = pointerImage.size, hot = pointerImage.hotSpot
        let u = (loc.x - b.minX) / b.width, v = (loc.y - b.minY) / b.height
        let cu = Double(u + (size.width / 2 - hot.x) / b.width), cv = Double(v + (size.height / 2 - hot.y) / b.height)
        let d = spacePointer.direction(on: s, u: cu, v: cv)
        let width = Double(size.width / b.width) * s.widthDegrees
        space.macPointer = ScenePanel(placement: ScreenPlacement(source: .mainDisplay, yaw: d.yaw, pitch: d.pitch, distance: s.distance * 0.995,
                                                                 widthDegrees: width, curvature: 0),
                                      aspect: Double(size.height / size.width), texture: tex, radius: 0)
    }

    private var sectionKeys: [HotKey] = []
    private let tiler = ScreenTiler()
    private let fence = PointerFence()
    private var appRefreshTimer: Timer?
    private var captureRateTimer: Timer?

    /// The front window onto grid position `i` (5 on the keys = the Mac screen), filling it (below its menu bar).
    private func moveFrontWindow(toScreen i: Int) {
        guard let target = displayID(for: NineGrid.source(at: i)), AXIsProcessTrusted(),
              let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        var w: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedWindowAttribute as CFString, &w) == .success,
              let win = w else { return }
        let area = WindowPlacer.contentRect(display: target).insetBy(dx: 0, dy: 0)
        WindowPlacer.setFrame(win as! AXUIElement, area)
        Log.info("windows", "\(app.localizedName ?? "window") → screen \(i + 1)")
    }

    /// Black desktops on the virtual screens: black shows as nothing in the glasses, so an empty screen is
    /// invisible and only windows appear.
    static func blackWallpaper(on ids: [CGDirectDisplayID]) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("xrealspaces-black.png")
        if !FileManager.default.fileExists(atPath: url.path) {
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 3,
                                       hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
            if let data = rep?.representation(using: .png, properties: [:]) { try? data.write(to: url) }
        }
        for screen in NSScreen.screens {
            guard let n = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber, ids.contains(n.uint32Value) else { continue }
            try? NSWorkspace.shared.setDesktopImageURL(url, for: screen, options: [.fillColor: NSColor.black])
        }
    }

    /// Screens you aren't looking at update 10 times a second instead of 60 (ScreenCaptureKit only sends a
    /// frame when something changed, so empty screens cost nothing either way).
    /// The glasses view stopped getting frames (seen after a window left full screen): bring the window
    /// back to the front and restart its display link.
    private func checkRendering() {
        guard let w = glassesWindow, let v = w.contentView as? SpaceView ?? w.contentView?.subviews.compactMap({ $0 as? SpaceView }).first else { return }
        let quiet = CACurrentMediaTime() - v.lastFrameTime
        guard quiet > 1 else { return }
        Log.info("render", String(format: "no frames for %.1f s (window visible: %@, on screen: %@); restarting the display link",
                                  quiet, w.occlusionState.contains(.visible) ? "yes" : "no", w.isOnActiveSpace ? "yes" : "no"))
        w.orderFrontRegardless()
        v.restartRendering()
    }

    private func updateCaptureRates() {
        checkRendering()
        let f = tracker.pose(at: CACurrentMediaTime()).pose.orientation.act(SIMD3(0, 0, -1))
        let gaze = SpaceGeometry.angles(of: f)
        let full = settings.refreshRate
        for s in space.layout.screens {
            let idx = space.textureIndex(for: s)
            guard idx < captures.count else { continue }
            let h = s.heightDegrees(aspect: space.aspect(s))
            let inView = abs(LayoutSnap.wrapDegrees(s.yaw - gaze.yaw)) < 23 + s.widthDegrees / 2 && abs(s.pitch - gaze.pitch) < 15 + h / 2
            captures[idx].setFrameRate(inView ? full : 10)
        }
    }

    /// The part of the Mac's screens an item shows (global points): its display, or its window on the desk.
    private func shownRect(for s: ScreenPlacement) -> CGRect? {
        if s.source == .window { return windowPlacer.frame(of: s.id) }
        return displayID(for: s.source).map { CGDisplayBounds($0) }
    }

    /// The real display showing a screen source.
    private func displayID(for source: ScreenSource) -> CGDirectDisplayID? {
        switch source {
        case .mainDisplay: return mirrorSourceID()
        case .virtual(let i): return i < displays.displayIDs.count ? displays.displayIDs[i] : nil
        case .window: return displays.deskID
        }
    }

    // MARK: Arrange layer actions

    private func arrangeAction(_ action: ArrangeUI.Action) {
        switch action {
        case .addWindow(let w):
            addWindowItem(w)
        case .addScreen:
            holdDisplays = true
            space.add(ScreenPlacement(source: .virtual(space.layout.virtualCount), widthDegrees: 36, curvature: 0, resolution: .landscape1080))
            if let id = space.layout.screens.last?.id { space.carry(id) }
        case .nextTemplate:
            let all = SpaceTemplate.builtIn
            let next = all[((all.firstIndex { $0.name == space.template.name } ?? -1) + 1) % all.count]
            settings.templateName = next.name
            settings.save()
            space.template = next
            space.arrangeInTemplate()
        case .recenter:
            tracker.recenter()
        }
    }

    private var holdDisplays = false
    private var displaysPending = false

    private func makePendingDisplays() {
        guard screensWanted else { return }
        Log.info("space", "layout \(space.layout.name): \(space.layout.screens.count) screens (\(space.layout.virtualCount) virtual)")
        createDisplays()
        restartCaptures()
    }

    /// A window as an item: it moves onto the desk display (no new display, nothing reconfigured) and is
    /// streamed on its own; it rides on the dot until it is put down. A window already in the space is
    /// just picked up.
    private func addWindowItem(_ w: PickerWindow) {
        if let existing = space.layout.screens.first(where: { $0.window == w.binding }) {
            space.carry(existing.id)
            return
        }
        let area = windowPlacer.deskArea()?.size ?? CGSize(width: 3200, height: 1970)
        let width = max(400, min(Int(area.width), Int(w.size.width))), height = max(300, min(Int(area.height), Int(w.size.height)))
        let item = ScreenPlacement(source: .window, widthDegrees: 36, curvature: 0,
                                   resolution: VirtualResolution(width: width, height: height), window: w.binding)
        windowPlacer.pin(item: item.id, window: w)          // known before its stream starts
        space.add(item)
        windowPlacer.sync()                                 // onto the desk
        space.carry(item.id)                                // it rides on the dot until you click a spot
        Log.info("space", "added \(w.binding.appName) — \(w.binding.title) (\(width)x\(height))")
    }

    /// The close button: a window goes back to the Mac's screen; virtual screens and windows leave the space.
    private func closeItem(_ item: ScreenPlacement) {
        if item.window != nil { windowPlacer.release(item: item.id, to: CGMainDisplayID()) }
        space.remove(item.id)
        Log.info("space", "removed \(item.window.map { "\($0.appName) — \($0.title)" } ?? "\(item.source)")")
    }

    // MARK: Actions
    @objc private func recenter() {
        tracker.recenter()      // straight ahead (car-forward in car mode) = where you look now
        Log.info("app", "recenter")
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

    /// Back to the start: every window returns to the Mac's screen, extra screens go away, and only the
    /// Mac's screen is shown, straight ahead.
    @objc func resetToMacScreen() {
        windowPlacer.releaseAll(to: CGMainDisplayID())
        space.setLayout(Self.macScreenOnly)
        tracker.recenter()
        Log.info("space", "reset: only the Mac's screen")
    }

    static var macScreenOnly: SpaceLayoutPreset {
        var l = SpaceLayoutPreset.single
        l.screens = l.screens.map { SpaceTemplate.grid3x3.place($0, inSlot: 4, aspect: 10.0 / 16) }
        return l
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

    @objc private func togglePlane() {
        let d = planeDistance.withLock { $0 = $0 < 10 ? 100_000 : 1.6; return $0 }
        note(d < 10 ? "plane 1.6 m" : "plane at infinity (XREAL)")
    }

    @objc private func toggleFitToQuad() {
        fitToQuad.toggle()
        applyFrameTangents()
    }

    /// Draw (and stamp) for the calibrated angle, or for the size the glasses actually place the picture at.
    private func applyFrameTangents() {
        let t = fitToQuad ? (quadTangents ?? calibratedTangents) : calibratedTangents
        frameTangents.withLock { $0 = t }
        (glassesWindow?.contentView as? SpaceView)?.hostTangents = t
        note(String(format: "fit %@: %.1f° x %.1f°%@", fitToQuad ? "ON" : "OFF", 2 * atan(t.0) * 180 / .pi, 2 * atan(t.1) * 180 / .pi,
                    fitToQuad && quadTangents == nil ? " (glasses' size not known yet)" : ""))
    }

    @objc private func toggleFramePrediction() {
        let on = framePrediction.withLock { $0.toggle(); return $0 }
        note("prediction \(on ? "ON" : "OFF")")
    }

    @objc private func toggleGyroOnly() {
        gyroOnly.toggle()
        tracker.setGyroOnly(gyroOnly)
        note("raw gyro \(gyroOnly ? "ON" : "OFF")")
    }

    private var markCount = 0
    @objc private func markNow() {
        markCount += 1
        note("MARK \(markCount)")
    }

    /// A debug event: in the log, the recording (if on) and next to the menu bar icon.
    private func note(_ text: String) {
        let t = CACurrentMediaTime()
        Log.info("debug", text)
        recorder.note(t, text)
        flashTitle(" " + text)
    }

    @objc private func toggleReferenceGrid() {
        let on = showReferenceGrid.withLock { $0.toggle(); return $0 }
        note("grid \(on ? "ON" : "OFF")")
    }

    @objc private func toggleGridPlacement() {
        settings.gridPlacement.toggle(); settings.save()
        space.gridPlacement = settings.gridPlacement
    }

    @objc private func toggleLookToFocus() {
        settings.lookToFocus.toggle(); settings.save()
        space.lookToFocusEnabled = settings.lookToFocus
    }

    @objc private func toggleCurved() {
        let curved = space.layout.screens.first?.curvature ?? 1 > 0
        space.setCurvature(curved ? 0 : 1)
    }

    func applyFilterChoice() {
        var t = tracker.currentTuning
        t.useESKF = !settings.classicFilter
        tracker.setTuning(t)
        Log.info("tracking", "filter: \(settings.classicFilter ? "classic" : "Kalman")")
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

    private func applyMotionMode() {
        switch settings.motionMode {
        case .world:
            if !recorder.isRecording { macMotion.stop() }
            tracker.setVehicleMode(false)
            tracker.setFollow(timeConstant: nil)
        case .vehicle:
            tracker.setVehicleMode(true)
            tracker.setCarRotationCutoff(hz: settings.carRotationCutoffHz)   // 0 = none (best in simulation)
            if !macMotion.start() { Log.info("motion", "MacBook motion sensors unavailable") }
            tracker.setFollow(timeConstant: settings.vehicleDriftSeconds > 0 ? settings.vehicleDriftSeconds : nil)
        }
        // The glasses warp to the pose we stream, so it must be the true head: never smoothed.
        tracker.setSmoothing(minCutoff: nil)
        publishSourceSnapshot()
        Log.info("motion", "mode \(settings.motionMode.rawValue)")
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
        lm.addItem(item("Reset to Mac Screen Only", #selector(resetToMacScreen)))
        lm.addItem(item("Save Current Layout…", #selector(saveLayoutFromMenu)))
        let curved = item("Curved Screens", #selector(toggleCurved))
        curved.state = (space.layout.screens.first?.curvature ?? 1) > 0 ? .on : .off
        lm.addItem(curved)
        layoutItem.submenu = lm
        menu.addItem(layoutItem)
        let refGrid = item("Reference Grid Sphere  (⌃⌥G)", #selector(toggleReferenceGrid))
        refGrid.state = showReferenceGrid.withLock { $0 } ? .on : .off
        menu.addItem(refGrid)
        let gridItem = item("Grid Placement (snap & align screens)", #selector(toggleGridPlacement))
        gridItem.state = settings.gridPlacement ? .on : .off
        menu.addItem(gridItem)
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
        settings = new
        settings.save()
        if new.motionMode != old.motionMode { applyMotionMode() }
        if new.classicFilter != old.classicFilter { applyFilterChoice() }
        space.lookToFocusEnabled = settings.lookToFocus
        space.seeThroughEnabled = settings.seeThrough
        space.gridPlacement = settings.gridPlacement
        publishSourceSnapshot()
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

