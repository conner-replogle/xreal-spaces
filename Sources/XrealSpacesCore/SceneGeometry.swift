import Foundation
import simd

/// Vertex for flat-coloured overlays (handles, cursor, room grid).
public struct ColoredVertex: Sendable, Equatable {
    public var position: SIMD4<Float>
    public var color: SIMD4<Float>
    public init(_ p: SIMD3<Double>, _ c: SIMD4<Float>) {
        position = SIMD4(Float(p.x), Float(p.y), Float(p.z), 1)
        color = c
    }
}

extension ScreenPlacement {
    /// Point on (or around) the screen surface at angular offsets from its centre (degrees, x right, y up),
    /// in the anchored frame. Consistent with `project` and `mesh`.
    public func surfacePoint(dx: Double, dy: Double, push: Double = 0) -> SIMD3<Double> {
        let r = distance - push
        if surface == .lampshade {
            // dx, dy are lengths along the surface (as degrees at its radius) from the screen's centre.
            let R = distance
            let t = (pitch + dy) * .pi / 180 * R
            let rho = Lampshade.profile(t, radius: R).rho
            let theta = yaw * .pi / 180 + dx * .pi / 180 * R / rho
            return Lampshade.point(theta: theta, t: t, radius: R) * (r / R)
        }
        if isSpherical { return orientation.act(SpaceGeometry.ray(yaw: dx, pitch: dy)) * r }
        let ax = dx * .pi / 180, ay = dy * .pi / 180
        let cyl = SIMD3(r * sin(ax), r * tan(ay), -r * cos(ax))
        let flat = SIMD3(r * tan(ax), r * tan(ay), -r)
        return orientation.act(flat + (cyl - flat) * curvature)
    }
}

/// Builds overlay geometry as triangle lists (and line lists for the grid).
public enum OverlayGeometry {
    public static let handleColor = SIMD4<Float>(0.85, 0.88, 0.95, 0.55)
    public static let activeColor = SIMD4<Float>(0.35, 0.65, 1.0, 0.95)
    public static let cornerColor = SIMD4<Float>(0.85, 0.88, 0.95, 0.35)

    /// A quad patch spanning an angular rectangle on the screen surface, subdivided to follow curvature.
    static func patch(_ s: ScreenPlacement, x0: Double, x1: Double, y0: Double, y1: Double, color: SIMD4<Float>,
                      push: Double = 0.004, segments: Int = 8, into out: inout [ColoredVertex]) {
        for i in 0..<segments {
            let a = x0 + (x1 - x0) * Double(i) / Double(segments), b = x0 + (x1 - x0) * Double(i + 1) / Double(segments)
            let p00 = s.surfacePoint(dx: a, dy: y0, push: push), p10 = s.surfacePoint(dx: b, dy: y0, push: push)
            let p01 = s.surfacePoint(dx: a, dy: y1, push: push), p11 = s.surfacePoint(dx: b, dy: y1, push: push)
            out += [ColoredVertex(p00, color), ColoredVertex(p10, color), ColoredVertex(p11, color),
                    ColoredVertex(p00, color), ColoredVertex(p11, color), ColoredVertex(p01, color)]
        }
    }

    /// Handles for one screen: the move bar above it, corner brackets, and the hovered edge highlighted.
    public static func handles(for s: ScreenPlacement, aspect: Double, hover: SpaceHit, dragging: Bool) -> [ColoredVertex] {
        var out: [ColoredVertex] = []
        let halfW = s.widthDegrees / 2, halfH = s.heightDegrees(aspect: aspect) / 2
        let g = SpaceGeometry.self
        // Move bar.
        let moveActive = hover == .moveHandle(screen: s.id)
        let barW = halfW * g.barWidthFraction
        patch(s, x0: -barW, x1: barW, y0: halfH + g.barGap + 0.35, y1: halfH + g.barGap + g.barHeight - 0.35,
              color: moveActive ? activeColor : handleColor, into: &out)
        // Corner brackets (L shapes), 0.35° thick, 2.5° long, just outside the content.
        let t = 0.35, l = 2.5, o = 0.4
        for (sx, sy) in [(-1.0, -1.0), (1.0, -1.0), (-1.0, 1.0), (1.0, 1.0)] {
            let cx = sx * (halfW + o), cy = sy * (halfH + o)
            patch(s, x0: min(cx, cx - sx * l), x1: max(cx, cx - sx * l), y0: min(cy, cy + sy * t), y1: max(cy, cy + sy * t), color: cornerColor, segments: 2, into: &out)
            patch(s, x0: min(cx, cx + sx * t), x1: max(cx, cx + sx * t), y0: min(cy, cy - sy * l), y1: max(cy, cy - sy * l), color: cornerColor, segments: 1, into: &out)
        }
        // Hovered / dragged resize edge.
        if case .resizeHandle(let id, let h, let v) = hover, id == s.id {
            let c = dragging ? activeColor : SIMD4<Float>(activeColor.x, activeColor.y, activeColor.z, 0.75)
            if h != 0 {
                let x = Double(h) * (halfW + 0.6)
                patch(s, x0: x - 0.3, x1: x + 0.3, y0: -halfH, y1: halfH, color: c, segments: 1, into: &out)
            }
            if v != 0 {
                let y = Double(v) * (halfH + 0.6)
                patch(s, x0: -halfW, x1: halfW, y0: y - 0.3, y1: y + 0.3, color: c, into: &out)
            }
        }
        return out
    }

