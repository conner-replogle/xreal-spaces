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
    /// Rows touch top to bottom; each row is shifted so that the pair of items closest in yaw between it and
    /// the row next to it (toward the anchor's row) sit exactly above one another: straight up or down from
    /// an item reaches the item above or below it in the space.
    public static func plan(_ items: [Item], anchorKey: Int, anchorOrigin: CGPoint = .zero) -> [Int: CGPoint] {
        guard items.contains(where: { $0.key == anchorKey }) else { return [:] }
        let rs = rows(items)
        let anchorRow = rs.firstIndex { $0.contains { $0.key == anchorKey } }!
        // Each row's displays touch left to right; x within the row first.
        var local: [[Double]] = rs.map { row in
            var x = 0.0
            return row.map { it in defer { x += it.size.width }; return x }
        }
        // Rows outward from the anchor's, each lined up with its already placed neighbour.
        var order: [(row: Int, ref: Int)] = []
        if anchorRow > 0 { for r in stride(from: anchorRow - 1, through: 0, by: -1) { order.append((r, r + 1)) } }
        for r in (anchorRow + 1)..<max(anchorRow + 1, rs.count) { order.append((r, r - 1)) }
        for (r, ref) in order {
            var best: (d: Double, shift: Double)?
            for (i, it) in rs[r].enumerated() {
                for (j, o) in rs[ref].enumerated() {
                    let d = abs(it.yaw - o.yaw)
                    let shift = (local[ref][j] + o.size.width / 2) - (local[r][i] + it.size.width / 2)
                    if d < (best?.d ?? .infinity) { best = (d, shift) }
                }
            }
            if let b = best { local[r] = local[r].map { $0 + b.shift } }
        }
        var origins: [Int: CGPoint] = [:]
        var y = 0.0
        for (r, row) in rs.enumerated() {
            let height = row.map(\.size.height).max() ?? 0
            for (i, it) in row.enumerated() {
                origins[it.key] = CGPoint(x: local[r][i], y: y + (height - it.size.height) / 2)
            }
            y += height
        }
        // Shift so the anchor sits at anchorOrigin.
        let a = origins[anchorKey]!
        let dx = anchorOrigin.x - a.x, dy = anchorOrigin.y - a.y
        return origins.mapValues { CGPoint(x: ($0.x + dx).rounded(), y: ($0.y + dy).rounded()) }
    }
}
