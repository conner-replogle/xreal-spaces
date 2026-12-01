import Foundation
import simd

/// What a screen in the space shows.
public enum ScreenSource: Codable, Hashable, Sendable {
    /// The Mac's own (built-in or main) display.
    case mainDisplay
    /// A virtual display created by the app, by index (a whole extra desktop).
    case virtual(Int)
    /// One app window (the item's `window`), kept on the shared desk display and streamed on its own.
    case window
}

/// Resolution of a virtual display, in points.
public struct VirtualResolution: Codable, Hashable, Sendable {
    public var width: Int
    public var height: Int
    public var hiDPI: Bool
    public init(width: Int, height: Int, hiDPI: Bool = true) { self.width = width; self.height = height; self.hiDPI = hiDPI }
    public static let landscape1080 = VirtualResolution(width: 1920, height: 1080)
    public static let portrait1080 = VirtualResolution(width: 1080, height: 1920)
    public static let ultrawide = VirtualResolution(width: 3840, height: 1080)
    public static let qhd = VirtualResolution(width: 2560, height: 1440)
    /// Height / width.
    public var aspect: Double { Double(height) / Double(width) }
}

/// One screen floating in the space around the viewer.
/// Angles in degrees: `yaw` positive = to the right, `pitch` positive = up. Sizes are angular.
public struct ScreenPlacement: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var source: ScreenSource
    public var yaw: Double
    public var pitch: Double
    /// Distance from the eyes, metres.
    public var distance: Double
    /// Horizontal angle the screen spans.
    public var widthDegrees: Double
    /// 0 = flat, 1 = bent around the viewer.
    public var curvature: Double
    /// Resolution for virtual screens (ignored for the main display).
    public var resolution: VirtualResolution?
    /// When set, this item shows one app window: its virtual display is sized to the window, which the app
    /// moves onto it and keeps filling it.
    public var window: WindowBinding?
    /// The template slot the item sits in (nil = placed freely).
    public var slot: Int?

    public init(id: UUID = UUID(), source: ScreenSource, yaw: Double = 0, pitch: Double = 0, distance: Double = 1.5,
                widthDegrees: Double = 40, curvature: Double = 1, resolution: VirtualResolution? = nil,
                window: WindowBinding? = nil, slot: Int? = nil) {
        self.id = id; self.source = source; self.yaw = yaw; self.pitch = pitch; self.distance = distance
        self.widthDegrees = widthDegrees; self.curvature = curvature; self.resolution = resolution
        self.window = window; self.slot = slot
    }

    /// Rotation that takes the screen's local frame (centred straight ahead) to its place.
    public var orientation: simd_quatd {
        simd_quatd(angle: -yaw * .pi / 180, axis: SIMD3(0, 1, 0)) * simd_quatd(angle: pitch * .pi / 180, axis: SIMD3(1, 0, 0))
    }

    /// Curved screens are patches of the sphere around the viewer: every point the same distance away,
    /// spanning `widthDegrees` × `widthDegrees·aspect` of angle about the screen's centre.
    public var isSpherical: Bool { curvature >= 0.5 }

    /// Vertical angle the screen spans for a content aspect (height / width).
    public func heightDegrees(aspect: Double) -> Double {
        if isSpherical { return widthDegrees * aspect }
        // Flat: `widthDegrees` is the angle it spans; physically 2R·tan(w/2) wide, aspect times that tall.
        return Template.flatHeight(widthDegrees, aspect: aspect)
    }

    /// Triangle-strip mesh (positions in the anchored frame, uv 0…1).
    public func mesh(aspect: Double, segments: Int = 48) -> [ScreenVertex] {
        if isSpherical { return sphereMesh(aspect: aspect, columns: segments, rows: max(8, segments / 2)) }
        if curvature < 0.01 {
            // A flat panel facing the viewer: corners at ±R·tan(w/2), ±R·tan(w/2)·aspect on the plane z = −R.
            let x = distance * tan(widthDegrees / 2 * .pi / 180), y = x * aspect, q = orientation
            return [(-x, y, 0.0, 0.0), (-x, -y, 0, 1), (x, y, 1, 0), (x, -y, 1, 1)].map { px, py, u, v in
                let p = q.act(SIMD3(px, py, -distance))
                return ScreenVertex(position: SIMD4(Float(p.x), Float(p.y), Float(p.z), 1), uv: SIMD2(Float(u), Float(v)))
            }
        }
        var l = ScreenLayout()
        l.radius = distance
        l.screenSpanDegrees = widthDegrees
        l.gapDegrees = 0
        l.curvature = curvature
        l.elevationDegrees = 0
        l.focusIndex = 0
        let q = orientation
        return l.mesh(index: 0, count: 1, aspect: aspect, segments: segments).map { v in
            let p = q.act(SIMD3<Double>(Double(v.position.x), Double(v.position.y), Double(v.position.z)))
            return ScreenVertex(position: SIMD4(Float(p.x), Float(p.y), Float(p.z), 1), uv: v.uv)
        }
    }

    /// A sphere patch as one triangle strip (rows joined by degenerate triangles).
    func sphereMesh(aspect: Double, columns: Int, rows: Int) -> [ScreenVertex] {
        let w = widthDegrees, h = heightDegrees(aspect: aspect), q = orientation
        func vertex(_ u: Double, _ v: Double) -> ScreenVertex {
            let p = q.act(SpaceGeometry.ray(yaw: (u - 0.5) * w, pitch: (0.5 - v) * h)) * distance
            return ScreenVertex(position: SIMD4(Float(p.x), Float(p.y), Float(p.z), 1), uv: SIMD2(Float(u), Float(v)))
        }
        var out: [ScreenVertex] = []
        out.reserveCapacity((rows) * (columns + 1) * 2 + rows * 2)
        for r in 0..<rows {
            let v0 = Double(r) / Double(rows), v1 = Double(r + 1) / Double(rows)
            if r > 0 { out.append(vertex(0, v0)) }                // degenerate join from the previous row
            for c in 0...columns {
                let u = Double(c) / Double(columns)
                out.append(vertex(u, v0)); out.append(vertex(u, v1))
            }
            if r < rows - 1 { out.append(vertex(1, v1)) }
        }
        return out
    }

    /// Where a view ray (unit vector from the eyes, anchored frame) meets the screen's surface:
    /// angular offsets from the screen centre in degrees (x right, y up) and texture coordinates.
    public func project(_ ray: SIMD3<Double>, aspect: Double) -> (dx: Double, dy: Double, uv: SIMD2<Double>)? {
        let d = orientation.inverse.act(simd_normalize(ray))
        guard d.z < -1e-6 else { return nil }                // behind the viewer relative to this screen
        if isSpherical {
            let dx = atan2(d.x, -d.z) * 180 / .pi, dy = asin(max(-1, min(1, d.y))) * 180 / .pi
            let hw = widthDegrees / 2, hh = heightDegrees(aspect: aspect) / 2
            return (dx, dy, SIMD2((dx + hw) / (2 * hw), (hh - dy) / (2 * hh)))
        }
        if curvature < 0.01 {
            // Flat: angles from the centre; texture coordinates linear across the panel's surface.
            let tx = d.x / -d.z, ty = d.y / -d.z
            let dx = atan(tx) * 180 / .pi, dy = atan(ty) * 180 / .pi
            let hx = tan(widthDegrees / 2 * .pi / 180), hy = tan(heightDegrees(aspect: aspect) / 2 * .pi / 180)
            return (dx, dy, SIMD2((tx / hx + 1) / 2, (1 - ty / hy) / 2))
        }
        let halfW = widthDegrees / 2
        // Horizontal: azimuth on a cylinder, or the flat-plane equivalent, blended by curvature.
        let azimuth = atan2(d.x, -d.z) * 180 / .pi
        let flatX = atan(d.x / -d.z) * 180 / .pi
        let dx = flatX + (azimuth - flatX) * curvature
        // Vertical: elevation measured on the screen surface.
        let horiz = sqrt(d.x * d.x + d.z * d.z)
        let cylY = atan2(d.y, horiz) * 180 / .pi
        let flatY = atan(d.y / -d.z) * 180 / .pi
        let dy = flatY + (cylY - flatY) * curvature
        let halfH = heightDegrees(aspect: aspect) / 2
        let uv = SIMD2((dx + halfW) / (2 * halfW), (halfH - dy) / (2 * halfH))
        return (dx, dy, uv)
    }
}

