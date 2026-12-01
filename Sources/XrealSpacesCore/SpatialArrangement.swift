import CoreGraphics
import Foundation

/// The Mac's display arrangement that mirrors the space, so moving the pointer off any edge lands on the
/// item in that direction (natively: macOS crosses between touching displays). Items are grouped into rows
/// by pitch (top row first) and ordered by yaw within a row; each row's displays touch side by side,
/// rows touch top to bottom, and every row is centred on the anchor item's column (the main display).
public enum SpatialArrangement {
    public struct Item: Equatable, Sendable {
        public var key: Int
        public var yaw: Double, pitch: Double, heightDegrees: Double
        /// The display's size in points.
        public var size: CGSize
        public init(key: Int, yaw: Double, pitch: Double, heightDegrees: Double, size: CGSize) {
            self.key = key; self.yaw = yaw; self.pitch = pitch; self.heightDegrees = heightDegrees; self.size = size
        }
    }

    /// Rows: items whose centres are within half the smaller height of each other share a row.
    public static func rows(_ items: [Item]) -> [[Item]] {
        var rows: [[Item]] = []
        for it in items.sorted(by: { $0.pitch > $1.pitch }) {
            if let i = rows.indices.last, let ref = rows[i].first,
               abs(ref.pitch - it.pitch) < min(ref.heightDegrees, it.heightDegrees) / 2 {
                rows[i].append(it)
            } else {
                rows.append([it])
            }
        }
        return rows.map { $0.sorted { $0.yaw < $1.yaw } }
    }

    /// Top-left origins (global CG points, y down) for every item, with the anchor's display at `anchorOrigin`.
    public static func plan(_ items: [Item], anchorKey: Int, anchorOrigin: CGPoint = .zero) -> [Int: CGPoint] {
        guard items.contains(where: { $0.key == anchorKey }) else { return [:] }
        let rs = rows(items)
        // Lay out in a scratch space: rows top to bottom, each row's displays left to right.
        var origins: [Int: CGPoint] = [:]
        var y = 0.0
        for row in rs {
            let height = row.map(\.size.height).max() ?? 0
            // Horizontal position: the item nearest straight ahead (yaw 0) in each row lines up with x = 0
            // (the anchor's column), so rows overlap and the pointer can cross up and down.
            let pivot = row.enumerated().min { abs($0.element.yaw) < abs($1.element.yaw) }!.offset
            var x = -row[..<pivot].reduce(0) { $0 + $1.size.width }
            // Centre the pivot item on the column.
            x -= row[pivot].size.width / 2
            for it in row {
                origins[it.key] = CGPoint(x: x, y: y + (height - it.size.height) / 2)
                x += it.size.width
            }
            y += height
        }
        // Shift so the anchor sits at anchorOrigin.
        let a = origins[anchorKey]!
        let dx = anchorOrigin.x - a.x, dy = anchorOrigin.y - a.y
        return origins.mapValues { CGPoint(x: ($0.x + dx).rounded(), y: ($0.y + dy).rounded()) }
    }
}
