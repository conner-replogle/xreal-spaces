import AppKit
import ApplicationServices
import XrealSpacesCore

/// Keeps the screens around the Mac's tidy: the windows on each one fill it, side by side in equal columns
/// (the Mac's own screen is left alone: windows there are free). Says which screens
/// have windows, so empty ones aren't shown. Leaves windows alone while a mouse button is held (a window
/// being dragged lands when it is let go).
@MainActor
final class ScreenTiler {
    /// The virtual screens to keep tidy, and the Mac's screen (where extra windows go).
    var screens: () -> [CGDirectDisplayID] = { [] }
    var macScreen: () -> CGDirectDisplayID? = { nil }
    /// Which screens have windows, when that changes.
    var onOccupied: (Set<CGDirectDisplayID>) -> Void = { _ in }

    private var timer: Timer?
    private var occupied: Set<CGDirectDisplayID> = []
    private var reported = false
    private var order: [CGWindowID: Double] = [:]          // when each window arrived on its screen

    func start() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tidy() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() { timer?.invalidate(); timer = nil }

    private struct Win { var id: CGWindowID; var pid: pid_t; var frame: CGRect; var title: String }

    func tidy() {
        let ids = screens()
        guard !ids.isEmpty else { return }
        let bounds = ids.map { CGDisplayBounds($0) }
        var onScreen: [[Win]] = Array(repeating: [], count: ids.count)
        let me = ProcessInfo.processInfo.processIdentifier
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != me,
                  let id = w[kCGWindowNumber as String] as? CGWindowID,
                  let bd = w[kCGWindowBounds as String] as? NSDictionary, let f = CGRect(dictionaryRepresentation: bd),
                  f.width >= 120, f.height >= 80,
                  let i = bounds.firstIndex(where: { $0.contains(CGPoint(x: f.midX, y: f.midY)) }) else { continue }
            onScreen[i].append(Win(id: id, pid: pid, frame: f, title: w[kCGWindowName as String] as? String ?? ""))
        }
        let now = CACurrentMediaTime()
        for ws in onScreen { for w in ws where order[w.id] == nil { order[w.id] = now } }

        let nowOccupied = Set(ids.indices.filter { !onScreen[$0].isEmpty }.map { ids[$0] })
        if nowOccupied != occupied || !reported {
            occupied = nowOccupied
            reported = true
            onOccupied(nowOccupied)
            Log.info("windows", "screens with windows: \(ids.indices.filter { nowOccupied.contains(ids[$0]) }.map { "\($0 < 4 ? $0 + 1 : $0 + 2)" }.joined(separator: ", "))")
        }

        // Not while a button is held: a window being dragged is placed when it is let go.
        guard !CGEventSource.buttonState(.combinedSessionState, button: .left) else { return }
        for (i, ws) in onScreen.enumerated() where !ws.isEmpty {
            let area = WindowPlacer.contentRect(display: ids[i])
            // Side by side in equal columns, in the order they sit left to right.
            let keep = ws.sorted { ($0.frame.minX, order[$0.id] ?? 0) < ($1.frame.minX, order[$1.id] ?? 0) }
            let colW = (area.width / CGFloat(keep.count)).rounded(.down)
            let spots = keep.indices.map { k in
                CGRect(x: area.minX + CGFloat(k) * colW, y: area.minY,
                       width: k == keep.count - 1 ? area.width - CGFloat(k) * colW : colW, height: area.height)
            }
            for (w, spot) in zip(keep, spots) where !close(w.frame, spot) {
                guard let ax = WindowPlacer.axWindow(pid: w.pid, windowID: w.id, title: w.title) else { continue }
                WindowPlacer.setFrame(ax, spot)
            }
        }
        order = order.filter { id, _ in onScreen.contains { $0.contains { $0.id == id } } }
    }

    private func close(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 2 && abs(a.minY - b.minY) <= 2 && abs(a.width - b.width) <= 2 && abs(a.height - b.height) <= 2
    }
}