/// A named arrangement of screens.
public struct SpaceLayoutPreset: Codable, Equatable, Identifiable, Sendable {
    public var id: String { name }
    public var name: String
    public var screens: [ScreenPlacement]

    public init(name: String, screens: [ScreenPlacement]) { self.name = name; self.screens = screens }

    /// Number of virtual displays the layout needs.
    public var virtualCount: Int { screens.reduce(0) { if case .virtual(let i) = $1.source { return max($0, i + 1) }; return $0 } }

    /// Window items used to have a virtual display each; now they live on the shared desk display. Converts
    /// such items and renumbers the remaining virtual displays 0, 1, … in order.
    public func migratingWindowsToDesk() -> SpaceLayoutPreset {
        var out = self
        var renumber: [Int: Int] = [:]
        for i in out.screens.indices {
            guard case .virtual(let v) = out.screens[i].source else { continue }
            if out.screens[i].window != nil { out.screens[i].source = .window; continue }
            if renumber[v] == nil { renumber[v] = renumber.count }
        }
        let order = renumber.keys.sorted()
        for (n, v) in order.enumerated() { renumber[v] = n }
        for i in out.screens.indices {
            if case .virtual(let v) = out.screens[i].source, let n = renumber[v] { out.screens[i].source = .virtual(n) }
        }
        return out
    }

