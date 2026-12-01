import Foundation
import simd

/// What a screen in the space shows.
public enum ScreenSource: Codable, Hashable, Sendable {
    /// The Mac's own (built-in or main) display.
    case mainDisplay
    /// A virtual display created by the app, by index.
    case virtual(Int)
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

    public init(id: UUID = UUID(), source: ScreenSource, yaw: Double = 0, pitch: Double = 0, distance: Double = 1.5,
                widthDegrees: Double = 40, curvature: Double = 1, resolution: VirtualResolution? = nil) {
        self.id = id; self.source = source; self.yaw = yaw; self.pitch = pitch; self.distance = distance
        self.widthDegrees = widthDegrees; self.curvature = curvature; self.resolution = resolution
    }

    /// Rotation that takes the screen's local frame (centred straight ahead) to its place.
    public var orientation: simd_quatd {
        simd_quatd(angle: -yaw * .pi / 180, axis: SIMD3(0, 1, 0)) * simd_quatd(angle: pitch * .pi / 180, axis: SIMD3(1, 0, 0))
    }

    /// The surface the screen lies on, from `curvature`: 0 flat, 1 sphere, 2 cylinder with cones above and below.
    public var surface: ScreenSurface { curvature < 0.5 ? .flat : (curvature < 1.5 ? .sphere : .lampshade) }

    /// Curved screens (sphere or cylinder-and-cones) are laid on a surface around the viewer, spanning
    /// `widthDegrees` × `widthDegrees·aspect` (as angles at the surface's radius).
    public var isSpherical: Bool { curvature >= 0.5 }

    /// Vertical angle the screen spans for a content aspect (height / width).
    public func heightDegrees(aspect: Double) -> Double {
        if isSpherical { return widthDegrees * aspect }
        let w = distance * widthDegrees * .pi / 180          // arc length ≈ physical width
        return 2 * atan(w * aspect / 2 / distance) * 180 / .pi
    }

    /// Triangle-strip mesh (positions in the anchored frame, uv 0…1).
    public func mesh(aspect: Double, segments: Int = 48) -> [ScreenVertex] {
        if isSpherical { return gridMesh(aspect: aspect, columns: segments, rows: max(8, segments / 2)) }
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

    /// A curved screen as one triangle strip (rows joined by degenerate triangles).
    func gridMesh(aspect: Double, columns: Int, rows: Int) -> [ScreenVertex] {
        let w = widthDegrees, h = heightDegrees(aspect: aspect)
        func vertex(_ u: Double, _ v: Double) -> ScreenVertex {
            let p = surfacePoint(dx: (u - 0.5) * w, dy: (0.5 - v) * h)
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
        if surface == .lampshade {
            let r = simd_normalize(ray)
            let R = distance
            let t = Lampshade.arc(forElevation: asin(max(-1, min(1, r.y))), radius: R)
            let rho = Lampshade.profile(t, radius: R).rho
            var dTheta = atan2(r.x, -r.z) - yaw * .pi / 180
            while dTheta > .pi { dTheta -= 2 * .pi }
            while dTheta < -.pi { dTheta += 2 * .pi }
            let dx = dTheta * rho / R * 180 / .pi, dy = (t / R) * 180 / .pi - pitch
            guard abs(dx) < 170 else { return nil }
            let hw = widthDegrees / 2, hh = heightDegrees(aspect: aspect) / 2
            return (dx, dy, SIMD2((dx + hw) / (2 * hw), (hh - dy) / (2 * hh)))
        }
        guard d.z < -1e-6 else { return nil }                // behind the viewer relative to this screen
        if isSpherical {
            let dx = atan2(d.x, -d.z) * 180 / .pi, dy = asin(max(-1, min(1, d.y))) * 180 / .pi
            let hw = widthDegrees / 2, hh = heightDegrees(aspect: aspect) / 2
            return (dx, dy, SIMD2((dx + hw) / (2 * hw), (hh - dy) / (2 * hh)))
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
    /// On the grab bar above the screen (drag to move).
    case moveHandle(screen: UUID)
    /// On an edge or corner (drag to resize).
    case resizeHandle(screen: UUID, horizontal: Int, vertical: Int)   // -1 left/bottom, +1 right/top, 0 none

    public var screen: UUID? {
        switch self {
        case .none: return nil
        case .content(let s, _), .moveHandle(let s), .resizeHandle(let s, _, _): return s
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
            if p.dy > halfH + barGap, p.dy < halfH + barGap + barHeight, abs(p.dx) < halfW * barWidthFraction {
                move = .moveHandle(screen: s.id)
                continue
            }
            let m = handleMargin
            if abs(p.dx) <= halfW + m, abs(p.dy) <= halfH + m {
                let h = p.dx > halfW ? 1 : (p.dx < -halfW ? -1 : 0)
                let v = p.dy > halfH ? 1 : (p.dy < -halfH ? -1 : 0)
                let outside = hypot(max(0, abs(p.dx) - halfW), max(0, abs(p.dy) - halfH))
                if resize == nil || outside < resize!.1 {
                    resize = (.resizeHandle(screen: s.id, horizontal: h, vertical: v), outside)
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
    public static let gap = 2.0, reach = 4.0, step = 1.0

    /// Yaw (degrees) from a screen's centre to the middle of its left/right edge, at its own pitch.
    public static func halfYaw(_ s: ScreenPlacement) -> Double {
        var c = s
        c.yaw = 0
        return SpaceGeometry.angles(of: c.surfacePoint(dx: s.widthDegrees / 2, dy: 0)).yaw
    }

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


public enum ScreenSurface: Sendable, Equatable { case flat, sphere, lampshade }

/// The cylinder-and-cones surface ("lampshade"): a cylinder of radius R around the viewer for ±`band` (as
/// arc at R), continued above and below by cones leaning in toward the viewer by `coneTilt`. Both unroll
/// flat, so screens lie on it unstretched: vertical edges straight, text curved only around the viewer,
/// upper and lower rows tilted to face the eyes. Positions along it are arc lengths (here in degrees at R).
public enum Lampshade {
    public static let bandDegrees = 18.0
    public static let coneTiltDegrees = 30.0

    /// The surface's profile at arc length `t` (metres from eye level along the surface): radius from the
    /// vertical axis and height.
    public static func profile(_ t: Double, radius R: Double) -> (rho: Double, y: Double) {
        let h = R * bandDegrees * .pi / 180
        if abs(t) <= h { return (R, t) }
        let s = abs(t) - h, a = coneTiltDegrees * .pi / 180
        let rho = max(0.05 * R, R - s * sin(a)), y = h + s * cos(a)
        return (rho, t < 0 ? -y : y)
    }

    /// The arc length whose surface point is seen at `elevation` (rad) from the eyes (monotonic: bisection).
    public static func arc(forElevation e: Double, radius R: Double) -> Double {
        var lo = -3 * R, hi = 3 * R
        for _ in 0..<60 {
            let mid = (lo + hi) / 2
            let p = profile(mid, radius: R)
            if atan2(p.y, p.rho) < e { lo = mid } else { hi = mid }
        }
        return (lo + hi) / 2
    }

    /// A world point on the surface at azimuth `theta` (rad, + right) and arc length `t`.
    public static func point(theta: Double, t: Double, radius R: Double) -> SIMD3<Double> {
        let p = profile(t, radius: R)
        return SIMD3(p.rho * sin(theta), p.y, -p.rho * cos(theta))
    }
}
