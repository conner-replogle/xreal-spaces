import AppKit

// Only one instance: a second copy would fight over displays, the cursor and the glasses.
let me = ProcessInfo.processInfo.processIdentifier
let bundleID = Bundle.main.bundleIdentifier ?? "app.xrealspaces.XrealSpaces"
if NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).contains(where: { $0.processIdentifier != me }) {
    FileHandle.standardError.write(Data("XREAL Spaces is already running\n".utf8))
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let controller = MainActor.assumeIsolated { AppController() }
app.delegate = controller
app.run()