    public func resolution(ofVirtual index: Int) -> VirtualResolution {
        screens.first { $0.source == .virtual(index) }?.resolution ?? .landscape1080
    }

    // Built-in presets. 40° wide screens at 1.5 m with 2° gaps (the 1S shows ~46° horizontally).
    public static let single = SpaceLayoutPreset(name: "Single", screens: [
        ScreenPlacement(source: .mainDisplay, widthDegrees: 44),
    ])
    public static let dual = SpaceLayoutPreset(name: "Dual", screens: [
        ScreenPlacement(source: .mainDisplay, yaw: 0),
        ScreenPlacement(source: .virtual(0), yaw: 42, resolution: .landscape1080),
    ])
    public static let triple = SpaceLayoutPreset(name: "Triple", screens: [
        ScreenPlacement(source: .virtual(0), yaw: -42, resolution: .landscape1080),
        ScreenPlacement(source: .mainDisplay, yaw: 0),
        ScreenPlacement(source: .virtual(1), yaw: 42, resolution: .landscape1080),
    ])
    /// Portrait – landscape – portrait, popular for coding.
    public static let code = SpaceLayoutPreset(name: "Code", screens: [
        ScreenPlacement(source: .virtual(0), yaw: -33, widthDegrees: 22, resolution: .portrait1080),
        ScreenPlacement(source: .mainDisplay, yaw: 0),
        ScreenPlacement(source: .virtual(1), yaw: 33, widthDegrees: 22, resolution: .portrait1080),
    ])
    public static let ultrawide = SpaceLayoutPreset(name: "Ultrawide", screens: [
        ScreenPlacement(source: .mainDisplay, yaw: 0, widthDegrees: 34),
        ScreenPlacement(source: .virtual(0), yaw: 0, pitch: 22, distance: 1.8, widthDegrees: 80, resolution: .ultrawide),
    ])
    public static let quad = SpaceLayoutPreset(name: "Quad", screens: [
        ScreenPlacement(source: .virtual(0), yaw: -21, pitch: 13, widthDegrees: 40, resolution: .landscape1080),
        ScreenPlacement(source: .virtual(1), yaw: 21, pitch: 13, widthDegrees: 40, resolution: .landscape1080),
        ScreenPlacement(source: .mainDisplay, yaw: -21, pitch: -12, widthDegrees: 40),
        ScreenPlacement(source: .virtual(2), yaw: 21, pitch: -12, widthDegrees: 40, resolution: .landscape1080),
    ])
    public static let builtIn: [SpaceLayoutPreset] = [.single, .dual, .triple, .code, .ultrawide, .quad]
}

