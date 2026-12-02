import AppKit
import ApplicationServices
import XrealSpacesCore

/// The window behind an AX element (private but long-standing; used by every window manager on macOS).
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

/// Puts app windows into the space. Every placed window lives on the one shared desk display, stacked at
/// its top-left corner at its own size; each is streamed on its own (windows covering it don't matter), and
/// the one the pointer goes onto is raised so clicks and typing reach it. Taking an item out, or stopping,
/// puts its window back on the Mac's screen.
@MainActor
final class WindowPlacer {
    private struct Pin { var pid: pid_t; var window: AXUIElement; var binding: WindowBinding; var windowID: CGWindowID }
    private var pins: [UUID: Pin] = [:]
    private var timer: Timer?
    /// The shared desk display.
    var desk: () -> CGDirectDisplayID? = { nil }
    /// After each sync (once a second): streams follow their windows' sizes.
    var afterSync: () -> Void = {}
    /// The window items: which window, and its size in points.
    var items: () -> [(item: UUID, binding: WindowBinding, size: CGSize)] = { [] }

    func start() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.sync() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() { timer?.invalidate(); timer = nil }

    /// Remembers which real window an item shows (picker or torn out) and moves it onto the desk.
    func pin(item: UUID, window w: PickerWindow) {
        guard let ax = Self.axWindow(pid: w.pid, windowID: w.windowID, title: w.binding.title) else {
            Log.info("windows", "couldn't reach \(w.binding.appName)'s window (Accessibility permission?)")
            return
        }
        pins[item] = Pin(pid: w.pid, window: ax, binding: w.binding, windowID: w.windowID)
        sync()
    }

    /// The window an item shows (for its stream).
    func windowID(of item: UUID) -> CGWindowID? {
        if pins[item] == nil { sync() }
        return pins[item]?.windowID
    }

    /// Where an item's window is (global points): the part of the desk the pointer works in for it. Cached
    /// (asked for on every mouse movement; macOS's window list is slow), refreshed by `sync` once a second.
    func frame(of item: UUID) -> CGRect? {
        if let f = frames[item] { return f }
        guard let id = pins[item]?.windowID, let f = Self.bounds(of: id) else { return nil }
        frames[item] = f
        return f
    }
    private var frames: [UUID: CGRect] = [:]

    /// The desk's area below its menu bar, where windows go.
    func deskArea() -> CGRect? {
        guard let d = desk() else { return nil }
        return Self.contentRect(display: d)
    }

