import AppKit
import XrealSpacesCore

/// The pointer lives in the space.
///
/// While the glasses show the space, every mouse event is taken (a session event tap) and moves our own
/// pointer through the space, drawn by us. There are no modes and nothing to cross: between items it just
/// travels on.
/// - Over an item's content: moves at the item's own density (1:1 with the Mac), and the move, click, drag
///   or scroll is sent on to macOS at the matching point of that window or screen (tagged, so we never read
///   our own events back). The real Mac pointer follows there; the window under it gets the input.
/// - Over an item's bar, corners or ×: move, resize, close (SpaceController). A press keeps going to whatever
///   it started on until the button comes up.
/// - Dragging a Mac window by its title bar past the edge of the Mac screen tears it out into its own item.
/// Without the event tap (no Accessibility permission) nothing is taken and the Mac pointer is ordinary.
@MainActor
final class SpacePointer {
    private let space: SpaceController
    var displayFor: (ScreenSource) -> CGDirectDisplayID? = { _ in nil }
    /// The part of the Mac's screens an item shows (global points).
    var shownRect: (ScreenPlacement) -> CGRect? = { _ in nil }
    /// Where the Mac pointer is: the item, its shown rect and the point; nil = not over an item's content.
    var onMacPointer: ((ScreenPlacement, CGRect, CGPoint)?) -> Void = { _ in }
    /// The pointer went onto an item.
    var onEnterItem: (ScreenPlacement, CGPoint) -> Void = { _, _ in }
    var glassesDisplay: () -> CGDirectDisplayID? = { nil }
    var glassesWindow: () -> NSWindow? = { nil }
    var setGuardEnabled: (Bool) -> Void = { _ in }
    /// A Mac window torn out of the Mac screen: the app makes it an item and carries it.
    var onTearOut: (PickerWindow) -> Void = { _ in }
    /// Where the head points (yaw, pitch degrees).
    var gaze: () -> (yaw: Double, pitch: Double) = { (0, 0) }

    private(set) var engaged = false
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    /// The pointer's direction (degrees) and how many degrees one point of mouse movement is.
    private var dir = (yaw: 0.0, pitch: 0.0)
    private var gain = 0.02
    /// The item the pointer is over (content) and where it last was on each item (look-to-focus returns there).
    private var lastItem: UUID?
    private var lastDir: [UUID: (yaw: Double, pitch: Double)] = [:]
    /// A press sent on to macOS: which item, the click count, the last point; and the window under it with
    /// its frame (if the window moves, the press is dragging it: tear-out).
    private var native: (item: UUID, clicks: Int64, at: CGPoint, window: PickerWindow?, frame: CGRect?)?
    /// A press used by the space (bar, corner, ×, toolbar).
    private var spacePress = false
    /// The carried item was torn out with the button held: letting go puts it down.
    private var dropOnRelease = false
    private var lastClick: (time: Double, at: CGPoint, count: Int64)?

    static let tag: Int64 = 0x5852_5350                      // our own posted events

    /// Health: physical movement, events sent on, and our events seen coming back (they must, or macOS
    /// isn't getting the input: then the pointer goes back to being the Mac's).
    private var stats = (moves: 0, dist: 0.0, sent: 0, back: 0, since: 0.0)
    private var handling = (total: 0.0, worst: 0.0)
    private var failedSafe = false
    private var silentSeconds = 0

    init(space: SpaceController) { self.space = space }

    var lastItemID: UUID? { lastItem }

