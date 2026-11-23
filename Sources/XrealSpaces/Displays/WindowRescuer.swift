import AppKit
import ApplicationServices

/// While the glasses view covers the glasses' own display, any window that lands there is invisible.
/// This moves such windows onto a visible display (the MacBook screen). Uses the Accessibility API,
/// so it needs the Accessibility permission; without it, it only reports hidden windows.
final class WindowRescuer {
    private var timer: Timer?
    var hiddenDisplay: CGDirectDisplayID?
    var targetDisplay: CGDirectDisplayID?
    /// Called (main thread) with the names of apps whose windows are hidden but could not be moved.
    var onUnmovable: (([String]) -> Void)?
    private var prompted = false
    private(set) var rescued = 0

    func start() {
        guard timer == nil else { return }
        if !Self.isTrusted && !prompted {
            prompted = true
            requestPermission()          // ask up front so hidden windows can always be rescued
        }
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in self?.scan() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        scan()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    static var isTrusted: Bool { AXIsProcessTrusted() }

    func requestPermission() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    private func scan() {
        guard let hidden = hiddenDisplay, let target = targetDisplay,
              CGDisplayIsActive(target) != 0, CGDisplayIsInMirrorSet(target) == 0 else { return }
        let hiddenBounds = CGDisplayBounds(hidden)
        let me = ProcessInfo.processInfo.processIdentifier
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return }
        var stranded: [(pid: pid_t, app: String, frame: CGRect)] = []
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != me,
                  let bd = w[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bd),
                  frame.width > 40, frame.height > 40 else { continue }
            // Mostly on the hidden display → stranded.
            let overlap = frame.intersection(hiddenBounds)
            guard !overlap.isNull, overlap.width * overlap.height > 0.5 * frame.width * frame.height else { continue }
            stranded.append((pid, w[kCGWindowOwnerName as String] as? String ?? "?", frame))
        }
        guard !stranded.isEmpty else { return }
        guard Self.isTrusted else {
            if !prompted { prompted = true; requestPermission() }
            onUnmovable?(Array(Set(stranded.map(\.app))).sorted())
            return
        }
        let dest = CGDisplayBounds(target)
        for s in stranded { move(pid: s.pid, app: s.app, frame: s.frame, into: dest) }
    }

    private func move(pid: pid_t, app: String, frame: CGRect, into dest: CGRect) {
        let axApp = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return }
        for win in windows {
            var posRef: CFTypeRef?, sizeRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &posRef) == .success,
                  AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sizeRef) == .success else { continue }
            var pos = CGPoint.zero, size = CGSize.zero
            AXValueGetValue(posRef as! AXValue, .cgPoint, &pos)
            AXValueGetValue(sizeRef as! AXValue, .cgSize, &size)
            // Match the stranded window (AX and CGWindow both use top-left global coordinates).
            guard abs(pos.x - frame.minX) < 4, abs(pos.y - frame.minY) < 4 else { continue }
            // Centre it on the target display, shrinking if it is larger than the display.
            let w = min(size.width, dest.width - 80), h = min(size.height, dest.height - 80)
            var newPos = CGPoint(x: dest.midX - w / 2, y: dest.midY - h / 2)
            var newSize = CGSize(width: w, height: h)
            if let p = AXValueCreate(.cgPoint, &newPos) { AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, p) }
            if w < size.width || h < size.height, let sz = AXValueCreate(.cgSize, &newSize) {
                AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sz)
            }
            rescued += 1
            Log.info("windows", "moved \(app) window from the glasses display to the MacBook screen")
        }
    }
}