    /// Brings an item's window to the front of the desk and its app to the front (it gets the keyboard).
    func raise(item: UUID) {
        guard let pin = pins[item] else { return }
        AXUIElementPerformAction(pin.window, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(pin.window, kAXMainAttribute as CFString, kCFBooleanTrue)
        NSRunningApplication(processIdentifier: pin.pid)?.activate()
    }

    /// Keeps every placed window on the desk at its size, side by side (never overlapping, so input sent to a
    /// point reaches the right window); finds windows again after a relaunch.
    func sync() {
        guard let area = deskArea(), area.width > 0 else { return }
        let entries = items().sorted { $0.item.uuidString < $1.item.uuidString }
        let spots = Self.tile(entries.map { CGSize(width: min($0.size.width, area.width), height: min($0.size.height, area.height)) }, in: area)
        for (entry, want) in zip(entries, spots) {
            if pins[entry.item] == nil, let found = Self.find(entry.binding) { pins[entry.item] = found }
            guard let pin = pins[entry.item] else { continue }
            guard let now = Self.frame(of: pin.window) else { pins[entry.item] = nil; frames[entry.item] = nil; continue }   // window gone
            if abs(now.minX - want.minX) > 2 || abs(now.minY - want.minY) > 2 || abs(now.width - want.width) > 2 || abs(now.height - want.height) > 2 {
                Self.setFrame(pin.window, want)
                frames[entry.item] = Self.frame(of: pin.window) ?? want
            } else {
                frames[entry.item] = now
            }
        }
        afterSync()
    }

    /// Puts an item's window back on `display` (centred, as large as fits) and forgets it.
    func release(item: UUID, to display: CGDirectDisplayID) {
        frames[item] = nil
        guard let pin = pins.removeValue(forKey: item) else { return }
        let d = CGDisplayBounds(display)
        let size = Self.frame(of: pin.window)?.size ?? CGSize(width: 1200, height: 800)
        let w = min(size.width, d.width - 120), h = min(size.height, d.height - 120)
        Self.setFrame(pin.window, CGRect(x: d.midX - w / 2, y: d.midY - h / 2, width: w, height: h))
        Log.info("windows", "\(pin.binding.appName) back on the Mac's screen")
    }

    func releaseAll(to display: CGDirectDisplayID) {
        for id in Array(pins.keys) { release(item: id, to: display) }
    }

    // MARK: Geometry

    /// Rows left to right, top to bottom, `gap` apart. What doesn't fit goes on top of the last spot (logged).
    static func tile(_ sizes: [CGSize], in area: CGRect, gap: CGFloat = 16) -> [CGRect] {
        var out: [CGRect] = []
        var x = area.minX, y = area.minY, rowH: CGFloat = 0
        for size in sizes {
            if x > area.minX, x + size.width > area.maxX { x = area.minX; y += rowH + gap; rowH = 0 }
            if y + size.height > area.maxY {
                Log.info("windows", "the desk is full; a window overlaps another")
                out.append(CGRect(origin: CGPoint(x: area.minX, y: area.minY), size: size))
                continue
            }
            out.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + gap
            rowH = max(rowH, size.height)
        }
        return out
    }

    /// A display's area below its own menu bar (global points); macOS keeps windows below it.
    static func contentRect(display: CGDirectDisplayID) -> CGRect {
        let b = CGDisplayBounds(display)
        guard b.width > 0, NSScreen.screensHaveSeparateSpaces else { return b }
        var top: CGFloat = 24
        if let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display
        }) {
            top = max(0, screen.frame.maxY - screen.visibleFrame.maxY)
        }
        return CGRect(x: b.minX, y: b.minY + top, width: b.width, height: b.height - top)
    }

    static func bounds(of id: CGWindowID) -> CGRect? {
        guard let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?.first,
              let bd = info[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: bd)
    }

    // MARK: Accessibility helpers

    static func frame(of w: AXUIElement) -> CGRect? {
        var p: CFTypeRef?, s: CFTypeRef?
        guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &p) == .success,
              AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &s) == .success else { return nil }
        var pos = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &pos)
        AXValueGetValue(s as! AXValue, .cgSize, &size)
        return CGRect(origin: pos, size: size)
    }

    static func setFrame(_ w: AXUIElement, _ r: CGRect) {
        var pos = r.origin, size = r.size
        // Position, size, position: some apps clamp the size to the display the window is still on.
        if let p = AXValueCreate(.cgPoint, &pos) { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, p) }
        if let s = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, s) }
        if let p = AXValueCreate(.cgPoint, &pos) { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, p) }
    }

    /// The app's AX window for a CGWindow (by window number, then frame, then title).
    static func axWindow(pid: pid_t, windowID: CGWindowID, title: String) -> AXUIElement? {
        let windows = axWindows(pid: pid)
        if let byID = windows.first(where: { axWindowID($0) == windowID }) { return byID }
        if let f = bounds(of: windowID), let byFrame = windows.first(where: { w in
            frame(of: w).map { abs($0.minX - f.minX) < 3 && abs($0.minY - f.minY) < 3 && abs($0.width - f.width) < 3 } ?? false
        }) { return byFrame }
        return windows.first { self.title(of: $0) == title }
    }

    private static func axWindows(pid: pid_t) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXWindowsAttribute as CFString, &value) == .success
        else { return [] }
        return value as? [AXUIElement] ?? []
    }

    private static func title(of w: AXUIElement) -> String? {
        var t: CFTypeRef?
        return AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &t) == .success ? t as? String : nil
    }

    static func axWindowID(_ w: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        return _AXUIElementGetWindow(w, &id) == .success && id != 0 ? id : nil
    }

    /// Finds a window again by app and title (after a relaunch).
    private static func find(_ b: WindowBinding) -> Pin? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: b.bundleID).first else { return nil }
        let windows = axWindows(pid: app.processIdentifier)
        guard let match = windows.first(where: { title(of: $0) == b.title }) ?? windows.first,
              let id = axWindowID(match) else { return nil }
        return Pin(pid: app.processIdentifier, window: match, binding: b, windowID: id)
    }

    /// The front-most ordinary app window at a point (global points), not ours.
    static func window(at point: CGPoint) -> PickerWindow? {
        let me = ProcessInfo.processInfo.processIdentifier
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for w in list {                                        // front to back
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t,
                  let bd = w[kCGWindowBounds as String] as? NSDictionary, let f = CGRect(dictionaryRepresentation: bd),
                  f.contains(point) else { continue }
            guard pid != me, let id = w[kCGWindowNumber as String] as? CGWindowID,
                  let app = NSRunningApplication(processIdentifier: pid), let bundle = app.bundleIdentifier else { return nil }
            let binding = WindowBinding(bundleID: bundle, appName: app.localizedName ?? (w[kCGWindowOwnerName as String] as? String ?? "App"),
                                        title: w[kCGWindowName as String] as? String ?? "")
            return PickerWindow(windowID: id, pid: pid, binding: binding, size: f.size)
        }
        return nil
    }

    /// Open windows worth offering (normal layer, not ours, not tiny, not already in the space).
    static func openWindows(excluding placed: Set<WindowBinding>) -> [PickerWindow] {
        let me = ProcessInfo.processInfo.processIdentifier
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap { w -> PickerWindow? in
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != me,
                  let id = w[kCGWindowNumber as String] as? CGWindowID,
                  let bd = w[kCGWindowBounds as String] as? NSDictionary, let f = CGRect(dictionaryRepresentation: bd),
                  f.width >= 300, f.height >= 200,
                  let app = NSRunningApplication(processIdentifier: pid), let bundle = app.bundleIdentifier else { return nil }
            let binding = WindowBinding(bundleID: bundle, appName: app.localizedName ?? (w[kCGWindowOwnerName as String] as? String ?? "App"),
                                        title: w[kCGWindowName as String] as? String ?? "")
            guard !placed.contains(binding) else { return nil }
            return PickerWindow(windowID: id, pid: pid, binding: binding, size: f.size)
        }
    }
}