    func start() {
        guard tap == nil else { return }
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged,
                                    .rightMouseDown, .rightMouseUp, .rightMouseDragged,
                                    .otherMouseDown, .otherMouseUp, .otherMouseDragged, .scrollWheel, .keyDown]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, info in
            guard let info else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<SpacePointer>.fromOpaque(info).takeUnretainedValue()
            let keep = MainActor.assumeIsolated { me.tapped(type, event) }
            return keep ? Unmanaged.passUnretained(event) : nil
        }
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: mask, callback: callback,
                                        userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            Log.info("pointer", "no event tap (Accessibility permission?); the Mac pointer stays ordinary")
            return
        }
        let src = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        tap = t
        tapSource = src
    }

    func stop() {
        disengage()
        if let t = tap { CGEvent.tapEnable(tap: t, enable: false) }
        if let src = tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes) }
        tap = nil
        tapSource = nil
    }

    // MARK: Events

    /// False = swallowed.
    private func tapped(_ type: CGEventType, _ e: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return true
        }
        if e.getIntegerValueField(.eventSourceUserData) == Self.tag { stats.back += 1; return true }      // ours
        let want = !failedSafe && glassesWindow() != nil && !space.layout.screens.isEmpty
        if want != engaged { want ? engage() : disengage() }
        guard engaged else { return true }
        switch type {
        case .keyDown:
            // Esc closes the toolbar or puts a carried item down; every other key goes to the focused app.
            if e.getIntegerValueField(.keyboardEventKeycode) == 53, space.toolbarOpen || space.carrying {
                if space.carrying { space.drop() } else { space.closeToolbar() }
                return false
            }
            return true
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            let dx = Double(e.getIntegerValueField(.mouseEventDeltaX)), dy = Double(e.getIntegerValueField(.mouseEventDeltaY))
            stats.moves += 1; stats.dist += abs(dx) + abs(dy)
            let t0 = CACurrentMediaTime()
            move(dx: dx, dy: dy, event: e)
            let took = CACurrentMediaTime() - t0
            handling.total += took; handling.worst = max(handling.worst, took)
            checkHealth()
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            press(e, left: type == .leftMouseDown)
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            release(e)
        case .scrollWheel:
            if case .content(let id, let uv) = space.hover, let (_, _, p) = macPoint(id, uv) { send(e, at: p) }
        default: break
        }
        return false
    }

    private func checkHealth() {
        let now = CACurrentMediaTime()
        if stats.since == 0 { stats.since = now }
        guard now - stats.since >= 1 else { return }
        let where_: String = { if case .content(let id, _) = space.hover { return item(id).map { $0.window?.appName ?? "\($0.source)" } ?? "?" }; return "\(space.hover)" }()
        Log.info("pointer", String(format: "1 s: %d moves (%.0f pt), sent %d, came back %d; handling %.2f ms avg, %.1f ms worst; at yaw %.1f° pitch %.1f° over %@",
                                   stats.moves, stats.dist, stats.sent, stats.back,
                                   handling.total / Double(max(1, stats.moves)) * 1000, handling.worst * 1000, dir.yaw, dir.pitch, where_))
        handling = (0, 0)
        if stats.sent >= 10, stats.back == 0 { silentSeconds += 1 } else { silentSeconds = 0 }
        if silentSeconds >= 2 {
            Log.info("pointer", "FAIL-SAFE: events sent on to macOS aren't arriving; the pointer is the Mac's again")
            failedSafe = true
            disengage()
        }
        stats = (0, 0, 0, 0, now)
    }

    private func engage() {
        engaged = true
        native = nil
        spacePress = false
        // Start where the Mac pointer is, if it is on an item; else where you look.
        dir = gaze()
        if let loc = CGEvent(source: nil)?.location {
            for s in space.layout.screens {
                guard let b = shownRect(s), b.contains(loc) else { continue }
                dir = direction(on: s, u: (loc.x - b.minX) / b.width, v: (loc.y - b.minY) / b.height)
                break
            }
        }
        space.beginArranging(gaze: gaze())
        update(event: nil)
        Log.info("pointer", "the pointer is in the space")
    }

    private func disengage() {
        guard engaged else { return }
        engaged = false
        if let n = native { post(.leftMouseUp, at: n.at, clicks: n.clicks) }
        native = nil
        spacePress = false
        space.endArranging()
        onMacPointer(nil)
        Log.info("pointer", "the pointer is the Mac's again")
    }

    // MARK: Moving

    private func move(dx: Double, dy: Double, event e: CGEvent) {
        dir.yaw += dx * gain
        dir.pitch = max(-85, min(85, dir.pitch - dy * gain))
        if let n = native, let s = item(n.item) {
            // A press on a window keeps going to it: the pointer stays on that item (selection, window
            // drags). A Mac window dragged by its title on past the edge comes out as its own item.
            if let raw = s.project(SpaceGeometry.ray(yaw: dir.yaw, pitch: dir.pitch), aspect: space.aspect(s)) {
                let outside = raw.uv.x < 0 || raw.uv.x > 1 || raw.uv.y < 0 || raw.uv.y > 1
                if outside, let w = n.window, let f0 = n.frame, let f = WindowPlacer.bounds(of: w.windowID), f.origin != f0.origin,
                   s.source != .window, overshoot(raw.uv, s) > 3 {
                    tearOut(w, at: n.at, clicks: n.clicks)
                    return
                }
                let u = min(max(raw.uv.x, 0), 1), v = min(max(raw.uv.y, 0), 1)
                if outside { dir = direction(on: s, u: u, v: v) }
                if let b = shownRect(s) {
                    let p = point(in: b, u: u, v: v)
                    native?.at = p
                    send(e, at: p)
                    onMacPointer((s, b, p))
                    space.pointer(ray: SpaceGeometry.ray(yaw: dir.yaw, pitch: dir.pitch))
                }
            }
            return
        }
        // Free: kept around the items (it can't get lost behind you).
        if let b = space.pointerBounds() {
            dir.yaw = min(max(dir.yaw, b.minYaw), b.maxYaw)
            dir.pitch = min(max(dir.pitch, b.minPitch), b.maxPitch)
        }
        update(event: e)
    }

    /// Hit-tests the pointer; over content, the Mac pointer goes to the matching point.
    private func update(event e: CGEvent?) {
        let hit = space.pointer(ray: SpaceGeometry.ray(yaw: dir.yaw, pitch: dir.pitch))
        guard !space.isDragging, case .content(let id, let uv) = hit, let (s, b, p) = macPoint(id, uv) else {
            onMacPointer(nil)
            return
        }
        gain = s.widthDegrees / max(200, b.width)            // 1:1 with the Mac on this item
        lastDir[id] = dir
        if lastItem != id {
            lastItem = id
            space.pointerIsOn(id)
            onEnterItem(s, p)
        }
        if let e { send(e, at: p) } else { post(.mouseMoved, at: p, clicks: 0) }
        onMacPointer((s, b, p))
    }

    // MARK: Pressing

    private func press(_ e: CGEvent, left: Bool) {
        if left, space.carrying { space.drop(); spacePress = true; dropOnRelease = false; return }
        if case .content(let id, let uv) = space.hover, !space.isDragging, let (s, _, p) = macPoint(id, uv) {
            let now = CACurrentMediaTime()
            var clicks: Int64 = 1
            if let c = lastClick, now - c.time < NSEvent.doubleClickInterval, hypot(c.at.x - p.x, c.at.y - p.y) < 5 { clicks = c.count + 1 }
            lastClick = (now, p, clicks)
            let w = left && s.source == .mainDisplay ? WindowPlacer.window(at: p) : nil
            native = (id, clicks, p, w, w.flatMap { WindowPlacer.bounds(of: $0.windowID) })
            e.setIntegerValueField(.mouseEventClickState, value: clicks)
            send(e, at: p)
            return
        }
        spacePress = left && space.pointerDown()
        if left, !spacePress, space.toolbarOpen { space.closeToolbar() }    // a click in empty space closes it
    }

    private func release(_ e: CGEvent) {
        if let n = native {
            e.setIntegerValueField(.mouseEventClickState, value: n.clicks)
            send(e, at: n.at)
            native = nil
            update(event: nil)
            return
        }
        if dropOnRelease { dropOnRelease = false; space.drop(); return }
        if spacePress { spacePress = false; space.pointerUp() }
    }

    private func tearOut(_ w: PickerWindow, at p: CGPoint, clicks: Int64) {
        post(.leftMouseUp, at: p, clicks: clicks)            // the Mac's own window drag ends here
        native = nil
        Log.info("pointer", "tore out \(w.binding.appName) — \(w.binding.title)")
        onMacPointer(nil)
        space.pointer(ray: SpaceGeometry.ray(yaw: dir.yaw, pitch: dir.pitch))
        onTearOut(w)
        dropOnRelease = space.carrying
    }

    // MARK: Look to focus

    /// The pointer goes back to where it last was on `s` (or its middle).
    func focus(_ s: ScreenPlacement) {
        guard engaged, native == nil, !space.isDragging, lastItem != s.id else { return }
        dir = lastDir[s.id] ?? (s.yaw, s.pitch)
        update(event: nil)
    }

    // MARK: Sending to macOS

    /// The same input made afresh at `p` and tagged, sent on as if from the mouse (the Mac pointer goes
    /// there). Copies of the incoming event don't get through, so every field that matters is set here.
    private func send(_ e: CGEvent, at p: CGPoint) {
        guard let type = CGEventType(rawValue: UInt32(e.type.rawValue)) else { return }
        let c: CGEvent?
        if type == .scrollWheel {
            c = CGEvent(scrollWheelEvent2Source: nil, units: e.getIntegerValueField(.scrollWheelEventIsContinuous) != 0 ? .pixel : .line,
                        wheelCount: 2,
                        wheel1: Int32(truncatingIfNeeded: e.getIntegerValueField(e.getIntegerValueField(.scrollWheelEventIsContinuous) != 0 ? .scrollWheelEventPointDeltaAxis1 : .scrollWheelEventDeltaAxis1)),
                        wheel2: Int32(truncatingIfNeeded: e.getIntegerValueField(e.getIntegerValueField(.scrollWheelEventIsContinuous) != 0 ? .scrollWheelEventPointDeltaAxis2 : .scrollWheelEventDeltaAxis2)),
                        wheel3: 0)
            c?.location = p
            for f: CGEventField in [.scrollWheelEventScrollPhase, .scrollWheelEventMomentumPhase, .scrollWheelEventIsContinuous] {
                c?.setIntegerValueField(f, value: e.getIntegerValueField(f))
            }
        } else {
            let button = CGMouseButton(rawValue: UInt32(e.getIntegerValueField(.mouseEventButtonNumber))) ?? .left
            c = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: button)
            for f: CGEventField in [.mouseEventDeltaX, .mouseEventDeltaY, .mouseEventClickState, .mouseEventButtonNumber] {
                c?.setIntegerValueField(f, value: e.getIntegerValueField(f))
            }
            c?.setDoubleValueField(.mouseEventPressure, value: e.getDoubleValueField(.mouseEventPressure))
        }
        guard let c else { return }
        c.flags = e.flags
        deliver(c, at: p)
    }

    private func post(_ type: CGEventType, at p: CGPoint, clicks: Int64) {
        guard let c = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left) else { return }
        if clicks > 0 { c.setIntegerValueField(.mouseEventClickState, value: clicks) }
        deliver(c, at: p)
    }

    /// Puts the Mac pointer at `p` (no event) and sends the event to the session (after the hardware stream,
    /// so macOS doesn't merge it with the real mouse's movement).
    private func deliver(_ c: CGEvent, at p: CGPoint) {
        CGWarpMouseCursorPosition(p)
        CGAssociateMouseAndMouseCursorPosition(1)           // no input pause after the warp
        c.setIntegerValueField(.eventSourceUserData, value: Self.tag)
        c.post(tap: .cgSessionEventTap)
        stats.sent += 1
    }

    // MARK: Geometry

    private func item(_ id: UUID) -> ScreenPlacement? { space.layout.screens.first { $0.id == id } }

    private func macPoint(_ id: UUID, _ uv: SIMD2<Double>) -> (ScreenPlacement, CGRect, CGPoint)? {
        guard let s = item(id), let b = shownRect(s), b.width > 0 else { return nil }
        return (s, b, point(in: b, u: uv.x, v: uv.y))
    }

    private func point(in b: CGRect, u: Double, v: Double) -> CGPoint {
        CGPoint(x: b.minX + CGFloat(min(max(u, 0), 1)) * (b.width - 1), y: b.minY + CGFloat(min(max(v, 0), 1)) * (b.height - 1))
    }

    /// How far (degrees) a texture point lies outside the item.
    private func overshoot(_ uv: SIMD2<Double>, _ s: ScreenPlacement) -> Double {
        let ou = max(0, -uv.x, uv.x - 1) * s.widthDegrees
        let ov = max(0, -uv.y, uv.y - 1) * s.heightDegrees(aspect: space.aspect(s))
        return max(ou, ov)
    }

    /// The direction (yaw, pitch degrees) of texture point (u, v) on an item.
    func direction(on s: ScreenPlacement, u: Double, v: Double) -> (yaw: Double, pitch: Double) {
        let a = space.aspect(s)
        let hw = s.widthDegrees / 2, hh = s.heightDegrees(aspect: a) / 2
        let dx: Double, dy: Double
        if s.isSpherical {
            dx = (u - 0.5) * 2 * hw; dy = (0.5 - v) * 2 * hh
        } else {
            dx = atan((u * 2 - 1) * tan(hw * .pi / 180)) * 180 / .pi
            dy = atan((1 - v * 2) * tan(hh * .pi / 180)) * 180 / .pi
        }
        return SpaceGeometry.angles(of: s.surfacePoint(dx: dx, dy: dy))
    }
}
