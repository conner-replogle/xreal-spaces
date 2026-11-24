import AppKit
import CoreGraphics

/// Keeps the desktop arrangement sane while rendering on the glasses:
/// MacBook → XR Screen 1 → XR Screen 2 left-to-right, glasses' physical display parked out of the way.
enum DisplayArranger {
    /// Desired origins in global CG coordinates (y down, main display at 0,0).
    static func plan(main: CGRect, virtualSizes: [CGSize], glassesSize: CGSize?) -> (virtual: [CGPoint], glasses: CGPoint?) {
        var x = main.maxX
        var virtual: [CGPoint] = []
        for size in virtualSizes {
            // Align vertical centres with the main display.
            virtual.append(CGPoint(x: x, y: main.midY - size.height / 2))
            x += size.width
        }
        let glasses = glassesSize.map { CGPoint(x: main.minX - $0.width, y: main.minY) }
        return (virtual, glasses)
    }

    /// Applies the arrangement for this session if it differs. Returns true if anything changed.
    @discardableResult
    static func arrange(virtualIDs: [CGDirectDisplayID], glassesID: CGDirectDisplayID?) -> Bool {
        let mainID = CGMainDisplayID()
        guard mainID != glassesID, !virtualIDs.contains(mainID) else { return false }
        let main = CGDisplayBounds(mainID)
        let sizes = virtualIDs.map { CGDisplayBounds($0).size }
        let p = plan(main: main, virtualSizes: sizes, glassesSize: glassesID.map { CGDisplayBounds($0).size })
        var moves: [(CGDirectDisplayID, CGPoint)] = zip(virtualIDs, p.virtual).map { ($0, $1) }
        if let g = glassesID, let o = p.glasses { moves.append((g, o)) }
        let needed = moves.filter { id, o in
            let b = CGDisplayBounds(id)
            return abs(b.minX - o.x.rounded()) > 1 || abs(b.minY - o.y.rounded()) > 1
        }
        guard !needed.isEmpty else { return false }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return false }
        for (id, o) in moves {
            CGConfigureDisplayOrigin(config, id, Int32(o.x.rounded()), Int32(o.y.rounded()))
        }
        let err = CGCompleteDisplayConfiguration(config, .forSession)
        Log.info("arrange", "arranged \(moves.map { "\($0.0)@\(Int($0.1.x)),\(Int($0.1.y))" }.joined(separator: " ")): \(err.rawValue)")
        return err == .success
    }
}

/// Stops the pointer from entering the glasses' physical display: there it would be drawn head-locked
/// on top of the 3D view. The cursor is pushed back to its last position outside.
final class CursorGuard {
    private var timer: Timer?
    private var lastGood: CGPoint?
    var blockedDisplay: CGDirectDisplayID?
    /// Paused while the pointer is deliberately in the space (on the glasses display).
    var paused = false
    /// Where to put the pointer if it is on the blocked display with no known-good position (e.g. the
    /// middle of the MacBook screen). Must be on a different, verified-safe display.
    var fallbackDisplay: CGDirectDisplayID?
    private(set) var pushes = 0

    func start() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1.0 / 240, repeats: true) { [weak self] _ in self?.check() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        lastGood = nil
    }

    private func check() {
        guard !paused, let id = blockedDisplay, let loc = CGEvent(source: nil)?.location else { return }   // global CG coords
        // Fail-safe: only ever block a display that is clearly separate. If it is the main display,
        // mirrored, or inactive, blocking it would trap the pointer, so do nothing.
        guard CGDisplayIsMain(id) == 0, CGDisplayIsInMirrorSet(id) == 0, CGDisplayIsActive(id) != 0 else {
            lastGood = nil
            return
        }
        let bounds = CGDisplayBounds(id)
        if bounds.contains(loc) {
            var target = lastGood
            if target == nil || bounds.contains(target!), let fb = fallbackDisplay, fb != id,
               CGDisplayIsActive(fb) != 0, CGDisplayIsInMirrorSet(fb) == 0 {
                let b = CGDisplayBounds(fb)
                target = CGPoint(x: b.midX, y: b.midY)
            }
            guard let target, !bounds.contains(target) else { return }
            CGWarpMouseCursorPosition(target)
            CGAssociateMouseAndMouseCursorPosition(1)   // also cancels the post-warp click suppression
            pushes += 1
            if pushes <= 5 || pushes % 100 == 0 {
                Log.info("cursor", String(format: "pointer was on the glasses display at (%.0f, %.0f); moved to (%.0f, %.0f) [%d]", loc.x, loc.y, target.x, target.y, pushes))
            }
        } else {
            lastGood = loc
        }
    }
}
