import AppKit
import simd
import XrealSpacesCore

/// Owns the arrangement of screens in the space and everything you do with it: the space pointer,
/// hovering and dragging handles, see-through when looking down, and look-to-focus. Publishes a
/// thread-safe `SceneState` snapshot for the renderers.
@MainActor
final class SpaceController {
    private(set) var layout: SpaceLayoutPreset
    /// Called after the layout changes (persist it; virtual displays may need to change).
    var onLayoutChanged: ((SpaceLayoutPreset, _ structural: Bool) -> Void)?
    /// Content aspect (height / width) of a screen, from its live capture if available.
    var aspectProvider: ((ScreenPlacement) -> Double)?
    /// Look-to-focus: the head has settled on another screen.
    var onLookFocus: ((ScreenPlacement) -> Void)?

    // Interaction state.
    private(set) var hover: SpaceHit = .none
    private var drag: ScreenDrag?
    private(set) var cursor: (yaw: Double, pitch: Double)?
    var alwaysShowHandles = false
    var seeThroughEnabled = true
    var lookToFocusEnabled = true
    /// Dragged screens snap into line (LayoutSnap); off = free placement.
    var gridPlacement = true

    // See-through fade and look-to-focus dwell.
    private(set) var fade: Float = 1
    private var lastUpdate = CACurrentMediaTime()
    private var lookCandidate: UUID?
    private var lookSince = 0.0
    private var lookFocused: UUID?
    var lastPointerActivity = 0.0

    // Thread-safe snapshot for the render threads.
    private let lock = NSLock()
    nonisolated(unsafe) private var snapshot = SceneState()

    init(layout: SpaceLayoutPreset) {
        self.layout = Self.onSurface(layout, curved: 2)
        publish()
    }

    // MARK: Layout

    var hasMainDisplay: Bool { layout.screens.contains { $0.source == .mainDisplay } }

    /// Index of a screen's texture in capture order: the main display first (if shown), then virtual displays.
    func textureIndex(for source: ScreenSource) -> Int {
        switch source {
        case .mainDisplay: return 0
        case .virtual(let i): return (hasMainDisplay ? 1 : 0) + i
        }
    }

    func aspect(_ s: ScreenPlacement) -> Double { aspectProvider?(s) ?? s.resolution?.aspect ?? 9.0 / 16 }

    /// The surface curved screens lie on (curvature value: 1 sphere, 2 cylinder with cones).
    var curvedSurface = 2.0 {
        didSet {
            guard curvedSurface != oldValue else { return }
            layout = Self.onSurface(layout, curved: curvedSurface)
            publish()
            onLayoutChanged?(layout, false)
        }
    }

    /// Every screen on one surface: the same distance (the first screen's); curved screens on `curved`.
    static func onSurface(_ preset: SpaceLayoutPreset, curved: Double) -> SpaceLayoutPreset {
        var p = preset
        let r = p.screens.first?.distance ?? 1.5
        for i in p.screens.indices {
            p.screens[i].distance = r
            if p.screens[i].curvature >= 0.5 { p.screens[i].curvature = curved }
        }
        return p
    }

    /// The radius of the sphere the screens are on, metres.
    var sphereRadius: Double { layout.screens.first?.distance ?? 1.5 }

    func setLayout(_ preset: SpaceLayoutPreset) {
        let preset = Self.onSurface(preset, curved: curvedSurface)
        let structural = preset.virtualCount != layout.virtualCount || preset.hasMain != layout.hasMain
            || (0..<preset.virtualCount).contains { preset.resolution(ofVirtual: $0) != layout.resolution(ofVirtual: $0) }
        layout = preset
        drag = nil
        hover = .none
        publish()
        onLayoutChanged?(layout, structural)
    }

    func updateScreen(_ s: ScreenPlacement) {
        guard let i = layout.screens.firstIndex(where: { $0.id == s.id }) else { return }
        layout.screens[i] = s
        publish()
    }

    /// Curved (on the chosen surface) or flat.
    func setCurved(_ on: Bool) {
        for i in layout.screens.indices { layout.screens[i].curvature = on ? curvedSurface : 0 }
        publish()
        onLayoutChanged?(layout, false)
    }

    // MARK: Pointer (space cursor)

