import Foundation
import simd

public struct ScreenVertex: Sendable, Equatable {
    public var position: SIMD4<Float>
    public var uv: SIMD2<Float>
}

/// Places N virtual screens on a cylinder around the viewer's head.
public struct ScreenLayout: Sendable, Equatable, Codable {
    /// Distance from the head to the screens, metres.
    public var radius: Double = 1.5
    /// Horizontal angle each screen spans, degrees.
    public var screenSpanDegrees: Double = 40
    /// Gap between neighbouring screens, degrees.
    public var gapDegrees: Double = 2
    /// 0 = flat screens, 1 = screens follow the cylinder exactly.
    public var curvature: Double = 1
    /// Vertical offset of the screen centres, degrees (positive = up).
    public var elevationDegrees: Double = 0
    /// Screen placed straight ahead; the others continue to its right. nil = centre the whole row.
    public var focusIndex: Int? = 0

    public init() {}

    /// Azimuth (radians, positive = to the right) of screen `index` out of `count`.
    public func centerAzimuth(index: Int, count: Int) -> Double {
        let step = (screenSpanDegrees + gapDegrees) * .pi / 180
        let anchor = focusIndex.map { Double(min(max($0, 0), count - 1)) } ?? Double(count - 1) / 2
        return (Double(index) - anchor) * step
    }

    /// Triangle-strip mesh for one screen. `aspect` = height / width of the screen content.
    public func mesh(index: Int, count: Int, aspect: Double, segments: Int = 48) -> [ScreenVertex] {
        let span = screenSpanDegrees * .pi / 180
        let center = centerAzimuth(index: index, count: count)
        let width = radius * span                       // arc length = physical width
        let height = width * aspect
        let elevation = elevationDegrees * .pi / 180
        let cy = radius * tan(elevation)
        // Centre point of a flat screen at the same distance.
        let flatCenter = SIMD3(radius * sin(center), cy, -radius * cos(center))
        let tangent = SIMD3(cos(center), 0, sin(center))
        var out: [ScreenVertex] = []
        out.reserveCapacity((segments + 1) * 2)
        for s in 0...segments {
            let u = Double(s) / Double(segments)
            let az = center + (u - 0.5) * span
            let curved = SIMD3(radius * sin(az), 0, -radius * cos(az))
            let flat = SIMD3(flatCenter.x, 0, flatCenter.z) + tangent * ((u - 0.5) * width)
            let p = flat + (curved - flat) * curvature
            for (v, y) in [(0.0, cy + height / 2), (1.0, cy - height / 2)] {
                out.append(ScreenVertex(position: SIMD4(Float(p.x), Float(y), Float(p.z), 1), uv: SIMD2(Float(u), Float(v))))
            }
        }
        return out
    }
}

public enum Projection {
    /// Right-handed perspective for Metal clip space (z in 0...1). `fovY` radians.
    public static func perspective(fovY: Double, aspect: Double, near: Double = 0.05, far: Double = 100) -> simd_float4x4 {
        let y = 1 / tan(fovY / 2)
        let x = y / aspect
        let z = far / (near - far)
        return simd_float4x4(columns: (
            SIMD4(Float(x), 0, 0, 0),
            SIMD4(0, Float(y), 0, 0),
            SIMD4(0, 0, Float(z), -1),
            SIMD4(0, 0, Float(z * near), 0)
        ))
    }

    /// Vertical FOV for a given diagonal FOV and aspect (width / height).
    public static func verticalFOV(diagonal: Double, aspect: Double) -> Double {
        let halfDiag = tan(diagonal / 2)
        let halfH = halfDiag / sqrt(1 + aspect * aspect)
        return 2 * atan(halfH)
    }

    /// View matrix for a head orientation (inverse rotation).
    public static func view(orientation: simd_quatd) -> simd_float4x4 {
        let q = orientation.inverse
        return simd_float4x4(simd_quatf(ix: Float(q.imag.x), iy: Float(q.imag.y), iz: Float(q.imag.z), r: Float(q.real)))
    }
}

/// Flat side-by-side layout in normalized device coordinates, for the glasses-anchored mode where the
/// glasses' chip does the 3D anchoring and the Mac only composes a 2D canvas.
public enum FlatLayout {
    /// Splits the canvas into equal slots and fits each screen (aspect = height / width) centred in its slot.
    /// `canvasAspect` = canvas width / height in pixels.
    /// `inset` = fraction of the canvas width kept free on each side (room to slide the picture).
    public static func sideBySide(aspects: [Double], canvasAspect: Double, inset: Double = 0) -> [[ScreenVertex]] {
        let usable = max(0.05, 1 - 2 * inset)
        let meshes = sideBySideFull(aspects: aspects, canvasAspect: canvasAspect * usable)
        return meshes.map { $0.map { v in
            var v = v
            v.position.x *= Float(usable)
            return v
        } }
    }

    private static func sideBySideFull(aspects: [Double], canvasAspect: Double) -> [[ScreenVertex]] {
        let n = Double(max(aspects.count, 1))
        return aspects.enumerated().map { i, a in
            let slotW = canvasAspect / n          // slot width in units of canvas height
            var w = slotW, h = slotW * a
            if h > 1 { h = 1; w = 1 / a }
            // Convert to NDC: x spans 2 over canvasAspect units, y spans 2 over 1 unit.
            let cx = -1 + (Double(i) + 0.5) * 2 / n
            let hw = w / canvasAspect, hh = h
            let x0 = Float(cx - hw), x1 = Float(cx + hw), y0 = Float(-hh), y1 = Float(hh)
            return [
                ScreenVertex(position: SIMD4(x0, y1, 0.5, 1), uv: SIMD2(0, 0)),
                ScreenVertex(position: SIMD4(x0, y0, 0.5, 1), uv: SIMD2(0, 1)),
                ScreenVertex(position: SIMD4(x1, y1, 0.5, 1), uv: SIMD2(1, 0)),
                ScreenVertex(position: SIMD4(x1, y0, 0.5, 1), uv: SIMD2(1, 1)),
            ]
        }
    }
}