    /// A round pointer facing the viewer at the given direction and distance.
    public static func cursor(yaw: Double, pitch: Double, distance: Double, radiusDegrees: Double = 0.45) -> [ColoredVertex] {
        let d = SpaceGeometry.ray(yaw: yaw, pitch: pitch)
        let up0 = SIMD3<Double>(0, 1, 0)
        let right = simd_normalize(simd_cross(d, up0))
        let up = simd_cross(right, d)
        let center = d * distance
        var out: [ColoredVertex] = []
        func ring(_ r: Double, _ color: SIMD4<Float>) {
            let rr = distance * tan(r * .pi / 180)
            let n = 20
            for i in 0..<n {
                let a0 = Double(i) / Double(n) * 2 * .pi, a1 = Double(i + 1) / Double(n) * 2 * .pi
                out += [ColoredVertex(center, color),
                        ColoredVertex(center + (right * cos(a0) + up * sin(a0)) * rr, color),
                        ColoredVertex(center + (right * cos(a1) + up * sin(a1)) * rr, color)]
            }
        }
        ring(radiusDegrees * 1.35, SIMD4(0.15, 0.35, 0.8, 0.9))   // dark-blue rim (stays visible on light content)
        ring(radiusDegrees, SIMD4(1, 1, 1, 1))
        return out
    }

    /// World-locked reference grid (line list): meridians and parallels every 15°, at `radius` metres.
    public static func roomGrid(radius: Double = 4, color: SIMD4<Float> = SIMD4(0.32, 0.36, 0.42, 1)) -> [ColoredVertex] {
        var out: [ColoredVertex] = []
        func p(_ yaw: Double, _ pitch: Double) -> SIMD3<Double> { SpaceGeometry.ray(yaw: yaw, pitch: pitch) * radius }
        for yaw in stride(from: -180.0, to: 180, by: 15) {
            for pitch in stride(from: -75.0, to: 75, by: 5) { out += [ColoredVertex(p(yaw, pitch), color), ColoredVertex(p(yaw, pitch + 5), color)] }
        }
        for pitch in stride(from: -60.0, through: 60, by: 15) {
            let c = pitch == 0 ? SIMD4<Float>(0.45, 0.55, 0.7, 1) : color   // horizon brighter
            for yaw in stride(from: -180.0, to: 180, by: 5) { out += [ColoredVertex(p(yaw, pitch), c), ColoredVertex(p(yaw + 5, pitch), c)] }
        }
        return out
    }
}

extension OverlayGeometry {
    /// A world-locked reference sphere for judging stability and distortion: meridians and parallels every
    /// 10° (5° within ±20° of straight ahead), the horizon and straight-ahead meridian bright. Line list.
    public static func referenceSphere(radius: Double = 2.5) -> [ColoredVertex] {
        let minor = SIMD4<Float>(0.30, 0.34, 0.40, 1), major = SIMD4<Float>(0.55, 0.62, 0.72, 1)
        let horizon = SIMD4<Float>(0.35, 0.85, 0.55, 1), ahead = SIMD4<Float>(0.95, 0.75, 0.30, 1)
        var out: [ColoredVertex] = []
        func p(_ yaw: Double, _ pitch: Double) -> SIMD3<Double> { SpaceGeometry.ray(yaw: yaw, pitch: pitch) * radius }
        func color(_ v: Double, special: SIMD4<Float>) -> SIMD4<Float> {
            v == 0 ? special : (v.truncatingRemainder(dividingBy: 10) == 0 ? major : minor)
        }
        // Meridians (lines of constant yaw), 1° segments.
        for yaw in stride(from: -180.0, to: 180, by: 5) where yaw.truncatingRemainder(dividingBy: 10) == 0 || abs(yaw) <= 20 {
            let c = color(yaw, special: ahead)
            for pitch in stride(from: -80.0, to: 80, by: 1) { out += [ColoredVertex(p(yaw, pitch), c), ColoredVertex(p(yaw, pitch + 1), c)] }
        }
        // Parallels (lines of constant pitch).
        for pitch in stride(from: -80.0, through: 80, by: 5) where pitch.truncatingRemainder(dividingBy: 10) == 0 || abs(pitch) <= 20 {
            let c = color(pitch, special: horizon)
            for yaw in stride(from: -180.0, to: 180, by: 1) { out += [ColoredVertex(p(yaw, pitch), c), ColoredVertex(p(yaw + 1, pitch), c)] }
        }
        return out
    }