/// What part of a screen a pointer is over.
public enum SpaceHit: Equatable, Sendable {
    case none
    /// On the screen's content, at texture coordinates `uv`.
    case content(screen: UUID, uv: SIMD2<Double>)
    /// On the window bar below the screen (drag to move).
    case moveHandle(screen: UUID)
    /// On a corner handle (drag to resize).
    case resizeHandle(screen: UUID, horizontal: Int, vertical: Int)   // -1 left/bottom, +1 right/top, 0 none
    /// On the close button beside the window bar.
    case close(screen: UUID)

    public var screen: UUID? {
        switch self {
        case .none: return nil
        case .content(let s, _), .moveHandle(let s), .resizeHandle(let s, _, _), .close(let s): return s
        }
    }
}

public enum SpaceGeometry {
    /// Margin around each screen where its resize handles sit, degrees.
    public static let handleMargin = 2.0
    /// The move bar: gap above the top edge and its height, degrees; and its width as a fraction of the screen.
    public static let barGap = 0.8, barHeight = 1.6, barWidthFraction = 0.3

    /// Unit view ray for a direction given as yaw (right +) and pitch (up +), degrees.
    public static func ray(yaw: Double, pitch: Double) -> SIMD3<Double> {
        let y = yaw * .pi / 180, p = pitch * .pi / 180
        return SIMD3(sin(y) * cos(p), sin(p), -cos(y) * cos(p))
    }

    /// Yaw/pitch (degrees) of a ray.
    public static func angles(of ray: SIMD3<Double>) -> (yaw: Double, pitch: Double) {
        let r = simd_normalize(ray)
        return (atan2(r.x, -r.z) * 180 / .pi, asin(max(-1, min(1, r.y))) * 180 / .pi)
    }

    /// Finds what the ray points at. Content wins over handles (later screens are on top); between
    /// overlapping resize bands the nearest edge wins.
    public static func hitTest(_ ray: SIMD3<Double>, screens: [ScreenPlacement], aspect: (ScreenPlacement) -> Double,
                               includeHandles: Bool = true) -> SpaceHit {
        var content: SpaceHit?
        var move: SpaceHit?
        var resize: (SpaceHit, Double)?
        for s in screens {
            let a = aspect(s)
            guard let p = s.project(ray, aspect: a) else { continue }
            let halfW = s.widthDegrees / 2, halfH = s.heightDegrees(aspect: a) / 2
            if abs(p.dx) <= halfW, abs(p.dy) <= halfH {
                content = .content(screen: s.id, uv: p.uv)
                continue
            }
            guard includeHandles else { continue }
            if let part = Chrome.part(at: (p.dx, p.dy), halfW: halfW, halfH: halfH, widthDegrees: s.widthDegrees) {
                switch part {
                case .bar: move = .moveHandle(screen: s.id)
                case .close: move = .close(screen: s.id)
                case .corner(let h):
                    let outside = hypot(max(0, abs(p.dx) - halfW), max(0, abs(p.dy) - halfH))
                    if resize == nil || outside < resize!.1 { resize = (.resizeHandle(screen: s.id, horizontal: h, vertical: -1), outside) }
                }
            }
        }
        return content ?? move ?? resize?.0 ?? .none
    }
}

/// Drag state machine for moving and resizing screens with the space cursor.
public struct ScreenDrag: Sendable {
    public enum Kind: Sendable, Equatable { case move, resize(horizontal: Int, vertical: Int) }
    public let screen: UUID
    public let kind: Kind
    private let start: ScreenPlacement
    private let startYaw: Double, startPitch: Double
    public static let minWidth = 12.0, maxWidth = 120.0

