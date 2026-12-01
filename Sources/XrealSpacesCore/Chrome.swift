import Foundation

/// The controls around each item in the arrange layer, visionOS style: a window bar (a pill) centred
/// below the item, a round close button left of it, and curved resize handles at the bottom corners.
/// Positions are in the item's own angular coordinates (degrees from its centre, x right, y up).
public enum Chrome {
    public enum Part: Equatable, Sendable { case bar, close, corner(Int) }   // corner: -1 left, +1 right

    public static let barGap = 1.1, barHeight = 0.8, closeSize = 1.2, closeGap = 0.7, cornerSize = 2.4, cornerOverlap = 0.9

    public static func barWidth(_ widthDegrees: Double) -> Double { min(12, max(5, widthDegrees * 0.24)) }

    /// Centre (dx, dy) and size (w, h) of a part for an item of half extents halfW × halfH.
    public static func frame(_ part: Part, halfW: Double, halfH: Double, widthDegrees: Double) -> (dx: Double, dy: Double, w: Double, h: Double) {
        let barY = -(halfH + barGap + barHeight / 2)
        let bw = barWidth(widthDegrees)
        switch part {
        case .bar: return (0, barY, bw, barHeight)
        case .close: return (-(bw / 2 + closeGap + closeSize / 2), barY, closeSize, closeSize)
        case .corner(let h):
            // The arc's centre is the item's corner; its square reaches outward and down.
            let c = cornerSize / 2 - cornerOverlap
            return (Double(h) * (halfW + c), -(halfH + c), cornerSize, cornerSize)
        }
    }

    /// The part at (dx, dy), if any (generous hit areas: half a degree around each part).
    public static func part(at p: (dx: Double, dy: Double), halfW: Double, halfH: Double, widthDegrees: Double) -> Part? {
        let pad = 0.5
        for part in [Part.close, .bar, .corner(-1), .corner(1)] {
            let f = frame(part, halfW: halfW, halfH: halfH, widthDegrees: widthDegrees)
            if abs(p.dx - f.dx) <= f.w / 2 + pad, abs(p.dy - f.dy) <= f.h / 2 + pad { return part }
        }
        return nil
    }
}
