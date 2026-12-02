import CoreGraphics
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
        /// Centre (degrees, yaw + right, pitch + up) and size (as a flat 16:9 panel's `widthDegrees`).
        public var yaw: Double, pitch: Double, widthDegrees: Double
        /// The angle the slot's flat 16:9 panel spans across (what neighbours line up against).
        public var angularWidth: Double { widthDegrees }
        public var heightDegrees: Double { Template.flatHeight(widthDegrees, aspect: 9.0 / 16) }
        public init(yaw: Double, pitch: Double, widthDegrees: Double) {
            self.yaw = yaw; self.pitch = pitch; self.widthDegrees = widthDegrees
        }
    }

    public var id: String { name }
    public var name: String
    public var slots: [Slot]
    public init(name: String, slots: [Slot]) { self.name = name; self.slots = slots }

    /// Flat panels meet edge to edge: no gap.
    public static let gap = 0.0

    /// `columns` × `rows` flat 16:9 panels of `cell` degrees, edge to edge (each facing the viewer, so
    /// neighbours share an edge exactly), centred straight ahead.
    public static func grid(name: String, columns: Int, rows: Int, cell: Double) -> SpaceTemplate {
        let probe = Slot(yaw: 0, pitch: 0, widthDegrees: cell)
        let stepX = probe.angularWidth + gap, stepY = probe.heightDegrees + gap
        var slots: [Slot] = []
        for r in 0..<rows {
            for c in 0..<columns {
                let yaw = (Double(c) - Double(columns - 1) / 2) * stepX
                let pitch = (Double(rows - 1) / 2 - Double(r)) * stepY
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
    public static let focus: SpaceTemplate = {
        let big = Slot(yaw: 0, pitch: 0, widthDegrees: 58), side = Slot(yaw: 0, pitch: 0, widthDegrees: 30)
        let x = (big.angularWidth + side.angularWidth) / 2
        return SpaceTemplate(name: "Focus", slots: [
            Slot(yaw: -x, pitch: 0, widthDegrees: 30), big, Slot(yaw: x, pitch: 0, widthDegrees: 30),
        ])
    }()
    public static let builtIn: [SpaceTemplate] = [.grid3x3, .row3, .grid2x2, .focus]

    /// The slot whose area contains the direction (yaw, pitch), or the nearest centre within half a cell.
    public func slot(at yaw: Double, pitch: Double) -> Int? {
        var best: (i: Int, d: Double)?
        for (i, s) in slots.enumerated() {
            let dx = abs(yaw - s.yaw) / (s.angularWidth / 2 + Self.gap / 2)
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
        p.curvature = 0
        // As wide as the slot, or narrower so a portrait item fits the slot's height.
        var w = s.widthDegrees
        if Template.flatHeight(w, aspect: aspect) > s.heightDegrees + 1e-9 {
            w = Template.flatWidth(forHeight: s.heightDegrees, aspect: aspect)
        }
        p.widthDegrees = w
        p.slot = i
        return p
    }

    /// The first slot not used by `items`, nearest straight ahead; the eye-level row first (side by side
    /// before above or below).
    public func freeSlot(among items: [ScreenPlacement]) -> Int? {
        let used = Set(items.compactMap(\.slot))
        func cost(_ i: Int) -> Double { hypot(slots[i].yaw, slots[i].pitch * 3) }
        return slots.indices.filter { !used.contains($0) }.min { cost($0) < cost($1) }
    }

    /// Slots nothing in `items` covers (by where the items actually are, not their slot tags), nearest
    /// straight ahead first, eye-level row first. `ignoring` leaves one item out (the one being moved).
    public func openSlots(among items: [ScreenPlacement], aspect: (ScreenPlacement) -> Double, ignoring: UUID? = nil) -> [Int] {
        let others = items.filter { $0.id != ignoring }
        func cost(_ i: Int) -> Double { hypot(slots[i].yaw, slots[i].pitch * 3) }
        return slots.indices.filter { i in
            let s = slots[i]
            let probe = ScreenPlacement(source: .mainDisplay, yaw: s.yaw, pitch: s.pitch, widthDegrees: s.widthDegrees, curvature: 0)
            return LayoutSnap.isFree(probe, among: others, aspect: { $0.id == probe.id ? 9.0 / 16 : aspect($0) })
        }.sorted { cost($0) < cost($1) }
    }
}

/// Flat-panel geometry: a flat screen spanning `widthDegrees` across is 2R·tan(w/2) wide and aspect times
/// that tall, so it spans 2·atan(tan(w/2)·aspect) up.
public enum Template {
    public static func flatHeight(_ widthDegrees: Double, aspect: Double) -> Double {
        2 * atan(tan(widthDegrees / 2 * .pi / 180) * aspect) * 180 / .pi
    }
    public static func flatWidth(forHeight h: Double, aspect: Double) -> Double {
        2 * atan(tan(h / 2 * .pi / 180) / aspect) * 180 / .pi
    }
}

/// The fixed space: nine identical screens in a 3×3 grid around straight ahead, with the Mac's own screen
/// below the bottom-middle one (where the laptop is). The Mac's display arrangement is the same grid
/// (`GridArrangement`), so the ordinary Mac pointer crosses from screen to screen exactly as they sit in
/// the space. Windows are moved onto a screen; screens never move.
public enum NineGrid {
    public static let cell = VirtualResolution(width: 1920, height: 1080, hiDPI: false)   // 1:1 with what the glasses can show
    public static let name = "3×3 Screens"

    /// Screens 0…8 row by row from the top left (4 = straight ahead), then the Mac screen (`macSize` in points).
    public static func layout(macSize: CGSize, distance: Double = 1.5) -> SpaceLayoutPreset {
        let t = SpaceTemplate.grid3x3
        var screens = (0..<9).map { i in
            t.place(ScreenPlacement(source: .virtual(i), distance: distance, resolution: cell), inSlot: i, aspect: cell.aspect)
        }
        // The Mac screen: as wide as its points are next to a 1920-point screen, under the middle column.
        let slot = t.slots[7]
        let macAspect = macSize.width > 0 ? Double(macSize.height / macSize.width) : 10.0 / 16
        let width = 2 * atan(tan(slot.widthDegrees / 2 * .pi / 180) * Double(macSize.width) / Double(cell.width)) * 180 / .pi
        var mac = ScreenPlacement(source: .mainDisplay, distance: distance, widthDegrees: width, curvature: 0)
        mac.pitch = slot.pitch - slot.heightDegrees / 2 - Template.flatHeight(width, aspect: macAspect) / 2
        screens.append(mac)
        return SpaceLayoutPreset(name: name, screens: screens)
    }
}

/// The Mac's display arrangement for `NineGrid`: nine equal displays touching in a 3×3 grid, the Mac's own
/// display (the origin) centred under the bottom-middle one, and the glasses' own display parked under the
/// Mac's (the cursor guard keeps the pointer off it).
public enum GridArrangement {
    /// Top-left origins (global points, y down) for the nine cells (row by row) and the glasses' display.
    public static func origins(main: CGRect, cell: CGSize, glasses: CGSize?) -> (cells: [CGPoint], glasses: CGPoint?) {
        let left = (main.midX - cell.width / 2 - cell.width).rounded()
        let top = main.minY - 3 * cell.height
        var cells: [CGPoint] = []
        for r in 0..<3 { for c in 0..<3 { cells.append(CGPoint(x: left + CGFloat(c) * cell.width, y: top + CGFloat(r) * cell.height)) } }
        return (cells, glasses.map { _ in CGPoint(x: main.minX, y: main.maxY) })
    }
}
