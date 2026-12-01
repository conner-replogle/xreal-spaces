import AppKit
import XrealSpacesCore

/// The pointer between the Mac and the arrange layer.
///
/// - On an item: the app steers the Mac pointer itself while the glasses are on (`steer`). macOS's own
///   pointer is held still; each mouse movement moves our position, the real pointer is put there, and the
///   event goes on to apps carrying it. Off an edge it continues straight onto the item next to it in the
///   space (its near edge, the overshoot carried over) in the same movement. An edge with nothing beyond
///   holds; a sustained push past it (`pushToEnter` points, a pause resets it) rises into the arrange layer.
/// - In the layer: the Mac pointer is captured (frozen, hidden) and its movement steers a dot through the
///   space. Click a window to go back into it at that spot; drag a window (bar or body) to move it; corners
///   resize; × closes; the toolbar and slots work as usual. Esc goes back to the nearest window.
///
/// Input comes through a session event tap (sees the mouse whichever app is in front, and swallows it while
/// arranging); without the Accessibility permission, event monitors do the same less reliably.
@MainActor
final class SpacePointer {
    private let space: SpaceController
    /// Real display that shows a screen source.
    var displayFor: (ScreenSource) -> CGDirectDisplayID? = { _ in nil }
    /// The part of an item's display that is shown (a window item: below the display's menu bar).
    var shownRect: (ScreenPlacement) -> CGRect? = { _ in nil }
    /// The pointer went onto an item (its window comes to the front).
    var onEnterItem: (ScreenPlacement, CGPoint) -> Void = { _, _ in }

    /// The item the pointer is on (the Mac pointer, outside the layer).
    var lastItemID: UUID? { lastItem }
    /// Something else put the pointer on an item (look-to-focus).
    func noteOn(_ id: UUID, at p: CGPoint) { lastItem = id; lastLoc = p; pos = p; push = 0; lastWarp = CACurrentMediaTime() }
    var glassesDisplay: () -> CGDirectDisplayID? = { nil }
    var glassesWindow: () -> NSWindow? = { nil }
    /// Pause/resume the cursor guard (it would push the pointer off the glasses display).
    var setGuardEnabled: (Bool) -> Void = { _ in }
    /// A Mac window dragged hard past an outer edge: the app makes it (or finds it as) an item and carries it.
    var onTearOut: (PickerWindow) -> Void = { _ in }
    /// Where the head points (yaw, pitch degrees), for placing the toolbar.
    var gaze: () -> (yaw: Double, pitch: Double) = { (0, 0) }

    private(set) var active = false
    private var monitors: [Any] = []
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var dir = (yaw: 0.0, pitch: 0.0)
    /// Push accumulated against an outer edge (points), and which edge.
    private var push = 0.0
    private var pushSide = -1
    /// A press on a window's content: a click goes back into it, a drag moves it.
    private var pending: (dir: (yaw: Double, pitch: Double), hit: SpaceHit)?
    /// Mouse events to ignore after entering: the warp onto the glasses' display arrives as one huge delta.
    private var settle = 0
    /// The window under a press on the Mac (and where it was): if it moves, the press is dragging it.
    private var pressed: (window: PickerWindow, frame: CGRect)?
    /// The carried item was torn out with the button still held: letting go puts it down.
    private var dropOnRelease = false
    /// The app in front before the layer (it gets the focus back if the pointer lands nowhere).
    private var previousApp: NSRunningApplication?

    /// Degrees the dot moves per point of mouse movement; push needed past an outer edge (points);
    /// movement that turns a press on a window into a drag (degrees).
    static let degreesPerPoint = 0.06, pushToEnter = 250.0, dragThreshold = 0.8

    init(space: SpaceController) { self.space = space }

