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

    /// Vertical angle the screen spans for a content aspect (height / width).
    public func heightDegrees(aspect: Double) -> Double {
        let w = distance * widthDegrees * .pi / 180          // arc length ≈ physical width
        return 2 * atan(w * aspect / 2 / distance) * 180 / .pi
    }

    /// Triangle-strip mesh (positions in the anchored frame, uv 0…1).
    public func mesh(aspect: Double, segments: Int = 48) -> [ScreenVertex] {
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

    /// Where a view ray (unit vector from the eyes, anchored frame) meets the screen's surface:
    /// angular offsets from the screen centre in degrees (x right, y up) and texture coordinates.
    public func project(_ ray: SIMD3<Double>, aspect: Double) -> (dx: Double, dy: Double, uv: SIMD2<Double>)? {
        let d = orientation.inverse.act(simd_normalize(ray))
        guard d.z < -1e-6 else { return nil }                // behind the viewer relative to this screen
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
    public func apply(cursorYaw: Double, cursorPitch: Double, aspect: Double) -> ScreenPlacement {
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
            let w = max(Self.minWidth, min(Self.maxWidth, start.widthDegrees + dw))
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
