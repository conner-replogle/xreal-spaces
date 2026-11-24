import AppKit
import ApplicationServices

/// Gives keyboard focus to the window under a screen point (Accessibility API).
enum WindowFocus {
    static func focusWindow(at point: CGPoint) {
        guard AXIsProcessTrusted() else { return }
        let system = AXUIElementCreateSystemWide()
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &element) == .success, let el = element else { return }
        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        guard pid != ProcessInfo.processInfo.processIdentifier else { return }
        // Walk up to the window and raise it, then activate its app.
        var current: AXUIElement? = el
        while let c = current {
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(c, kAXRoleAttribute as CFString, &role)
            if (role as? String) == kAXWindowRole as String {
                AXUIElementPerformAction(c, kAXRaiseAction as CFString)
                AXUIElementSetAttributeValue(c, kAXMainAttribute as CFString, kCFBooleanTrue)
                break
            }
            var parent: CFTypeRef?
            guard AXUIElementCopyAttributeValue(c, kAXParentAttribute as CFString, &parent) == .success else { break }
            current = (parent as! AXUIElement)
        }
        NSRunningApplication(processIdentifier: pid)?.activate()
    }
}