    func start() {
        if startTap() { return }
        guard monitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .leftMouseDown, .leftMouseUp, .keyDown]
        if let g = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] e in
            MainActor.assumeIsolated { _ = self?.handle(type: e.type.cgType, dx: Double(e.deltaX), dy: Double(e.deltaY), key: e.type == .keyDown ? Int(e.keyCode) : nil) }
        }) { monitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] e in
            MainActor.assumeIsolated {
                (self?.handle(type: e.type.cgType, dx: Double(e.deltaX), dy: Double(e.deltaY), key: e.type == .keyDown ? Int(e.keyCode) : nil) ?? true) ? e : nil
            }
        }) { monitors.append(l) }
    }

    func stop() {
        exit()
        releaseSteering()
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        if let t = tap { CGEvent.tapEnable(tap: t, enable: false) }
        if let src = tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes) }
        tap = nil
        tapSource = nil
    }

    // MARK: Event tap

    private func startTap() -> Bool {
        guard tap == nil else { return true }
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
            Log.info("pointer", "no event tap (Accessibility permission?); using event monitors")
            return false
        }
        let src = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        tap = t
        tapSource = src
        return true
    }

    /// Returns false to swallow the event.
    private func tapped(_ type: CGEventType, _ e: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return true
        }
        if !active, tap != nil, type != .keyDown, shouldSteer() { return steer(type, e) }
        if !active, steering { releaseSteering() }
        let key = type == .keyDown ? Int(e.getIntegerValueField(.keyboardEventKeycode)) : nil
        return handle(type: type, dx: Double(e.getIntegerValueField(.mouseEventDeltaX)),
                      dy: Double(e.getIntegerValueField(.mouseEventDeltaY)), key: key)
    }

    /// Returns false when the event is used up (swallowed).
    private func handle(type: CGEventType, dx: Double, dy: Double, key: Int?) -> Bool {
        if !active {
            switch type {
            case .mouseMoved: detectPush(dx: dx, dy: dy)
            case .leftMouseDown:
                pressed = CGEvent(source: nil).flatMap { WindowPlacer.window(at: $0.location) }
                    .flatMap { w in WindowPlacer.bounds(of: w.windowID).map { (w, $0) } }
            case .leftMouseDragged:
                // Dragging a window (it moves with the pointer) hard past an outer edge tears it out.
                if let p = pressed, let now = WindowPlacer.bounds(of: p.window.windowID), now.origin != p.frame.origin {
                    detectPush(dx: dx, dy: dy, tearing: p.window)
                }
            case .leftMouseUp: pressed = nil; push = 0
            default: break
            }
            return true
        }
        switch type {
        case .keyDown:
            if key == 53 { exit() }                                    // Esc: back to the nearest window
        case .mouseMoved, .leftMouseDragged:
            if settle > 0 { settle -= 1; return false }
            // One event never moves the dot more than a few degrees (a stray warp delta would fling it away).
            let cx = max(-60, min(60, dx)), cy = max(-60, min(60, dy))
            dir.yaw += cx * Self.degreesPerPoint
            dir.pitch = max(-80, min(80, dir.pitch - cy * Self.degreesPerPoint))
            // A border: the dot stays around the items and toolbar (it can't get lost behind you).
            if let b = space.pointerBounds() {
                dir.yaw = min(max(dir.yaw, b.minYaw), b.maxYaw)
                dir.pitch = min(max(dir.pitch, b.minPitch), b.maxPitch)
            }
            if let p = pending, hypot(dir.yaw - p.dir.yaw, dir.pitch - p.dir.pitch) > Self.dragThreshold {
                // The press on a window became a drag: grab it where the press was.
                pending = nil
                space.pointer(ray: SpaceGeometry.ray(yaw: p.dir.yaw, pitch: p.dir.pitch))
                _ = space.pointerDown()
            }
            space.pointer(ray: SpaceGeometry.ray(yaw: dir.yaw, pitch: dir.pitch))
        case .leftMouseDown:
            if space.carrying { space.drop(); dropOnRelease = false; return false }   // a click puts it down
            if case .content = space.hover { pending = (dir, space.hover) } else { _ = space.pointerDown() }
        case .leftMouseUp:
            if dropOnRelease { dropOnRelease = false; space.drop(); return false }
            if let p = pending, case .content(let id, let uv) = p.hit {
                pending = nil
                exit(into: (id, uv))                                   // a click on a window: back in
            } else {
                space.pointerUp()
            }
        default: break
        }
        return false                                                   // nothing reaches other apps while arranging
    }

    // MARK: Steering the Mac pointer

    /// Our pointer position (global points) while steering, and whether macOS's own pointer is held.
    private var pos: CGPoint?
    private var steering = false
    private var lastPushTime = 0.0

    private func shouldSteer() -> Bool { glassesWindow() != nil && !space.layout.screens.isEmpty }

    private func releaseSteering() {
        guard steering else { return }
        steering = false
        pos = nil
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    /// Every mouse event while the glasses are on: moves our position by the event's movement, puts the
    /// pointer there, and passes the event on carrying it. False = swallowed (rose into the layer).
    private func steer(_ type: CGEventType, _ e: CGEvent) -> Bool {
        if !steering || pos == nil {
            steering = true
            pos = e.location
            if currentItem() == nil { lastItem = (item(at: e.location) ?? nearestItemDisplay(to: e.location))?.0.id }
            CGAssociateMouseAndMouseCursorPosition(0)
        }
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            var tearing: PickerWindow?
            if type == .leftMouseDragged, let p = pressed, let now = WindowPlacer.bounds(of: p.window.windowID),
               now.origin != p.frame.origin { tearing = p.window }
            move(dx: e.getDoubleValueField(.mouseEventDeltaX), dy: e.getDoubleValueField(.mouseEventDeltaY), tearing: tearing)
            if active { return false }                          // rose into the layer
            if let p = pos { CGWarpMouseCursorPosition(p) }
        case .leftMouseDown:
            pressed = pos.flatMap { WindowPlacer.window(at: $0) }.flatMap { w in WindowPlacer.bounds(of: w.windowID).map { (w, $0) } }
        case .leftMouseUp:
            pressed = nil
            push = 0
        default: break
        }
        if let p = pos { e.location = p }
        return true
    }

    /// The item the pointer is on and its shown rect.
    private func currentItem() -> (ScreenPlacement, CGRect)? {
        guard let id = lastItem, let s = space.layout.screens.first(where: { $0.id == id }), let b = shownRect(s) else { return nil }
        return (s, b)
    }

    private func move(dx: Double, dy: Double, tearing: PickerWindow?) {
        guard let start = pos else { return }
        guard let (s, b) = currentItem() ?? nearestItemDisplay(to: start) else { pos = CGPoint(x: start.x + dx, y: start.y + dy); return }
        lastItem = s.id
        let inner = CGRect(x: b.minX, y: b.minY, width: max(1, b.width - 1), height: max(1, b.height - 1))
        let p = CGPoint(x: start.x + dx, y: start.y + dy)
        if inner.contains(p) {
            pos = p
            push = 0
            return
        }
        let over = [inner.minX - p.x, p.x - inner.maxX, inner.minY - p.y, p.y - inner.maxY]
        let side = over.indices.max { over[$0] < over[$1] }!
        let edge = CGPoint(x: min(max(p.x, inner.minX), inner.maxX), y: min(max(p.y, inner.minY), inner.maxY))
        if tearing == nil, let (t, uv) = neighbour(of: s, rect: b, at: edge, side: side), let tb = shownRect(t) {
            // Straight on: the next item's near edge, as far in as the movement went past this one's.
            let o = CGFloat(min(max(over[side], 0), 24))
            var q = CGPoint(x: tb.minX + CGFloat(uv.x) * tb.width, y: tb.minY + CGFloat(uv.y) * tb.height)
            switch side {
            case 0: q.x = tb.maxX - 1 - o
            case 1: q.x = tb.minX + o
            case 2: q.y = tb.maxY - 1 - o
            default: q.y = tb.minY + o
            }
            q.x = min(max(q.x, tb.minX), tb.maxX - 1)
            q.y = min(max(q.y, tb.minY), tb.maxY - 1)
            pos = q
            lastItem = t.id
            push = 0
            CGWarpMouseCursorPosition(q)
            space.pointerIsOn(t.id)
            onEnterItem(t, q)
            return
        }
        // Nothing that way: held at the edge. A sustained push rises into the layer (a pause starts over).
        pos = edge
        let now = CACurrentMediaTime()
        if now - lastPushTime > 0.3 { push = 0 }
        lastPushTime = now
        accumulate(side: side, amount: max(over[side], 0), at: edge, tearing: tearing)
    }

    // MARK: Rising out at an outer edge (event monitors only, without the event tap)

    /// When we last moved the pointer ourselves: events already in flight then still carry the old position.
    private var lastWarp = 0.0
    static let warpSettle = 0.05

    private func warp(_ p: CGPoint) {
        CGWarpMouseCursorPosition(p)
        lastWarp = CACurrentMediaTime()
    }

    /// Where the pointer was last on an item (global point) and which item: crossings are worked out from it.
    private var lastLoc: CGPoint?
    private var lastItem: UUID?

    /// The pointer on the Mac. Crossing between items is done here, by the space, not by how macOS arranges
    /// the displays (displays of different sizes can't all touch): off any edge of an item it lands on the
    /// item next to it in that direction, at the matching spot. With nothing there it is held at the edge,
    /// and pushing on past it rises into the arrange layer.
    private func detectPush(dx: Double, dy: Double, tearing window: PickerWindow? = nil) {
        // Just moved the pointer: ignore the events queued before it (they'd look like leaving by an edge).
        if CACurrentMediaTime() - lastWarp < Self.warpSettle { return }
        guard let loc = CGEvent(source: nil)?.location else { return }
        let here = item(at: loc)
        let prev: (ScreenPlacement, CGRect)? = lastItem.flatMap { id in
            space.layout.screens.first { $0.id == id }.flatMap { s in shownRect(s).map { (s, $0) } }
        }
        lastLoc = loc
        // Still on the shown part of the same item.
        if let (s, b) = here, b.insetBy(dx: -0.5, dy: -0.5).contains(loc), prev == nil || prev!.0.id == s.id {
            lastItem = s.id
            var side = -1, amount = 0.0
            if loc.x <= b.minX + 0.5, dx < 0 { side = 0; amount = -dx }
            else if loc.x >= b.maxX - 1, dx > 0 { side = 1; amount = dx }
            else if loc.y <= b.minY + 0.5, dy < 0 { side = 2; amount = -dy }
            else if loc.y >= b.maxY - 1, dy > 0 { side = 3; amount = dy }
            guard side >= 0 else { push = 0; return }
            cross(from: s, rect: b, at: loc, side: side, amount: amount, overshoot: amount, tearing: window)
            return
        }
        // Left the item it was on: onto another display (macOS crossed), the glasses' display, or a hidden
        // menu bar strip. Which side it left by decides where it goes.
        guard let (s, b) = prev else {
            lastItem = here?.0.id
            if let g = glassesDisplay(), CGDisplayBounds(g).contains(loc) {
                accumulate(side: 0, amount: abs(dx) + 8, at: loc, tearing: window)
            }
            return
        }
        let over = [b.minX - loc.x, loc.x - b.maxX, b.minY - loc.y, loc.y - b.maxY]
        let side = over.indices.max { over[$0] < over[$1] }!
        if window != nil, let h = here, h.0.id != s.id {
            lastItem = h.0.id                                  // a window being dragged crosses as macOS does
            return
        }
        let edge = CGPoint(x: min(max(loc.x, b.minX), b.maxX - 1), y: min(max(loc.y, b.minY), b.maxY - 1))
        cross(from: s, rect: b, at: edge, side: side, amount: max(abs(dx), abs(dy), 4), overshoot: over[side], tearing: window, warpBack: true)
    }

    /// Off `side` (0 left, 1 right, 2 top, 3 bottom) of item `s` at point `p`: onto the item that way in the
    /// space, else held at the edge (pushing on rises into the layer).
    private func cross(from s: ScreenPlacement, rect b: CGRect, at p: CGPoint, side: Int, amount: Double,
                       overshoot: Double = 0, tearing window: PickerWindow?, warpBack: Bool = false) {
        if window == nil, let (t, uv) = neighbour(of: s, rect: b, at: p, side: side), let tb = shownRect(t) {
            // On the near edge of the next item, as far in as the movement went past the edge; the other
            // coordinate where the space lines up.
            let o = CGFloat(min(max(overshoot, 1), 24))
            var q = CGPoint(x: tb.minX + CGFloat(uv.x) * tb.width, y: tb.minY + CGFloat(uv.y) * tb.height)
            switch side {
            case 0: q.x = tb.maxX - 1 - o
            case 1: q.x = tb.minX + o
            case 2: q.y = tb.maxY - 1 - o
            default: q.y = tb.minY + o
            }
            q.x = min(max(q.x, tb.minX + 1), tb.maxX - 2)
            q.y = min(max(q.y, tb.minY + 1), tb.maxY - 2)
            warp(q)
            CGAssociateMouseAndMouseCursorPosition(1)
            lastItem = t.id
            lastLoc = q
            push = 0
            space.pointerIsOn(t.id)
            onEnterItem(t, q)
            Log.info("pointer", "crossed \(["left", "right", "up", "down"][side]) from \(name(s)) to \(name(t))")
            return
        }
        if push == 0 { Log.info("pointer", "edge \(["left", "right", "up", "down"][side]) of \(name(s)): nothing that way") }
        if warpBack {
            warp(p)
            CGAssociateMouseAndMouseCursorPosition(1)
            lastLoc = p
        }
        accumulate(side: side, amount: amount, at: p, tearing: window)
    }

    private func name(_ s: ScreenPlacement) -> String { s.window?.appName ?? (s.source == .mainDisplay ? "Mac screen" : "\(s.source)") }

    /// The item next to `s` off `side`, looking out from point `p` on it, and where on it (texture uv).
    private func neighbour(of s: ScreenPlacement, rect b: CGRect, at p: CGPoint, side: Int) -> (ScreenPlacement, SIMD2<Double>)? {
        let u = Double(min(max((p.x - b.minX) / b.width, 0), 1)), v = Double(min(max((p.y - b.minY) / b.height, 0), 1))
        let start = direction(on: s, u: u, v: v)
        let others = space.layout.screens.filter { $0.id != s.id }
        for step in [1.0, 2.5, 4.5, 7.0, 10.0] {
            var d = start
            switch side {
            case 0: d.yaw -= step
            case 1: d.yaw += step
            case 2: d.pitch += step
            default: d.pitch -= step
            }
            if case .content(let id, let uv) = SpaceGeometry.hitTest(SpaceGeometry.ray(yaw: d.yaw, pitch: d.pitch), screens: others,
                                                                    aspect: space.aspect, includeHandles: false),
               let t = others.first(where: { $0.id == id }) {
                return (t, uv)
            }
        }
        return nil
    }

    /// The direction (yaw, pitch degrees) of texture point (u, v) on an item.
    private func direction(on s: ScreenPlacement, u: Double, v: Double) -> (yaw: Double, pitch: Double) {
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

    private func accumulate(side: Int, amount: Double, at loc: CGPoint, tearing window: PickerWindow?) {
        if side != pushSide { push = 0; pushSide = side }
        push += amount
        guard push > Self.pushToEnter else { return }
        push = 0
        guard let window else { enter(from: loc); return }
        // End the Mac's own window drag first (the app sees the button go up), then carry the window.
        if let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: loc, mouseButton: .left) {
            up.post(tap: .cgAnnotatedSessionEventTap)
        }
        pressed = nil
        enter(from: loc)
        guard active else { return }
        Log.info("pointer", "tore out \(window.binding.appName) — \(window.binding.title)")
        onTearOut(window)
        dropOnRelease = space.carrying
    }

    /// The item whose shown part holds `p`: the one the pointer is on if it still does (windows on the desk
    /// overlap), else a screen, else a window.
    private func item(at p: CGPoint) -> (ScreenPlacement, CGRect)? {
        func holds(_ s: ScreenPlacement) -> CGRect? { shownRect(s).flatMap { $0.insetBy(dx: -0.5, dy: -0.5).contains(p) ? $0 : nil } }
        if let id = lastItem, let s = space.layout.screens.first(where: { $0.id == id }), let b = holds(s) { return (s, b) }
        let ordered = space.layout.screens.filter { $0.source != .window } + space.layout.screens.filter { $0.source == .window }
        for s in ordered { if let b = holds(s) { return (s, b) } }
        return nil
    }


    // MARK: Entering and leaving the layer

    /// Into the layer; the dot starts at the point the pointer left (its spot on the item), else where you look.
    private func enter(from loc: CGPoint) {
        guard !active, let gid = glassesDisplay(), CGDisplayIsInMirrorSet(gid) == 0, glassesWindow() != nil else { return }
        dir = gaze()
        if let (s, b) = item(at: loc) ?? nearestItemDisplay(to: loc) {
            let u = Double(min(max((loc.x - b.minX) / b.width, 0), 1)), v = Double(min(max((loc.y - b.minY) / b.height, 0), 1))
            dir = direction(on: s, u: u, v: v)
        }
        active = true
        pending = nil
        settle = 2
        setGuardEnabled(false)
        glassesWindow()?.ignoresMouseEvents = tap != nil
        let g = CGDisplayBounds(gid)
        warp(CGPoint(x: g.midX, y: g.midY))
        CGAssociateMouseAndMouseCursorPosition(0)          // frozen there; movement still arrives as deltas
        // macOS draws the pointer above every window, and the app in front re-shows it as it moves: while
        // arranging, we are the app in front and hide it ourselves.
        previousApp = NSWorkspace.shared.frontmostApplication
        NSApp.activate(ignoringOtherApps: true)
        NSCursor.hide()
        CursorVisibility.hide()
        space.beginArranging(gaze: gaze())
        space.pointer(ray: SpaceGeometry.ray(yaw: dir.yaw, pitch: dir.pitch))
        Log.info("pointer", String(format: "arrange layer on at yaw %.1f° pitch %.1f°", dir.yaw, dir.pitch))
    }

    private func nearestItemDisplay(to p: CGPoint) -> (ScreenPlacement, CGRect)? {
        space.layout.screens.compactMap { s -> (ScreenPlacement, CGRect)? in shownRect(s).map { (s, $0) } }
            .min { hypot($0.1.midX - p.x, $0.1.midY - p.y) < hypot($1.1.midX - p.x, $1.1.midY - p.y) }
    }

    /// Back to the Mac pointer: into `target` at its texture spot, else the window under the dot, else the nearest.
    func exit(into target: (UUID, SIMD2<Double>)? = nil) {
        guard active else { return }
        active = false
        pending = nil
        dropOnRelease = false
        if !steering { CGAssociateMouseAndMouseCursorPosition(1) }
        NSCursor.unhide()
        CursorVisibility.show()
        var landing: (ScreenPlacement, SIMD2<Double>)?
        if let (id, uv) = target, let s = space.layout.screens.first(where: { $0.id == id }) {
            landing = (s, uv)
        } else if case .content(let id, let uv) = SpaceGeometry.hitTest(SpaceGeometry.ray(yaw: dir.yaw, pitch: dir.pitch),
                                                                       screens: space.layout.screens, aspect: space.aspect, includeHandles: false),
                  let s = space.layout.screens.first(where: { $0.id == id }) {
            landing = (s, uv)
        } else if let s = space.layout.screens.min(by: { hypot($0.yaw - dir.yaw, $0.pitch - dir.pitch) < hypot($1.yaw - dir.yaw, $1.pitch - dir.pitch) }) {
            landing = (s, SIMD2(0.5, 0.5))
        }
        space.endArranging()
        glassesWindow()?.ignoresMouseEvents = true
        setGuardEnabled(true)
        if let (s, uv) = landing, let b = shownRect(s) {
            let p = CGPoint(x: b.minX + CGFloat(min(max(uv.x, 0.002), 0.998)) * b.width,
                            y: b.minY + CGFloat(min(max(uv.y, 0.002), 0.998)) * b.height)
            warp(p)
            if !steering { CGAssociateMouseAndMouseCursorPosition(1) }
            space.pointerIsOn(s.id)
            lastItem = s.id
            lastLoc = p
            pos = p
            onEnterItem(s, p)                              // the window landed on is in front again
        } else {
            previousApp?.activate()
        }
        previousApp = nil
        Log.info("pointer", "arrange layer off")
    }
}

private extension NSEvent.EventType {
    var cgType: CGEventType {
        switch self {
        case .mouseMoved: return .mouseMoved
        case .leftMouseDragged: return .leftMouseDragged
        case .leftMouseDown: return .leftMouseDown
        case .leftMouseUp: return .leftMouseUp
        case .keyDown: return .keyDown
        default: return .null
        }
    }
}
