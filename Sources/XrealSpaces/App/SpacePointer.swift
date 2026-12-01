import AppKit
import XrealSpacesCore

/// The arrange layer's pointer. Hold Fn (🌐): the Mac's pointer is captured (frozen on the glasses' own,
/// covered display) and its movement steers a dot through the space, which grabs window bars, corners,
/// close buttons and the toolbar. Release Fn: the pointer lands on the item under the dot, at that spot.
/// Outside the layer the pointer is an ordinary Mac pointer; the displays are arranged like the space, so
/// it crosses to the item in the direction it moves.
@MainActor
final class SpacePointer {
    private let space: SpaceController
    /// Real display that shows a screen source.
    var displayFor: (ScreenSource) -> CGDirectDisplayID? = { _ in nil }
    var glassesDisplay: () -> CGDirectDisplayID? = { nil }
    var glassesWindow: () -> NSWindow? = { nil }
    /// Pause/resume the cursor guard (it would push the pointer off the glasses display).
    var setGuardEnabled: (Bool) -> Void = { _ in }
    /// Where the head points (yaw, pitch degrees), for placing the toolbar.
    var gaze: () -> (yaw: Double, pitch: Double) = { (0, 0) }

    private(set) var active = false
    private var monitors: [Any] = []
    private var dir = (yaw: 0.0, pitch: 0.0)
    private var watchdog: Timer?
    /// Degrees the dot moves per point of mouse movement.
    static let degreesPerPoint = 0.06

    init(space: SpaceController) { self.space = space }

    func start() {
        guard monitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .mouseMoved, .leftMouseDragged, .leftMouseDown, .leftMouseUp, .keyDown]
        if let g = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] e in
            MainActor.assumeIsolated { _ = self?.handle(e) }
        }) { monitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] e in
            MainActor.assumeIsolated { (self?.handle(e) ?? false) ? nil : e }
        }) { monitors.append(l) }
    }

    func stop() {
        exit()
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
    }

    // MARK: Events

    /// Returns true if the event was used (local events are then swallowed).
    private func handle(_ e: NSEvent) -> Bool {
        switch e.type {
        case .flagsChanged:
            let fn = e.modifierFlags.contains(.function)
            if fn, !active { enter() } else if !fn, active { exit() }
            return false
        case .keyDown:
            if active, e.keyCode == 53 { exit(); return true }          // Esc
            return false
        default: break
        }
        guard active else { return false }
        switch e.type {
        case .mouseMoved, .leftMouseDragged:
            dir.yaw += Double(e.deltaX) * Self.degreesPerPoint
            dir.pitch = max(-80, min(80, dir.pitch - Double(e.deltaY) * Self.degreesPerPoint))
            space.pointer(ray: SpaceGeometry.ray(yaw: dir.yaw, pitch: dir.pitch))
        case .leftMouseDown: _ = space.pointerDown()
        case .leftMouseUp: space.pointerUp()
        default: break
        }
        return true
    }

    // MARK: Entering and leaving the layer

    private func enter() {
        guard let gid = glassesDisplay(), CGDisplayIsInMirrorSet(gid) == 0, let win = glassesWindow() else { return }
        // Start the dot where the pointer is: on an item's display → that spot on the item; else where you look.
        let loc = CGEvent(source: nil)?.location ?? .zero
        dir = gaze()
        for s in space.layout.screens {
            guard let id = displayFor(s.source) else { continue }
            let b = CGDisplayBounds(id)
            guard b.contains(loc) else { continue }
            let a = space.aspect(s)
            let hw = s.widthDegrees / 2, hh = s.heightDegrees(aspect: a) / 2
            // uv → the item's angular coordinates (flat panels: linear in tan).
            let u = Double((loc.x - b.minX) / b.width), v = Double((loc.y - b.minY) / b.height)
            let dx: Double, dy: Double
            if s.isSpherical {
                dx = (u - 0.5) * 2 * hw; dy = (0.5 - v) * 2 * hh
            } else {
                dx = atan((u * 2 - 1) * tan(hw * .pi / 180)) * 180 / .pi
                dy = atan((1 - v * 2) * tan(hh * .pi / 180)) * 180 / .pi
            }
            let p = SpaceGeometry.angles(of: s.surfacePoint(dx: dx, dy: dy))
            dir = (p.yaw, p.pitch)
            break
        }
        active = true
        setGuardEnabled(false)
        win.ignoresMouseEvents = false
        let g = CGDisplayBounds(gid)
        CGWarpMouseCursorPosition(CGPoint(x: g.midX, y: g.midY))
        CGAssociateMouseAndMouseCursorPosition(0)          // frozen there; movement still arrives as deltas
        space.beginArranging(gaze: gaze())
        space.pointer(ray: SpaceGeometry.ray(yaw: dir.yaw, pitch: dir.pitch))
        // Never stay captured if the Fn release is missed.
        watchdog?.invalidate()
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.active else { return }
                if !NSEvent.modifierFlags.contains(.function) { self.exit() }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        watchdog = t
        Log.info("pointer", String(format: "arrange layer on at yaw %.1f° pitch %.1f°", dir.yaw, dir.pitch))
    }

    /// Leaves the layer; the pointer lands on the item under the dot (or the nearest one).
    func exit() {
        watchdog?.invalidate()
        watchdog = nil
        guard active else { return }
        active = false
        CGAssociateMouseAndMouseCursorPosition(1)
        let ray = SpaceGeometry.ray(yaw: dir.yaw, pitch: dir.pitch)
        var landing: (ScreenPlacement, SIMD2<Double>)?
        if case .content(let id, let uv) = SpaceGeometry.hitTest(ray, screens: space.layout.screens, aspect: space.aspect, includeHandles: false),
           let s = space.layout.screens.first(where: { $0.id == id }) {
            landing = (s, uv)
        } else if let s = space.layout.screens.min(by: { hypot($0.yaw - dir.yaw, $0.pitch - dir.pitch) < hypot($1.yaw - dir.yaw, $1.pitch - dir.pitch) }) {
            landing = (s, SIMD2(0.5, 0.5))
        }
        space.endArranging()
        glassesWindow()?.ignoresMouseEvents = true
        setGuardEnabled(true)
        if let (s, uv) = landing, let id = displayFor(s.source) {
            let b = CGDisplayBounds(id)
            let p = CGPoint(x: b.minX + CGFloat(min(max(uv.x, 0.002), 0.998)) * b.width,
                            y: b.minY + CGFloat(min(max(uv.y, 0.002), 0.998)) * b.height)
            CGWarpMouseCursorPosition(p)
            CGAssociateMouseAndMouseCursorPosition(1)
            space.pointerIsOn(s.id)
            WindowFocus.focusWindow(at: p)
        }
        Log.info("pointer", "arrange layer off")
    }
}
