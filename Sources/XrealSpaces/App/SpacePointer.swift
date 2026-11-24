import AppKit
import XrealSpacesCore

/// The pointer outside the screens, on the glasses.
///
/// Push the mouse past an outer edge of a screen and the system pointer is moved onto the glasses' own
/// display (covered by our view), where its position maps to a direction in the space: the 3D pointer is
/// drawn there and grabs handles. When it touches a screen's content, the system pointer is put at the
/// matching spot on that screen. The pointer is never frozen or disassociated: worst case it sits on the
/// glasses display, from which any edge (or Esc) leads back.
@MainActor
final class SpacePointer {
    private let space: SpaceController
    /// Real display that shows a screen source.
    var displayFor: (ScreenSource) -> CGDirectDisplayID? = { _ in nil }
    var glassesDisplay: () -> CGDirectDisplayID? = { nil }
    var glassesWindow: () -> NSWindow? = { nil }
    /// Pause/resume the cursor guard (it would push the pointer off the glasses display).
    var setGuardEnabled: (Bool) -> Void = { _ in }
    /// Optional exact mapping between glasses-display points and view rays (glasses-anchored canvas);
    /// without it, a linear yaw/pitch mapping is used.
    var rayForPoint: ((CGPoint, CGRect) -> SIMD3<Double>?)?
    var pointForRay: ((SIMD3<Double>, CGRect) -> CGPoint?)?
    /// Hide the system cursor while in the space (Mac-tracked mode, where it would be head-locked). In the
    /// glasses-anchored mode the cursor is part of the anchored canvas and stays visible.
    var hidesSystemCursor: () -> Bool = { true }

    private(set) var active = false
    private var monitors: [Any] = []
    private var push = CGPoint.zero
    private var lastScreenSource: ScreenSource?
    private var cursorHidden = false
    /// Degrees of space per point on the glasses display (yaw across the width, pitch across the height).
    static let yawRange = 200.0, pitchRange = 110.0

    init(space: SpaceController) { self.space = space }