    public init?(hit: SpaceHit, screens: [ScreenPlacement], cursorYaw: Double, cursorPitch: Double) {
        let id: UUID
        switch hit {
        case .moveHandle(let i): kind = .move; id = i
        case .resizeHandle(let i, let h, let v): kind = .resize(horizontal: h, vertical: v); id = i
        default: return nil
        }
        guard let s = screens.first(where: { $0.id == id }) else { return nil }
        screen = id
        start = s
        startYaw = cursorYaw
        startPitch = cursorPitch
    }

    /// The screen's placement for the current cursor direction. Resizing keeps the content aspect and
    /// pins the opposite edge.
    public func apply(cursorYaw: Double, cursorPitch: Double, aspect: Double, wholeDegrees: Bool = false) -> ScreenPlacement {
        var s = start
        let dYaw = cursorYaw - startYaw, dPitch = cursorPitch - startPitch
        switch kind {
        case .move:
            s.yaw = start.yaw + dYaw
            s.pitch = max(-60, min(60, start.pitch + dPitch))
        case .resize(let h, let v):
            // Width change from the horizontal drag; a vertical-only drag scales via the height.
            var dw = Double(h) * dYaw
            if h == 0 {
                let dh = Double(v) * dPitch
                let startH = start.heightDegrees(aspect: aspect)
                dw = start.widthDegrees * (startH + dh) / startH - start.widthDegrees
            }
            var w = max(Self.minWidth, min(Self.maxWidth, start.widthDegrees + dw))
            if wholeDegrees { w = w.rounded() }
            let applied = w - start.widthDegrees
            s.widthDegrees = w
            // Keep the opposite edge where it was.
            if h != 0 { s.yaw = start.yaw + Double(h) * applied / 2 }
            if v != 0 {
                let dhApplied = s.heightDegrees(aspect: aspect) - start.heightDegrees(aspect: aspect)
                s.pitch = start.pitch + Double(v) * dhApplied / 2
            }
        }
        return s
    }
}

/// Grid placement: a dragged screen snaps into line with the others (edge to edge with a gap, rows,
/// columns, matching edges) when it comes within `reach`; otherwise its centre lands on a `step` grid.
public enum LayoutSnap {
    /// Flat panels snap edge to edge (no gap), so neighbours form one continuous surface.
    public static let gap = 0.0, reach = 4.0, step = 1.0

    /// Yaw (degrees) from a screen's centre to the middle of its left/right edge, at its own pitch.
    public static func halfYaw(_ s: ScreenPlacement) -> Double {
        var c = s
        c.yaw = 0
        return SpaceGeometry.angles(of: c.surfacePoint(dx: s.widthDegrees / 2, dy: 0)).yaw
    }

    public static func wrapDegrees(_ a: Double) -> Double { wrap(a) }

    static func wrap(_ a: Double) -> Double {
        var x = a.truncatingRemainder(dividingBy: 360)
        if x > 180 { x -= 360 } else if x < -180 { x += 360 }
        return x
    }

    /// The screen moved to the nearest aligned spot. Two passes: an edge's yaw depends on the row's pitch.
    public static func snapMove(_ s: ScreenPlacement, others: [ScreenPlacement], aspect: (ScreenPlacement) -> Double) -> ScreenPlacement {
        let first = snapOnce(s, from: s, others: others, aspect: aspect)
        var probe = s
        probe.pitch = first.pitch
        var second = snapOnce(probe, from: s, others: others, aspect: aspect)
        second.pitch = first.pitch
        return second
    }