    /// The pointer moved to a direction in the anchored frame (nil = left the space).
    @discardableResult
    func pointer(ray: SIMD3<Double>?) -> SpaceHit {
        lastPointerActivity = CACurrentMediaTime()
        guard let ray else { cursor = nil; hover = .none; publish(); return .none }
        let a = SpaceGeometry.angles(of: ray)
        cursor = a
        if let d = drag {
            if let s = layout.screens.first(where: { $0.id == d.screen }) {
                var moved = d.apply(cursorYaw: a.yaw, cursorPitch: a.pitch, aspect: aspect(s), wholeDegrees: gridPlacement)
                if gridPlacement, d.kind == .move {
                    moved = LayoutSnap.snapMove(moved, others: layout.screens.filter { $0.id != s.id }, aspect: aspect)
                }
                updateScreen(moved)
            }
            return hover
        }
        hover = SpaceGeometry.hitTest(ray, screens: layout.screens, aspect: aspect)
        publish()
        return hover
    }

    /// Press: starts a move/resize drag if over a handle. Returns true if the press was used.
    func pointerDown() -> Bool {
        guard let c = cursor, let d = ScreenDrag(hit: hover, screens: layout.screens, cursorYaw: c.yaw, cursorPitch: c.pitch) else { return false }
        drag = d
        // Bring the dragged screen to the front (drawn last, wins hit tests).
        if let i = layout.screens.firstIndex(where: { $0.id == d.screen }) {
            let s = layout.screens.remove(at: i)
            layout.screens.append(s)
        }
        publish()
        return true
    }

    func pointerUp() {
        guard drag != nil else { return }
        drag = nil
        publish()
        onLayoutChanged?(layout, false)
    }

    var isDragging: Bool { drag != nil }

    /// Scroll over a screen: the whole sphere of screens comes nearer or goes farther (all at one distance).
    func scroll(deltaY: Double) {
        guard case .content = hover else { return }
        let r = max(0.6, min(4, sphereRadius * (1 - deltaY * 0.01)))
        for i in layout.screens.indices { layout.screens[i].distance = r }
        publish()
        onLayoutChanged?(layout, false)
    }

    // MARK: Head-driven behaviour (called ~60 Hz with the latest head pose)

    func update(head: simd_quatd) {
        let now = CACurrentMediaTime()
        let dt = min(0.1, now - lastUpdate)
        lastUpdate = now
        let forward = head.act(SIMD3(0, 0, -1))
        let gaze = SpaceGeometry.angles(of: forward)

        // See-through: fade out while looking well below the lowest screen, back in when looking up.
        var target: Float = 1
        if seeThroughEnabled, drag == nil, !layout.screens.isEmpty {
            let bottom = layout.screens.map { $0.pitch - $0.heightDegrees(aspect: aspect($0)) / 2 }.min()!
            if gaze.pitch < bottom - 6 { target = 0 }
        }
        let rate = Float(min(1, dt / 0.15))
        let newFade = fade + (target - fade) * rate
        if abs(newFade - fade) > 0.002 || (target != fade && abs(target - newFade) < 0.002) {
            fade = abs(target - newFade) < 0.002 ? target : newFade
            publish()
        }

        // Look-to-focus: after the head rests on another screen for 0.35 s (and the mouse is idle).
        guard lookToFocusEnabled, drag == nil, now - lastPointerActivity > 0.6 else { lookCandidate = nil; return }
        let hit = SpaceGeometry.hitTest(forward, screens: layout.screens, aspect: aspect, includeHandles: false)
        guard case let .content(id, _) = hit else { lookCandidate = nil; return }
        if id != lookCandidate { lookCandidate = id; lookSince = now; return }
        if id != lookFocused, now - lookSince > 0.35, let s = layout.screens.first(where: { $0.id == id }) {
            lookFocused = id
            onLookFocus?(s)
        }
    }

    /// Tell look-to-focus which screen currently has the pointer (so it does not fight the mouse).
    func pointerIsOn(_ screen: UUID?) { lookFocused = screen }

    var isFadedOut: Bool { fade < 0.05 }

    // MARK: Snapshot

    private func publish() {
        var s = SceneState()
        s.screens = layout.screens.map { SceneScreen(placement: $0, textureIndex: textureIndex(for: $0.source), alpha: fade, aspect: aspect($0)) }
        s.showHandles = alwaysShowHandles || cursor != nil || drag != nil
        s.hover = hover
        s.dragging = drag != nil
        s.cursor = cursor
        lock.withLock { snapshot = s }
    }

    /// Thread-safe: the scene for the render thread, with per-view extras applied.
    nonisolated func scene(roomGrid: Bool = false, headOverride: simd_quatd? = nil) -> SceneState {
        var s = lock.withLock { snapshot }
        s.roomGrid = roomGrid
        s.headOverride = headOverride
        return s
    }
}

extension SpaceLayoutPreset {
    var hasMain: Bool { screens.contains { $0.source == .mainDisplay } }
}
