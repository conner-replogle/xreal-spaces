import AppKit
import XrealSpacesCore

/// Keeps the ordinary Mac pointer off screens it shouldn't be on: the empty screens around the Mac's (they
/// show nothing in the glasses) and the glasses' own display. Moving onto one stops at its edge, like a wall.
/// While a window is being dragged the pointer may go anywhere (to drop the window on an empty screen), and
/// `onWindowDrag` tells the app so it can show where windows can go.
@MainActor
final class PointerFence {
    /// Areas the pointer may not enter (global points), unless a window is being dragged.
    var blocked: () -> [CGRect] = { [] }
    /// The display the pointer is on changed.
    var onDisplay: (CGDirectDisplayID) -> Void = { _ in }
    private var lastDisplay: CGDirectDisplayID = 0
    /// A window started (true) or stopped (false) being dragged.
    var onWindowDrag: (Bool) -> Void = { _ in }

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var lastGood: CGPoint?
    private var pressed: (id: CGWindowID, frame: CGRect)?
    private var lastCheck = 0.0
    private var lastNote = 0.0
    private(set) var draggingWindow = false

    func start() {
        guard tap == nil else { return }
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDragged]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, info in
            guard let info else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<PointerFence>.fromOpaque(info).takeUnretainedValue()
            MainActor.assumeIsolated { me.handle(type, event) }
            return Unmanaged.passUnretained(event)
        }
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: mask, callback: callback,
                                        userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            Log.info("pointer", "no event tap (Accessibility permission?); empty screens aren't fenced off")
            return
        }
        let src = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        tap = t
        source = src
    }

    func stop() {
        if draggingWindow { draggingWindow = false; onWindowDrag(false) }
        if let t = tap { CGEvent.tapEnable(tap: t, enable: false) }
        if let s = source { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
        tap = nil
        source = nil
    }

    private func handle(_ type: CGEventType, _ e: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return
        }
        let loc = e.location
        defer { reportDisplay(e.location) }
        switch type {
        case .leftMouseDown:
            pressed = WindowPlacer.window(at: loc).flatMap { w in WindowPlacer.bounds(of: w.windowID).map { (w.windowID, $0) } }
        case .leftMouseUp:
            pressed = nil
            if draggingWindow { draggingWindow = false; onWindowDrag(false) }
        case .leftMouseDragged:
            // A window is being dragged once the one pressed on moves (checked ~10 times a second).
            if !draggingWindow, let p = pressed, CACurrentMediaTime() - lastCheck > 0.1 {
                lastCheck = CACurrentMediaTime()
                if let f = WindowPlacer.bounds(of: p.id), f.origin != p.frame.origin {
                    draggingWindow = true
                    onWindowDrag(true)
                }
            }
        default: break
        }
        if draggingWindow { lastGood = loc; return }
        guard blocked().contains(where: { $0.contains(loc) }) else { lastGood = loc; return }
        // Onto a fenced-off screen: hop across it (and any more like it) to the next screen that way, or stay
        // at the edge of the screen it came from.
        let fenced = blocked()
        let open = Self.displays().filter { d in !fenced.contains { $0.intersects(d.insetBy(dx: 1, dy: 1)) } }
        func clamp(_ p: CGPoint, _ r: CGRect) -> CGPoint { CGPoint(x: min(max(p.x, r.minX), r.maxX - 1), y: min(max(p.y, r.minY), r.maxY - 1)) }
        let jumped: CGPoint?
        let held: CGPoint
        if let good = lastGood, let from = open.first(where: { $0.contains(good) }) {
            jumped = hop(from: from, to: loc)
            held = jumped ?? clamp(loc, from)
        } else {
            // It was left on an empty screen (a window drag ended there): onto the nearest open screen.
            guard let nearest = open.min(by: { hypot(clamp(loc, $0).x - loc.x, clamp(loc, $0).y - loc.y) < hypot(clamp(loc, $1).x - loc.x, clamp(loc, $1).y - loc.y) })
            else { return }
            jumped = nil
            held = clamp(loc, nearest)
        }
        if CACurrentMediaTime() - lastNote > 0.5 {
            lastNote = CACurrentMediaTime()
            Log.info("pointer", jumped != nil ? "hopped an empty screen to (\(Int(held.x)), \(Int(held.y)))" : "held at an empty screen's edge (\(Int(held.x)), \(Int(held.y)))")
        }
        CGWarpMouseCursorPosition(held)
        CGAssociateMouseAndMouseCursorPosition(1)            // no input pause after the warp
        e.location = held
        lastGood = held
    }

    /// The point just inside the first open screen beyond the fenced-off ones, going from `from` towards
    /// `loc` (the side it left by), at the same height (or across); nil if there is none.
    private func hop(from: CGRect, to loc: CGPoint) -> CGPoint? {
        let over = [from.minX - loc.x, loc.x - from.maxX + 1, from.minY - loc.y, loc.y - from.maxY + 1]
        let side = over.indices.max { over[$0] < over[$1] }!
        let all = Self.displays()
        let fenced = blocked()
        var current = from
        for _ in 0..<4 {
            // The display touching the far side of `current` at the pointer's row (or column).
            guard let next = all.first(where: { d in
                switch side {
                case 0: return abs(d.maxX - current.minX) < 2 && d.minY <= loc.y && loc.y < d.maxY
                case 1: return abs(d.minX - current.maxX) < 2 && d.minY <= loc.y && loc.y < d.maxY
                case 2: return abs(d.maxY - current.minY) < 2 && d.minX <= loc.x && loc.x < d.maxX
                default: return abs(d.minY - current.maxY) < 2 && d.minX <= loc.x && loc.x < d.maxX
                }
            }) else { return nil }
            if fenced.contains(where: { $0.intersects(next.insetBy(dx: 1, dy: 1)) }) { current = next; continue }
            switch side {
            case 0: return CGPoint(x: next.maxX - 2, y: loc.y)
            case 1: return CGPoint(x: next.minX + 1, y: loc.y)
            case 2: return CGPoint(x: loc.x, y: next.maxY - 2)
            default: return CGPoint(x: loc.x, y: next.minY + 1)
            }
        }
        return nil
    }

    private static func displays() -> [CGRect] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32), n: UInt32 = 0
        guard CGGetActiveDisplayList(32, &ids, &n) == .success else { return [] }
        return ids.prefix(Int(n)).map { CGDisplayBounds($0) }
    }

    private func reportDisplay(_ p: CGPoint) {
        var id: CGDirectDisplayID = 0, count: UInt32 = 0
        guard CGGetDisplaysWithPoint(p, 1, &id, &count) == .success, count > 0, id != lastDisplay else { return }
        lastDisplay = id
        onDisplay(id)
    }

    /// An NSScreen's frame in global CG points (top-left origin).
    private static func cgFrame(_ s: NSScreen) -> CGRect {
        guard let n = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return .zero }
        return CGDisplayBounds(n.uint32Value)
    }
}
