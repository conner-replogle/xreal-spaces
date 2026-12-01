import AppKit
import ApplicationServices
import XrealSpacesCore

/// Puts app windows into the space: each placed window has a virtual display of its own, and this moves
/// the window onto it and keeps it filling it (Accessibility API). Taking the item out, or stopping, puts
/// the window back on the Mac's screen.
@MainActor
final class WindowPlacer {
    private struct Pin { var pid: pid_t; var window: AXUIElement; var binding: WindowBinding }
    private var pins: [UUID: Pin] = [:]
    private var timer: Timer?
    /// Item → the display it should fill (refreshed by the app).
    var displays: () -> [(item: UUID, binding: WindowBinding, display: CGDirectDisplayID)] = { [] }

    func start() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.sync() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() { timer?.invalidate(); timer = nil }

    /// Remembers which real window an item shows (from the picker).
    func pin(item: UUID, window w: PickerWindow) {
        guard let ax = Self.axWindow(pid: w.pid, windowID: w.windowID, title: w.binding.title) else {
            Log.info("windows", "couldn't reach \(w.binding.appName)'s window (Accessibility permission?)")
            return
        }
        pins[item] = Pin(pid: w.pid, window: ax, binding: w.binding)
        sync()
    }

    /// Moves every placed window onto its display, filling it; finds windows again after a relaunch.
    func sync() {
        for entry in displays() {
            if pins[entry.item] == nil, let found = Self.find(entry.binding) { pins[entry.item] = found }
            guard let pin = pins[entry.item] else { continue }
            let want = Self.contentRect(display: entry.display)
            guard want.width > 0 else { continue }
            guard let now = Self.frame(of: pin.window) else { pins[entry.item] = nil; continue }   // window gone
            if abs(now.minX - want.minX) > 2 || abs(now.minY - want.minY) > 2 || abs(now.width - want.width) > 2 || abs(now.height - want.height) > 2 {
                Self.setFrame(pin.window, want)
            }
        }
    }

    /// Puts an item's window back on `display` (centred, as large as fits) and forgets it.
    func release(item: UUID, to display: CGDirectDisplayID) {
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

    // MARK: The window's area on its display

    /// Menu bar height when each display has its own (macOS keeps windows below it), before the display exists.
    static var estimatedTopInset: CGFloat { NSScreen.screensHaveSeparateSpaces ? 24 : 0 }

    /// The part of a window's display the window fills (global points): all of it below the display's own
    /// menu bar. Only this part is captured and shown, so the window appears on its own.
    static func contentRect(display: CGDirectDisplayID) -> CGRect {
        let b = CGDisplayBounds(display)
        guard b.width > 0 else { return b }
        var top = estimatedTopInset
        if top > 0, let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display
        }) {
            top = max(0, screen.frame.maxY - screen.visibleFrame.maxY)
        }
        return CGRect(x: b.minX, y: b.minY + top, width: b.width, height: b.height - top)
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
        // Size, position, size: some apps clamp the size to the display the window is still on.
        if let s = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, s) }
        if let p = AXValueCreate(.cgPoint, &pos) { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, p) }
        if let s = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, s) }
    }

    /// The app's AX window matching a CGWindow (by frame, then title).
    static func axWindow(pid: pid_t, windowID: CGWindowID, title: String) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return nil }
        let cgFrame: CGRect? = {
            guard let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]])?.first,
                  let bd = info[kCGWindowBounds as String] as? NSDictionary else { return nil }
            return CGRect(dictionaryRepresentation: bd)
        }()
        if let f = cgFrame, let byFrame = windows.first(where: { w in
            frame(of: w).map { abs($0.minX - f.minX) < 3 && abs($0.minY - f.minY) < 3 && abs($0.width - f.width) < 3 } ?? false
        }) { return byFrame }
        return windows.first { w in
            var t: CFTypeRef?
            return AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &t) == .success && (t as? String) == title
        }
    }

    /// Finds a window again by app and title (after a relaunch).
    private static func find(_ b: WindowBinding) -> Pin? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: b.bundleID).first else { return nil }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(ax, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return nil }
        let match = windows.first { w in
            var t: CFTypeRef?
            return AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &t) == .success && (t as? String) == b.title
        } ?? windows.first
        return match.map { Pin(pid: app.processIdentifier, window: $0, binding: b) }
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

    static func bounds(of id: CGWindowID) -> CGRect? {
        guard let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?.first,
              let bd = info[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: bd)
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
