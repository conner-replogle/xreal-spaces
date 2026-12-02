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
    /// Where the dragged item last was without overlapping anything (it never ends up on top of another).
    private var lastLegal: ScreenPlacement?
    /// Where the moved item will land when let go (an empty slot, lined up, never overlapping); shown as a ghost
    /// while the item itself follows the dot exactly.
    private var landing: ScreenPlacement?
    /// After letting go the item eases into its landing spot.
    private var settling: (from: ScreenPlacement, to: ScreenPlacement, start: Double)?
    static let settleTime = 0.18
    /// A just-added item rides on the dot until a click puts it down.
    private(set) var carrying = false
    private(set) var cursor: (yaw: Double, pitch: Double)?
    var alwaysShowHandles = false
    var seeThroughEnabled = true
    var lookToFocusEnabled = true
    /// Dragged screens snap into line (LayoutSnap); off = free placement.
    var gridPlacement = true
    /// The arrange layer (Fn held): chrome on every item, glass toolbar, slot ghosts while dragging.
    private(set) var arranging = false
    var template: SpaceTemplate = .grid3x3 { didSet { ui?.templateName = template.name; publish() } }
    /// The toolbar and window picker (set by the app; needs a Metal device for its textures).
    var ui: ArrangeUI?
    /// An item's close button was clicked (the app removes it, returning a window to the Mac first).
    var onCloseItem: ((ScreenPlacement) -> Void)?
    private var uiHover: ArrangeUI.Element?
    private var dropSlot: Int?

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
        self.layout = Self.onSphere(layout)
        publish()
    }

    // MARK: Layout

    var hasMainDisplay: Bool { layout.screens.contains { $0.source == .mainDisplay } }

    /// Window items in a fixed order (by id): their streams follow the display streams in that order.
    var windowItems: [ScreenPlacement] {
        layout.screens.filter { $0.source == .window }.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    /// Index of an item's texture in capture order: the main display first (if shown), then virtual
    /// displays, then windows.
    func textureIndex(for item: ScreenPlacement) -> Int {
        let base = hasMainDisplay ? 1 : 0
        switch item.source {
        case .mainDisplay: return 0
        case .virtual(let i): return base + i
        case .window: return base + layout.virtualCount + (windowItems.firstIndex { $0.id == item.id } ?? 999)
        }
    }

    func aspect(_ s: ScreenPlacement) -> Double { aspectProvider?(s) ?? s.resolution?.aspect ?? 9.0 / 16 }

    /// Every screen on one sphere: the same distance (the first screen's), curved screens as sphere patches.
    static func onSphere(_ preset: SpaceLayoutPreset) -> SpaceLayoutPreset {
        var p = preset
        let r = p.screens.first?.distance ?? 1.5
        for i in p.screens.indices { p.screens[i].distance = r }
        return p
    }

    /// The radius of the sphere the screens are on, metres.
    /// Everything sits at one distance; while an item is lifted (dragged, settling) that distance is held.
    var sphereRadius: Double { heldRadius ?? layout.screens.first(where: { $0.id != drag?.screen }).map(\.distance) ?? layout.screens.first?.distance ?? 1.5 }
    private var heldRadius: Double?

    func setLayout(_ preset: SpaceLayoutPreset) {
        let preset = Self.onSphere(preset)
        let structural = preset.virtualCount != layout.virtualCount || preset.hasMain != layout.hasMain
            || (0..<preset.virtualCount).contains { preset.resolution(ofVirtual: $0) != layout.resolution(ofVirtual: $0) }
            || Self.windows(preset) != Self.windows(layout)
        layout = preset
        drag = nil
        carrying = false
        lastLegal = nil
        landing = nil
        settling = nil
        heldRadius = nil
        hover = .none
        publish()
        onLayoutChanged?(layout, structural)
    }

    func updateScreen(_ s: ScreenPlacement) {
        guard let i = layout.screens.firstIndex(where: { $0.id == s.id }) else { return }
        layout.screens[i] = s
        publish()
    }

    func setCurvature(_ c: Double) {
        for i in layout.screens.indices { layout.screens[i].curvature = c }
        publish()
        onLayoutChanged?(layout, false)
    }

    // MARK: Arrange layer

    /// The space takes the pointer (glasses on): items show their bar and handles when the pointer is near.
    func beginArranging(gaze: (yaw: Double, pitch: Double)) {
        arranging = true
        publish()
    }

    /// The toolbar (Add Window, Add Screen, Template, Recenter), opened below where you look.
    private(set) var toolbarOpen = false
    func toggleToolbar(gaze: (yaw: Double, pitch: Double)) {
        if toolbarOpen { closeToolbar(); return }
        toolbarOpen = true
        ui?.open(gaze: gaze)
        publish()
    }
    func closeToolbar() {
        toolbarOpen = false
        ui?.close()
        uiHover = nil
        publish()
    }

    /// The window items (a change starts or stops their streams).
    private static func windows(_ l: SpaceLayoutPreset) -> [String] {
        l.screens.filter { $0.source == .window }.map(\.id.uuidString).sorted()
    }

    func endArranging() {
        if carrying { drop() }
        if drag != nil { pointerUp() }
        arranging = false
        toolbarOpen = false
        ui?.close()
        uiHover = nil
        cursor = nil
        hover = .none
        publish()
    }

    /// Adds an item in the template's nearest empty slot, else the nearest empty spot beside the others.
    func add(_ item: ScreenPlacement) {
        var p = item
        p.distance = sphereRadius
        if let i = template.openSlots(among: layout.screens, aspect: aspect).first {
            p = template.place(p, inSlot: i, aspect: aspect(p))
        } else {
            p.yaw = 0; p.pitch = 0; p.slot = nil
            p = LayoutSnap.nearestFree(p, among: layout.screens, aspect: aspect) ?? p
        }
        var l = layout
        l.screens.append(p)
        setLayout(l)
    }

    /// Puts every item into the template's slots, nearest to straight ahead first (extra items stay free).
    func arrangeInTemplate() {
        var l = layout
        let order = l.screens.indices.sorted { hypot(l.screens[$0].yaw, l.screens[$0].pitch) < hypot(l.screens[$1].yaw, l.screens[$1].pitch) }
        for i in l.screens.indices { l.screens[i].slot = nil }
        for i in order {
            guard let slot = template.freeSlot(among: l.screens) else { break }
            l.screens[i] = template.place(l.screens[i], inSlot: slot, aspect: aspect(l.screens[i]))
        }
        setLayout(l)
    }

    /// Where the space pointer may go: around the items and the toolbar, plus `margin` degrees, so it can't
    /// wander off behind you. (min yaw, max yaw, min pitch, max pitch)
    func pointerBounds(margin: Double = 8) -> (minYaw: Double, maxYaw: Double, minPitch: Double, maxPitch: Double)? {
        var boxes = layout.screens.filter { $0.id != drag?.screen }.map { s in
            (yaw: s.yaw, pitch: s.pitch, hw: LayoutSnap.halfYaw(s), hh: s.heightDegrees(aspect: aspect(s)) / 2)
        }
        if toolbarOpen, let ui { boxes += ui.areas.map { (yaw: $0.yaw, pitch: $0.pitch, hw: $0.hw, hh: $0.hh) } }
        guard !boxes.isEmpty else { return nil }
        return (boxes.map { $0.yaw - $0.hw }.min()! - margin, boxes.map { $0.yaw + $0.hw }.max()! + margin,
                max(-85, boxes.map { $0.pitch - $0.hh }.min()! - margin), min(85, boxes.map { $0.pitch + $0.hh }.max()! + margin))
    }

    /// Picks up an item: it follows the dot (never over another item) until `drop()`.
    func carry(_ id: UUID) {
        guard arranging, let c = cursor, var s = layout.screens.first(where: { $0.id == id }) else { return }
        s.yaw = c.yaw; s.pitch = c.pitch; s.slot = nil
        s = LayoutSnap.nearestFree(s, among: layout.screens, aspect: aspect) ?? s
        updateScreen(s)
        heldRadius = sphereRadius
        guard let d = ScreenDrag(hit: .moveHandle(screen: id), screens: layout.screens, cursorYaw: s.yaw, cursorPitch: s.pitch) else { return }
        drag = d
        lastLegal = s
        landing = nil
        settling = nil
        carrying = true
        uiHover = nil
        ui?.setHover(nil)
        pointer(ray: SpaceGeometry.ray(yaw: c.yaw, pitch: c.pitch))
    }

    /// Puts the carried item down where it is.
    func drop() {
        guard carrying else { return }
        carrying = false
        pointerUp()
    }

    func remove(_ id: UUID) {
        var l = layout
        l.screens.removeAll { $0.id == id }
        setLayout(l)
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
                var moved = d.apply(cursorYaw: a.yaw, cursorPitch: a.pitch, aspect: aspect(s))
                moved.slot = nil
                dropSlot = nil
                let others = layout.screens.filter { $0.id != s.id }
                if d.kind == .move {
                    // Follows the dot exactly; the landing spot is worked out alongside and shown as a ghost.
                    var spot = moved
                    spot.distance = sphereRadius
                    landing = landingSpot(for: spot, cursor: a, others: others)
                    moved.distance = sphereRadius * 0.96             // lifted: floats just in front of the others
                    updateScreen(moved)
                    return hover
                }
                if d.kind == .move, arranging, let i = template.slot(at: a.yaw, pitch: a.pitch),
                   template.openSlots(among: layout.screens, aspect: aspect, ignoring: s.id).contains(i) {
                    dropSlot = i                                   // over an empty slot: it drops in there
                    moved = template.place(moved, inSlot: i, aspect: aspect(s))
                } else if gridPlacement, d.kind == .move {
                    moved = LayoutSnap.snapMove(moved, others: others, aspect: aspect)
                }
                // Never on top of another item: a move slides to the nearest empty spot, a resize stops.
                if !LayoutSnap.isFree(moved, among: others, aspect: aspect) {
                    let slid = d.kind == .move ? LayoutSnap.nearestFree(moved, among: others, aspect: aspect) : nil
                    moved = slid ?? lastLegal ?? s
                    dropSlot = nil
                }
                lastLegal = moved
                updateScreen(moved)
            }
            return hover
        }
        if toolbarOpen, let e = ui?.hit(ray) {
            uiHover = e
            ui?.setHover(e)
            hover = .none
            publish()
            return .none
        }
        uiHover = nil
        ui?.setHover(nil)
        hover = SpaceGeometry.hitTest(ray, screens: layout.screens, aspect: aspect)
        publish()
        return hover
    }

    /// Where a moved item would land: the empty slot under the dot, else lined up with its neighbours, slid
    /// out of any overlap; else where it last could land.
    private func landingSpot(for moved: ScreenPlacement, cursor a: (yaw: Double, pitch: Double), others: [ScreenPlacement]) -> ScreenPlacement? {
        var spot = moved
        if arranging, let i = template.slot(at: a.yaw, pitch: a.pitch),
           template.openSlots(among: layout.screens, aspect: aspect, ignoring: moved.id).contains(i) {
            dropSlot = i
            return template.place(moved, inSlot: i, aspect: aspect(moved))
        }
        if gridPlacement { spot = LayoutSnap.snapMove(spot, others: others, aspect: aspect) }
        if !LayoutSnap.isFree(spot, among: others, aspect: aspect) {
            spot = LayoutSnap.nearestFree(spot, among: others, aspect: aspect) ?? landing ?? lastLegal ?? spot
        }
        return spot
    }

    /// Press: starts a move/resize drag if over a handle. Returns true if the press was used.
    func pointerDown() -> Bool {
        if toolbarOpen, let e = uiHover { ui?.press(e); publish(); return true }
        if arranging, case .close(let id) = hover, let s = layout.screens.first(where: { $0.id == id }) {
            hover = .none
            onCloseItem?(s)
            return true
        }
        let hit = hover
        guard let c = cursor, let d = ScreenDrag(hit: hit, screens: layout.screens, cursorYaw: c.yaw, cursorPitch: c.pitch) else { return false }
        drag = d
        landing = nil
        settling = nil
        heldRadius = nil
        heldRadius = sphereRadius
        lastLegal = layout.screens.first { $0.id == d.screen }
        // Bring the dragged screen to the front (drawn last, wins hit tests).
        if let i = layout.screens.firstIndex(where: { $0.id == d.screen }) {
            let s = layout.screens.remove(at: i)
            layout.screens.append(s)
        }
        publish()
        return true
    }

    func pointerUp() {
        guard let d = drag, !carrying else { return }
        drag = nil
        lastLegal = nil
        if let to = landing, let from = layout.screens.first(where: { $0.id == d.screen }) {
            landing = nil
            dropSlot = nil
            settling = (from, to, CACurrentMediaTime())       // eases in; saved when it gets there
            publish()
            return
        }
        heldRadius = nil
        dropSlot = nil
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
        if let st = settling {
            let t = min(1, (now - st.start) / Self.settleTime)
            let e = 1 - pow(1 - t, 3)                          // ease out
            var p = st.to
            p.yaw = st.from.yaw + LayoutSnap.wrapDegrees(st.to.yaw - st.from.yaw) * e
            p.pitch = st.from.pitch + (st.to.pitch - st.from.pitch) * e
            p.widthDegrees = st.from.widthDegrees + (st.to.widthDegrees - st.from.widthDegrees) * e
            p.distance = st.from.distance + (st.to.distance - st.from.distance) * e
            updateScreen(p)
            if t >= 1 {
                settling = nil
                heldRadius = nil
                onLayoutChanged?(layout, false)
            }
        }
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

    /// The screen the pointer is on: drawn last, so it is on top where screens overlap.
    var focusedSource: ScreenSource? { didSet { if focusedSource != oldValue { publish() } } }

    /// A window is being dragged: the empty screens show a faint outline (where it can go).
    var showDropTargets = false { didSet { if showDropTargets != oldValue { publish() } } }

    /// Virtual screens with windows on them (nil = show all): only these are drawn.
    var occupiedVirtual: Set<Int>? { didSet { if occupiedVirtual != oldValue { publish() } } }

    /// The Mac pointer to draw (set by the app as the mouse moves; nil while arranging or off the items).
    var macPointer: ScenePanel? { didSet { publish() } }

    /// Rebuilds the render snapshot once per run-loop turn however many changes came in (mouse events
    /// arrive far faster than frames).
    private var publishQueued = false
    private func publish() {
        guard !publishQueued else { return }
        publishQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.publishQueued = false
            self.publishNow()
        }
    }

    private func publishNow() {
        var s = SceneState()
        var overContent = false
        if case .content = hover, drag == nil { overContent = true }
        if overContent { s.macPointer = macPointer }
        let visible = layout.screens.filter { item in
            if case .virtual(let i) = item.source, let shown = occupiedVirtual { return shown.contains(i) }
            return true
        }
        s.screens = (visible.filter { $0.source != focusedSource } + visible.filter { $0.source == focusedSource }).map { SceneScreen(placement: $0, textureIndex: textureIndex(for: $0), alpha: fade, aspect: aspect($0)) }
        s.showHandles = alwaysShowHandles || cursor != nil || drag != nil
        s.hover = hover
        s.dragging = drag != nil
        s.cursor = cursor
        if arranging || alwaysShowHandles { buildChrome(into: &s) }
        if showDropTargets, let shown = occupiedVirtual {
            for item in layout.screens {
                guard case .virtual(let i) = item.source, !shown.contains(i) else { continue }
                var g = item
                g.distance *= 1.002
                let a = aspect(item)
                s.chrome.append(SceneChrome(placement: g, aspect: a, shape: .fill(radius: 0.015), color: SIMD4(0.55, 0.7, 1, 0.06)))
                s.chrome.append(SceneChrome(placement: g, aspect: a, shape: .outline(radius: 0.015), color: SIMD4(0.8, 0.88, 1, 0.45)))
            }
        }
        if arranging, let c = cursor, !(overContent && macPointer != nil) {
            // A white dot with a dark ring: visible over light and dark content.
            let ring = ScreenPlacement(source: .mainDisplay, yaw: c.yaw, pitch: c.pitch, distance: 1.0, widthDegrees: 1.5, curvature: 0)
            s.chrome.append(SceneChrome(placement: ring, aspect: 1, shape: .fill(radius: 0.5), color: SIMD4(0.05, 0.05, 0.07, 0.75)))
            let dot = ScreenPlacement(source: .mainDisplay, yaw: c.yaw, pitch: c.pitch, distance: 0.999, widthDegrees: 1.1, curvature: 0)
            s.pointerDot = SceneChrome(placement: dot, aspect: 1, shape: .fill(radius: 0.5), color: SIMD4(1, 1, 1, 0.95))
        }
        lock.withLock { snapshot = s }
    }

    /// The arrange layer's visionOS-style chrome: slot ghosts while dragging, and per item a window bar,
    /// close button and corner arcs (brighter when hovered or dragged).
    private func buildChrome(into s: inout SceneState) {
        if let spot = landing, drag != nil {
            // Where the item will land.
            var g = spot
            g.distance = spot.distance * 1.003
            s.chrome.append(SceneChrome(placement: g, aspect: aspect(spot), shape: .fill(radius: 0.02), color: SIMD4(0.55, 0.7, 1, 0.14)))
            s.chrome.append(SceneChrome(placement: g, aspect: aspect(spot), shape: .outline(radius: 0.02), color: SIMD4(0.85, 0.92, 1, 0.9)))
        }
        if let d = drag, arranging {
            let open = Set(template.openSlots(among: layout.screens, aspect: aspect, ignoring: d.screen))
            for (i, slot) in template.slots.enumerated() where open.contains(i) && i != dropSlot {
                let p = ScreenPlacement(source: .mainDisplay, yaw: slot.yaw, pitch: slot.pitch, distance: sphereRadius * 1.002,
                                        widthDegrees: slot.widthDegrees, curvature: 0)
                let lit = i == dropSlot
                s.chrome.append(SceneChrome(placement: p, aspect: 9.0 / 16, shape: .fill(radius: 0.02),
                                            color: SIMD4(0.55, 0.7, 1, lit ? 0.16 : 0.05)))
                s.chrome.append(SceneChrome(placement: p, aspect: 9.0 / 16, shape: .outline(radius: 0.02),
                                            color: SIMD4(0.8, 0.88, 1, lit ? 0.9 : 0.35)))
            }
        }
        // The bar, × and corners only on the item the pointer is at (or that is being moved).
        let near: UUID? = drag?.screen ?? {
            switch hover {
            case .content(let id, _), .moveHandle(let id), .close(let id): return id
            case .resizeHandle(let id, _, _): return id
            default: return nil
            }
        }()
        for item in layout.screens where item.id == near || alwaysShowHandles {
            let a = aspect(item)
            let halfW = item.widthDegrees / 2, halfH = item.heightDegrees(aspect: a) / 2
            let dragged = drag?.screen == item.id
            func element(_ part: Chrome.Part) -> (ScreenPlacement, Double) {
                let f = Chrome.frame(part, halfW: halfW, halfH: halfH, widthDegrees: item.widthDegrees)
                let point = item.surfacePoint(dx: f.dx, dy: f.dy, push: 0.01)
                let dir = SpaceGeometry.angles(of: point)
                let q = ScreenPlacement(source: .mainDisplay, yaw: dir.yaw, pitch: dir.pitch, distance: simd_length(point),
                                        widthDegrees: f.w, curvature: 0)
                return (q, tan(f.h / 2 * .pi / 180) / tan(f.w / 2 * .pi / 180))
            }
            let barHot = dragged || hover == .moveHandle(screen: item.id)
            let (bar, barAspect) = element(.bar)
            s.chrome.append(SceneChrome(placement: bar, aspect: barAspect, shape: .fill(radius: Float(barAspect / 2)),
                                        color: SIMD4(1, 1, 1, barHot ? 0.92 : 0.5)))
            if !dragged, let icon = ui?.closeIcon {
                let (close, ca) = element(.close)
                let hot = hover == .close(screen: item.id)
                s.panels.append(ScenePanel(placement: close, aspect: ca, texture: icon, radius: 0.5))
                if hot {
                    s.chrome.append(SceneChrome(placement: close, aspect: ca, shape: .outline(radius: 0.5), color: SIMD4(1, 1, 1, 0.9)))
                }
            }
            for side in [-1, 1] {
                let (corner, _) = element(.corner(side))
                let hot: Bool = { if case .resizeHandle(let id, let h, _) = hover { return id == item.id && h == side }; return false }()
                let resizing: Bool = { if case .resize(let h, _)? = drag?.kind { return dragged && h == side }; return false }()
                s.chrome.append(SceneChrome(placement: corner, aspect: 1, shape: .cornerArc(side: side),
                                            color: SIMD4(1, 1, 1, hot || resizing ? 0.95 : 0.45)))
            }
        }
        if toolbarOpen, let ui { s.panels += ui.panels() }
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