    func start() {
        guard monitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .leftMouseDown, .leftMouseUp, .keyDown]
        if let g = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] e in
            MainActor.assumeIsolated { self?.handle(e, local: false) }
        }) { monitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] e in
            MainActor.assumeIsolated { (self?.handle(e, local: true) ?? false) ? nil : e }
        }) { monitors.append(l) }
    }

    func stop() {
        exitSpace(to: nil)
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
    }

    // MARK: Events

    /// Returns true if a local event was consumed.
    @discardableResult
    private func handle(_ e: NSEvent, local: Bool) -> Bool {
        guard let loc = CGEvent(source: nil)?.location else { return false }
        if e.type == .keyDown {
            if active, e.keyCode == 53 { exitSpace(to: nil); return true }     // Esc
            return false
        }
        if active {
            switch e.type {
            case .leftMouseDown: _ = space.pointerDown(); return local
            case .leftMouseUp: space.pointerUp(); return local
            default: break
            }
            updateInSpace(at: loc)
            return local
        }
        if e.type == .mouseMoved { detectEdgePush(at: loc, dx: e.deltaX, dy: e.deltaY) }
        return false
    }

    /// Entering: the pointer is held at an outer edge of a screen's display and keeps pushing outward.
    private func detectEdgePush(at p: CGPoint, dx: CGFloat, dy: CGFloat) {
        guard let (src, b) = screenDisplay(containing: p) else { push = .zero; return }
        lastScreenSource = src
        let atLeft = p.x <= b.minX + 1, atRight = p.x >= b.maxX - 1, atTop = p.y <= b.minY + 1, atBottom = p.y >= b.maxY - 1
        var pushing = false
        if atLeft, dx < 0, !hasNeighbor(b, side: 0) { push.x += dx; pushing = true }
        if atRight, dx > 0, !hasNeighbor(b, side: 1) { push.x += dx; pushing = true }
        if atTop, dy < 0, !hasNeighbor(b, side: 2) { push.y += dy; pushing = true }
        if atBottom, dy > 0, !hasNeighbor(b, side: 3) { push.y += dy; pushing = true }
        if !pushing { push = .zero; return }
        guard abs(push.x) > 40 || abs(push.y) > 40,
              let screen = space.layout.screens.first(where: { $0.source == src }) else { return }
        // Start just outside the edge we pushed through, at the matching height/position.
        let u = Double((p.x - b.minX) / b.width), v = Double((p.y - b.minY) / b.height)
        let a = space.aspect(screen)
        let halfW = screen.widthDegrees / 2, halfH = screen.heightDegrees(aspect: a) / 2
        var dxDeg = (u - 0.5) * 2 * halfW, dyDeg = (0.5 - v) * 2 * halfH
        if push.x < -40 { dxDeg = -halfW - 3 } else if push.x > 40 { dxDeg = halfW + 3 }
        if push.y < -40 { dyDeg = halfH + 3 } else if push.y > 40 { dyDeg = -halfH - 3 }
        let ray = screen.surfacePoint(dx: dxDeg, dy: dyDeg)
        enterSpace(at: ray)
        push = .zero
    }

    private func enterSpace(at ray: SIMD3<Double>) {
        guard let gid = glassesDisplay(), CGDisplayIsInMirrorSet(gid) == 0, let win = glassesWindow() else { return }
        active = true
        setGuardEnabled(false)
        win.ignoresMouseEvents = false
        let g = CGDisplayBounds(gid)
        let (yaw, pitch) = SpaceGeometry.angles(of: ray)
        var p = CGPoint(x: g.midX + CGFloat(yaw / Self.yawRange) * g.width, y: g.midY - CGFloat(pitch / Self.pitchRange) * g.height)
        if let map = pointForRay { p = map(ray, g) ?? p }
        CGWarpMouseCursorPosition(CGPoint(x: min(max(p.x, g.minX + 2), g.maxX - 2), y: min(max(p.y, g.minY + 2), g.maxY - 2)))
        CGAssociateMouseAndMouseCursorPosition(1)
        if hidesSystemCursor(), !cursorHidden { CursorVisibility.hide(); cursorHidden = true }
        space.pointer(ray: ray)
        Log.info("pointer", String(format: "entered the space at yaw %.1f° pitch %.1f°", yaw, pitch))
    }

    private func updateInSpace(at p: CGPoint) {
        guard let gid = glassesDisplay() else { exitSpace(to: nil); return }
        let g = CGDisplayBounds(gid)
        guard g.contains(p) else { exitSpace(to: nil); return }      // left the glasses display some other way
        let yaw = Double((p.x - g.midX) / g.width) * Self.yawRange
        let pitch = Double((g.midY - p.y) / g.height) * Self.pitchRange
        let ray = rayForPoint?(p, g) ?? SpaceGeometry.ray(yaw: yaw, pitch: pitch)
        let hit = space.pointer(ray: ray)
        if case let .content(id, uv) = hit, !space.isDragging,
           let s = space.layout.screens.first(where: { $0.id == id }) {
            exitSpace(to: (s, uv))
        }
    }

    /// Leaves the space, optionally landing on a screen at texture coordinates `uv`.
    func exitSpace(to target: (ScreenPlacement, SIMD2<Double>)?) {
        guard active else { return }
        active = false
        space.pointerUp()
        space.pointer(ray: nil)
        glassesWindow()?.ignoresMouseEvents = true
        if cursorHidden { CursorVisibility.show(); cursorHidden = false }
        var landing: CGPoint?
        if let (s, uv) = target, let id = displayFor(s.source) {
            let b = CGDisplayBounds(id)
            landing = CGPoint(x: b.minX + CGFloat(min(max(uv.x, 0.002), 0.998)) * b.width, y: b.minY + CGFloat(min(max(uv.y, 0.002), 0.998)) * b.height)
            space.pointerIsOn(s.id)
        } else if let src = lastScreenSource, let id = displayFor(src) {
            let b = CGDisplayBounds(id)
            landing = CGPoint(x: b.midX, y: b.midY)
        }
        if let l = landing {
            CGWarpMouseCursorPosition(l)
            CGAssociateMouseAndMouseCursorPosition(1)
            WindowFocus.focusWindow(at: l)
        }
        setGuardEnabled(true)
        Log.info("pointer", "left the space\(target != nil ? " onto a screen" : "")")
    }

    // MARK: Geometry helpers

    private func screenDisplay(containing p: CGPoint) -> (ScreenSource, CGRect)? {
        for s in space.layout.screens {
            if let id = displayFor(s.source) {
                let b = CGDisplayBounds(id)
                if b.contains(p) || (p.x >= b.minX && p.x <= b.maxX && p.y >= b.minY && p.y <= b.maxY) { return (s.source, b) }
            }
        }
        return nil
    }

    /// Whether another active display touches this side (0 left, 1 right, 2 top, 3 bottom).
    private func hasNeighbor(_ b: CGRect, side: Int) -> Bool {
        let glasses = glassesDisplay()
        for d in GlassesLink.activeDisplays() where d.id != glasses {
            let o = d.bounds
            if o == b { continue }
            switch side {
            case 0: if abs(o.maxX - b.minX) < 2, o.maxY > b.minY, o.minY < b.maxY { return true }
            case 1: if abs(o.minX - b.maxX) < 2, o.maxY > b.minY, o.minY < b.maxY { return true }
            case 2: if abs(o.maxY - b.minY) < 2, o.maxX > b.minX, o.minX < b.maxX { return true }
            default: if abs(o.minY - b.maxY) < 2, o.maxX > b.minX, o.minX < b.maxX { return true }
            }
        }
        return false
    }
}