    /// The reference grid on the cylinder-and-cones surface: lines of azimuth every 10° and rings every 10°
    /// of arc (5° near straight ahead), the eye-level ring and straight-ahead line bright, band edges marked.
    public static func referenceLampshade(radius R: Double = 2.5) -> [ColoredVertex] {
        let minor = SIMD4<Float>(0.30, 0.34, 0.40, 1), major = SIMD4<Float>(0.55, 0.62, 0.72, 1)
        let horizon = SIMD4<Float>(0.35, 0.85, 0.55, 1), ahead = SIMD4<Float>(0.95, 0.75, 0.30, 1)
        let edge = SIMD4<Float>(0.75, 0.45, 0.85, 1)
        var out: [ColoredVertex] = []
        func p(_ yawDeg: Double, _ arcDeg: Double) -> SIMD3<Double> {
            Lampshade.point(theta: yawDeg * .pi / 180, t: arcDeg * .pi / 180 * R, radius: R)
        }
        for yaw in stride(from: -180.0, to: 180, by: 5) where yaw.truncatingRemainder(dividingBy: 10) == 0 || abs(yaw) <= 20 {
            let c = yaw == 0 ? ahead : (yaw.truncatingRemainder(dividingBy: 10) == 0 ? major : minor)
            for a in stride(from: -80.0, to: 80, by: 1) { out += [ColoredVertex(p(yaw, a), c), ColoredVertex(p(yaw, a + 1), c)] }
        }
        var rings = Array(stride(from: -80.0, through: 80, by: 5)).filter { $0.truncatingRemainder(dividingBy: 10) == 0 || abs($0) <= 20 }
        rings += [Lampshade.bandDegrees, -Lampshade.bandDegrees]
        for a in rings {
            let c = a == 0 ? horizon : (abs(a) == Lampshade.bandDegrees ? edge : (a.truncatingRemainder(dividingBy: 10) == 0 ? major : minor))
            for yaw in stride(from: -180.0, to: 180, by: 1) { out += [ColoredVertex(p(yaw, a), c), ColoredVertex(p(yaw + 1, a), c)] }
        }
        return out
    }

    /// Line list outlining the glasses' field of view from the head (for the overview camera).
    public static func viewFrustum(head: simd_quatd, horizontalFOV: Double = 46, verticalFOV: Double = 29,
                                   length: Double = 0.9, color: SIMD4<Float> = SIMD4(1, 0.75, 0.2, 1)) -> [ColoredVertex] {
        let h = tan(horizontalFOV / 2 * .pi / 180) * length, v = tan(verticalFOV / 2 * .pi / 180) * length
        let corners = [SIMD3(-h, -v, -length), SIMD3(h, -v, -length), SIMD3(h, v, -length), SIMD3(-h, v, -length)].map { head.act($0) }
        var out: [ColoredVertex] = []
        for c in corners { out += [ColoredVertex(.zero, color), ColoredVertex(c, color)] }
        for i in 0..<4 { out += [ColoredVertex(corners[i], color), ColoredVertex(corners[(i + 1) % 4], color)] }
        // A small "nose" marking up.
        let top = head.act(SIMD3(0, v * 1.35, -length))
        out += [ColoredVertex(corners[3], color), ColoredVertex(top, color), ColoredVertex(top, color), ColoredVertex(corners[2], color)]
        return out
    }
}

extension Projection {
    /// Right-handed look-at view matrix.
    public static func lookAt(eye: SIMD3<Double>, target: SIMD3<Double>, up: SIMD3<Double> = SIMD3(0, 1, 0)) -> simd_float4x4 {
        let f = simd_normalize(target - eye)
        let s = simd_normalize(simd_cross(f, up))
        let u = simd_cross(s, f)
        return simd_float4x4(columns: (
            SIMD4(Float(s.x), Float(u.x), Float(-f.x), 0),
            SIMD4(Float(s.y), Float(u.y), Float(-f.y), 0),
            SIMD4(Float(s.z), Float(u.z), Float(-f.z), 0),
            SIMD4(Float(-simd_dot(s, eye)), Float(-simd_dot(u, eye)), Float(simd_dot(f, eye)), 1)
        ))
    }
}
