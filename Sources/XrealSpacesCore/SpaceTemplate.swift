import Foundation

/// An app window shown in the space, identified so it can be found again (also after a relaunch).
public struct WindowBinding: Codable, Hashable, Sendable {
    public var bundleID: String
    public var appName: String
    public var title: String
    public init(bundleID: String, appName: String, title: String) {
        self.bundleID = bundleID; self.appName = appName; self.title = title
    }
}

/// A template: named slots around the viewer that items drop into.
public struct SpaceTemplate: Codable, Equatable, Identifiable, Sendable {
    public struct Slot: Codable, Equatable, Sendable {
        /// Centre (degrees, yaw + right, pitch + up) and width (degrees); height follows 16:9.
        public var yaw: Double, pitch: Double, widthDegrees: Double
        public var heightDegrees: Double { widthDegrees * 9 / 16 }
        public init(yaw: Double, pitch: Double, widthDegrees: Double) {
            self.yaw = yaw; self.pitch = pitch; self.widthDegrees = widthDegrees
        }
    }

    public var id: String { name }
    public var name: String
    public var slots: [Slot]
    public init(name: String, slots: [Slot]) { self.name = name; self.slots = slots }

    public static let gap = 2.0

    /// `columns` × `rows` cells of `cell` degrees wide (16:9), 2° apart, centred straight ahead.
    public static func grid(name: String, columns: Int, rows: Int, cell: Double) -> SpaceTemplate {
        let h = cell * 9 / 16
        var slots: [Slot] = []
        for r in 0..<rows {
            for c in 0..<columns {
                let yaw = (Double(c) - Double(columns - 1) / 2) * (cell + gap)
                let pitch = (Double(rows - 1) / 2 - Double(r)) * (h + gap)
                slots.append(Slot(yaw: yaw, pitch: pitch, widthDegrees: cell))
            }
        }
        return SpaceTemplate(name: name, slots: slots)
    }

    /// Default: a 3×3 grid around straight ahead (the centre slot is slot 4).
    public static let grid3x3 = grid(name: "3×3 Grid", columns: 3, rows: 3, cell: 36)
    public static let row3 = grid(name: "Row of 3", columns: 3, rows: 1, cell: 40)
    public static let grid2x2 = grid(name: "2×2", columns: 2, rows: 2, cell: 38)
    /// One large screen straight ahead with a smaller one on each side.
    public static let focus = SpaceTemplate(name: "Focus", slots: [
        Slot(yaw: -45, pitch: 0, widthDegrees: 28),
        Slot(yaw: 0, pitch: 0, widthDegrees: 58),
        Slot(yaw: 45, pitch: 0, widthDegrees: 28),
    ])
    public static let builtIn: [SpaceTemplate] = [.grid3x3, .row3, .grid2x2, .focus]

    /// The slot whose area contains the direction (yaw, pitch), or the nearest centre within half a cell.
    public func slot(at yaw: Double, pitch: Double) -> Int? {
        var best: (i: Int, d: Double)?
        for (i, s) in slots.enumerated() {
            let dx = abs(yaw - s.yaw) / (s.widthDegrees / 2 + Self.gap / 2)
            let dy = abs(pitch - s.pitch) / (s.heightDegrees / 2 + Self.gap / 2)
            let d = max(dx, dy)
            if d <= 1, d < (best?.d ?? .infinity) { best = (i, d) }
        }
        return best?.i
    }

    /// An item placed into slot `i`: centred there, as wide as the slot, or narrower so a taller item
    /// (portrait) fits its height.
    public func place(_ item: ScreenPlacement, inSlot i: Int, aspect: Double) -> ScreenPlacement {
        guard slots.indices.contains(i) else { return item }
        let s = slots[i]
        var p = item
        p.yaw = s.yaw
        p.pitch = s.pitch
        p.widthDegrees = min(s.widthDegrees, s.heightDegrees / max(aspect, 0.05))
        p.slot = i
        return p
    }

    /// The first slot not used by `items`, nearest straight ahead.
    public func freeSlot(among items: [ScreenPlacement]) -> Int? {
        let used = Set(items.compactMap(\.slot))
        return slots.indices.filter { !used.contains($0) }
            .min { hypot(slots[$0].yaw, slots[$0].pitch) < hypot(slots[$1].yaw, slots[$1].pitch) }
    }
}
