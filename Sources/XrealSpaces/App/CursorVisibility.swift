import AppKit
import CoreGraphics

/// Hides the system cursor even though XREAL Spaces is not the frontmost app.
///
/// macOS ignores `NSCursor.hide()` / `CGDisplayHideCursor` from background apps unless the connection has
/// the (private, widely used) "SetsCursorInBackground" property. The hide count is tracked so the cursor
/// is always restored.
enum CursorVisibility {
    private typealias DefaultConnection = @convention(c) () -> Int32
    private typealias SetProperty = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
    nonisolated(unsafe) private static var hidden = false
    nonisolated(unsafe) private static var enabledBackground = false

    private static func allowBackgroundCursorChanges() {
        guard !enabledBackground else { return }
        enabledBackground = true
        guard let h = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY),
              let c = dlsym(h, "_CGSDefaultConnection"), let p = dlsym(h, "CGSSetConnectionProperty") else {
            Log.info("pointer", "background cursor control unavailable")
            return
        }
        let conn = unsafeBitCast(c, to: DefaultConnection.self)()
        let r = unsafeBitCast(p, to: SetProperty.self)(conn, conn, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
        Log.info("pointer", "background cursor control: \(r == 0 ? "on" : "failed (\(r))")")
    }

    static func hide() {
        guard !hidden else { return }
        allowBackgroundCursorChanges()
        CGDisplayHideCursor(CGMainDisplayID())
        hidden = true
    }

    static func show() {
        guard hidden else { return }
        CGDisplayShowCursor(CGMainDisplayID())
        hidden = false
    }
}
