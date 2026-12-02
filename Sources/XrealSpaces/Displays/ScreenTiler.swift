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

    // MARK: Remembering the layout

    /// A window on a screen: its app and title, which screen (virtual index) and which column there.
    struct Placed: Codable, Hashable { var bundleID: String; var appName: String; var title: String; var screen: Int; var column: Int }
    private static let key = "screenLayout"
    private var saved: [Placed] = {
        guard let d = UserDefaults.standard.data(forKey: ScreenTiler.key) else { return [] }
        return (try? JSONDecoder().decode([Placed].self, from: d)) ?? []
    }()
    /// After a start, windows are put back where they were (apps opening late too) until this time; nothing
    /// is saved meanwhile, so a fresh start can't overwrite the layout before it is back.
    private var restoreUntil = 0.0
    private var lastRunning: Set<String> = []

    func start() {
        restoreUntil = CACurrentMediaTime() + 20
        if !saved.isEmpty { Log.info("windows", "putting back \(saved.count) windows: " + saved.map { "\($0.appName) → \($0.screen < 4 ? $0.screen + 1 : $0.screen + 2)" }.joined(separator: ", ")) }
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
        var everywhere: [Win] = []
        for w in list {
            if (w[kCGWindowLayer as String] as? Int) == 0, let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != me,
               let id = w[kCGWindowNumber as String] as? CGWindowID,
               let bd = w[kCGWindowBounds as String] as? NSDictionary, let f = CGRect(dictionaryRepresentation: bd), f.width >= 120, f.height >= 80 {
                everywhere.append(Win(id: id, pid: pid, frame: f, title: w[kCGWindowName as String] as? String ?? ""))
            }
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
        // A remembered app that wasn't open just opened: put its windows back.
        let running = Set(saved.map(\.bundleID).filter { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty })
        if !running.subtracting(lastRunning).isEmpty, now >= restoreUntil { restoreUntil = now + 10 }
        lastRunning = running
        if now < restoreUntil {
            restore(everywhere, onScreen: onScreen, ids: ids)
        } else {
            remember(onScreen)
        }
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

    /// Saved windows not on their screen yet: moved there, into their column.
    private func restore(_ all: [Win], onScreen: [[Win]], ids: [CGDirectDisplayID]) {
        var pending = saved.filter { p in
            p.screen < ids.count && !onScreen[p.screen].contains { bundle($0.pid) == p.bundleID && $0.title == p.title }
        }
        guard !pending.isEmpty else { restoreUntil = 0; return }        // all back: start remembering
        var used = Set(onScreen.flatMap { $0 }.map(\.id))
        let placedHere = Set(onScreen.flatMap { $0 }.map(\.id))
        for p in pending {
            let mine = all.filter { !used.contains($0.id) && !placedHere.contains($0.id) && bundle($0.pid) == p.bundleID }
            // The same title, else the app's only window not placed elsewhere.
            guard let w = mine.first(where: { $0.title == p.title }) ?? (mine.count == 1 ? mine.first : nil),
                  let ax = WindowPlacer.axWindow(pid: w.pid, windowID: w.id, title: w.title) else { continue }
            used.insert(w.id)
            let area = WindowPlacer.contentRect(display: ids[p.screen])
            let columns = max(1, saved.filter { $0.screen == p.screen }.count)
            let colW = (area.width / CGFloat(columns)).rounded(.down)
            WindowPlacer.setFrame(ax, CGRect(x: area.minX + CGFloat(min(p.column, columns - 1)) * colW, y: area.minY, width: colW, height: area.height))
            Log.info("windows", "put \(p.appName) back on screen \(p.screen < 4 ? p.screen + 1 : p.screen + 2)")
        }
        pending.removeAll()
    }

    /// The layout as it is now, saved when it changes.
    private func remember(_ onScreen: [[Win]]) {
        var now: [Placed] = []
        for (i, ws) in onScreen.enumerated() {
            for (k, w) in ws.sorted(by: { $0.frame.minX < $1.frame.minX }).enumerated() {
                guard let b = bundle(w.pid) else { continue }
                now.append(Placed(bundleID: b, appName: NSRunningApplication(processIdentifier: w.pid)?.localizedName ?? b,
                                  title: w.title, screen: i, column: k))
            }
        }
        // Windows of apps that aren't open keep their place (they go back there when the app opens).
        now += saved.filter { p in NSRunningApplication.runningApplications(withBundleIdentifier: p.bundleID).isEmpty }
        guard Set(now) != Set(saved) else { return }
        saved = now
        if let d = try? JSONEncoder().encode(now) { UserDefaults.standard.set(d, forKey: Self.key) }
    }

    private func bundle(_ pid: pid_t) -> String? { NSRunningApplication(processIdentifier: pid)?.bundleIdentifier }

    private func close(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 2 && abs(a.minY - b.minY) <= 2 && abs(a.width - b.width) <= 2 && abs(a.height - b.height) <= 2
    }
}