    static func snapOnce(_ s: ScreenPlacement, from original: ScreenPlacement, others: [ScreenPlacement], aspect: (ScreenPlacement) -> Double) -> ScreenPlacement {
        var out = s
        let hh = s.heightDegrees(aspect: aspect(s)) / 2
        let hs = halfYaw(s)
        // Horizontal: columns (centres, left or right edges in line) and edge to edge within a row.
        var bestX: (d: Double, v: Double)?
        for o in others {
            let ho = halfYaw(o), oh = o.heightDegrees(aspect: aspect(o)) / 2
            // Columns: centres, or left/right edges in line by the screens' own widths (rows differ in pitch).
            let dw = (s.widthDegrees - o.widthDegrees) / 2
            var c = [o.yaw, o.yaw - dw, o.yaw + dw]
            if abs(o.pitch - s.pitch) < hh + oh { c += [o.yaw + ho + gap + hs, o.yaw - ho - gap - hs] }
            for v in c {
                let d = abs(wrap(v - s.yaw))
                if d < reach, d < (bestX?.d ?? .infinity) { bestX = (d, v) }
            }
        }
        out.yaw = bestX?.v ?? (s.yaw / step).rounded() * step
        // Vertical: rows (centres, tops or bottoms in line) and stacked within a column.
        let hsNow = halfYaw(out)
        var bestY: (d: Double, v: Double)?
        for o in others {
            let ho = halfYaw(o), oh = o.heightDegrees(aspect: aspect(o)) / 2
            var c = [o.pitch, o.pitch + oh - hh, o.pitch - oh + hh]
            if abs(wrap(o.yaw - out.yaw)) < hsNow + ho { c += [o.pitch + oh + gap + hh, o.pitch - oh - gap - hh] }
            for v in c {
                let d = abs(v - original.pitch)
                if d < reach, d < (bestY?.d ?? .infinity) { bestY = (d, v) }
            }
        }
        out.pitch = max(-60, min(60, bestY?.v ?? (original.pitch / step).rounded() * step))
        return out
    }
}

// MARK: No overlaps

public extension LayoutSnap {
    /// Panels may touch (edge to edge) but never overlap by more than this (degrees).
    static let overlapTolerance = 0.5

    /// Whether two items cover the same part of the space (angular boxes; touching edges don't count).
    static func overlaps(_ a: ScreenPlacement, _ b: ScreenPlacement, aspect: (ScreenPlacement) -> Double) -> Bool {
        let dYaw = abs(wrap(a.yaw - b.yaw)), dPitch = abs(a.pitch - b.pitch)
        let ha = a.heightDegrees(aspect: aspect(a)) / 2, hb = b.heightDegrees(aspect: aspect(b)) / 2
        return dYaw < halfYaw(a) + halfYaw(b) - overlapTolerance && dPitch < ha + hb - overlapTolerance
    }

    static func isFree(_ s: ScreenPlacement, among others: [ScreenPlacement], aspect: (ScreenPlacement) -> Double) -> Bool {
        !others.contains { $0.id != s.id && overlaps(s, $0, aspect: aspect) }
    }

    /// `s` if it overlaps nothing, else the nearest spot that doesn't: edge to edge beside, above or below
    /// the others (corners included). Nil if nothing within reach is free.
    static func nearestFree(_ s: ScreenPlacement, among others: [ScreenPlacement], aspect: (ScreenPlacement) -> Double) -> ScreenPlacement? {
        let others = others.filter { $0.id != s.id }
        if isFree(s, among: others, aspect: aspect) { return s }
        let hh = s.heightDegrees(aspect: aspect(s)) / 2
        var pitches = [s.pitch]
        for o in others {
            let oh = o.heightDegrees(aspect: aspect(o)) / 2
            pitches += [o.pitch, o.pitch + oh + gap + hh, o.pitch - oh - gap - hh, o.pitch + oh - hh, o.pitch - oh + hh]
        }
        var best: (d: Double, p: ScreenPlacement)?
        for pitch in pitches where abs(pitch) <= 60 {
            var probe = s
            probe.pitch = pitch
            let hs = halfYaw(probe)
            var yaws = [s.yaw]
            for o in others {
                let ho = halfYaw(o), dw = (s.widthDegrees - o.widthDegrees) / 2
                yaws += [o.yaw, o.yaw + ho + gap + hs, o.yaw - ho - gap - hs, o.yaw - dw, o.yaw + dw]
            }
            for yaw in yaws {
                probe.yaw = yaw
                let d = hypot(wrap(yaw - s.yaw), pitch - s.pitch)
                if d < (best?.d ?? .infinity), isFree(probe, among: others, aspect: aspect) { best = (d, probe) }
            }
        }
        return best?.p
    }
}
