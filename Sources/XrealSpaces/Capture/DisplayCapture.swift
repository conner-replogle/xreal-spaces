import AppKit
import CoreMedia
import CoreVideo
import Foundation
import Metal
import XrealSpacesCore
import ScreenCaptureKit

/// Streams one display with ScreenCaptureKit into zero-copy Metal textures.
final class DisplayCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    let displayID: CGDirectDisplayID
    /// Set for a window item: only that window is streamed (independent of what covers it on the desk).
    let item: UUID?
    private let windowID: (@MainActor () -> CGWindowID?)?
    private var streamedSize = CGSize.zero
    private var config: SCStreamConfiguration?
    private let device: MTLDevice
    private var textureCache: CVMetalTextureCache?
    private var stream: SCStream?
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var latest: CVMetalTexture?
    private var latestSize = CGSize.zero
    private(set) var frameCount = 0
    private(set) var isRunning = false
    /// start() was called (it may still be waiting for the display); failed = the stream stopped on an error.
    var started = false
    private(set) var failed = false

    /// Only ordinary app windows are captured (no desktop, menu bar or system overlays): the screens around
    /// the Mac's show nothing but windows.
    let windowsOnly: Bool
    private var scDisplay: SCDisplay?
    private var excluded: Set<CGWindowID> = []

    init(displayID: CGDirectDisplayID, device: MTLDevice, item: UUID? = nil, windowID: (@MainActor () -> CGWindowID?)? = nil,
         windowsOnly: Bool = false) {
        self.displayID = displayID
        self.windowsOnly = windowsOnly
        self.item = item
        self.windowID = windowID
        self.device = device
        self.queue = DispatchQueue(label: "capture.\(displayID)", qos: .userInteractive)
        super.init()
        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)
    }

    /// Latest frame. Callers must keep the returned `CVMetalTexture` alive until the GPU is done with it.
    func currentFrame() -> (CVMetalTexture, MTLTexture, Int)? {
        lock.lock(); defer { lock.unlock() }
        guard let t = latest, let mtl = CVMetalTextureGetTexture(t) else { return nil }
        return (t, mtl, frameCount)
    }

    var contentAspect: Double {
        lock.lock(); defer { lock.unlock() }
        if latestSize.width > 0 { return latestSize.height / latestSize.width }
        let b = CGDisplayBounds(displayID)
        return b.width > 0 ? b.height / b.width : 9.0 / 16
    }

    func start(fps: Double = 60) async throws {
        if let windowID { try await startWindow(fps: fps, windowID: windowID); return }
        // A freshly created virtual display can take a moment to appear in SCShareableContent.
        var scDisplay: SCDisplay?
        var ownApp: SCRunningApplication?
        for attempt in 0..<20 {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            scDisplay = content.displays.first { $0.displayID == displayID }
            ownApp = content.applications.first { $0.processID == ProcessInfo.processInfo.processIdentifier }
            if scDisplay != nil { break }
            if attempt == 0 { Log.info("capture", "waiting for display \(displayID) to appear in SCShareableContent") }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        guard let scDisplay else { throw NSError(domain: "DisplayCapture", code: 1, userInfo: [NSLocalizedDescriptionKey: "display \(displayID) not found"]) }

        let mode = CGDisplayCopyDisplayMode(displayID)
        let pixelW = mode?.pixelWidth ?? scDisplay.width
        let pixelH = mode?.pixelHeight ?? scDisplay.height

        let cfg = SCStreamConfiguration()
        cfg.width = pixelW
        cfg.height = pixelH

        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.colorSpaceName = CGColorSpace.sRGB
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        cfg.queueDepth = 3
        cfg.showsCursor = true
        cfg.capturesAudio = false

        // Leave out our own windows (the Virtual Glasses viewer, the glasses view) — otherwise capturing the
        // screen they sit on shows them inside themselves.
        self.scDisplay = scDisplay
        if windowsOnly {
            // The whole display minus the system's own windows (desktop, menu bar, Dock, Control Center…).
            // Naming the apps to include instead makes macOS badge every window as being shared.
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            let hidden = Self.systemWindows(content)
            excluded = Set(hidden.map { $0.windowID })
            let s = SCStream(filter: SCContentFilter(display: scDisplay, excludingWindows: hidden), configuration: cfg, delegate: self)
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try await s.startCapture()
            stream = s
            config = cfg
            rate = fps
            isRunning = true
            Log.info("capture", "started display \(displayID) at \(cfg.width)x\(cfg.height) (windows only)")
            return
        }
        let filter = ownApp.map { SCContentFilter(display: scDisplay, excludingApplications: [$0], exceptingWindows: []) }
            ?? SCContentFilter(display: scDisplay, excludingWindows: [])
        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
        config = cfg
        rate = fps
        isRunning = true
        Log.info("capture", "started display \(displayID) at \(cfg.width)x\(cfg.height)")
    }

    /// One window, at the desk's pixel density; it follows the window's size (`followSize`).
    private func startWindow(fps: Double, windowID: @MainActor () -> CGWindowID?) async throws {
        var scWindow: SCWindow?
        for attempt in 0..<20 {
            if let id = await MainActor.run(body: { windowID() }) {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                scWindow = content.windows.first { $0.windowID == id }
                if scWindow != nil { break }
            }
            if attempt == 0 { Log.info("capture", "waiting for the window of item \(item?.uuidString.prefix(8) ?? "?")") }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        guard let scWindow else { throw NSError(domain: "DisplayCapture", code: 2, userInfo: [NSLocalizedDescriptionKey: "window not found"]) }
        let cfg = SCStreamConfiguration()
        let size = scWindow.frame.size
        cfg.width = max(2, Int(size.width * 2)); cfg.height = max(2, Int(size.height * 2))
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.colorSpaceName = CGColorSpace.sRGB
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        cfg.queueDepth = 3
        cfg.showsCursor = true
        cfg.capturesAudio = false
        cfg.ignoreShadowsSingleWindow = true
        let s = SCStream(filter: SCContentFilter(desktopIndependentWindow: scWindow), configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
        config = cfg
        streamedSize = size
        isRunning = true
        Log.info("capture", "started window \(scWindow.windowID) (\(scWindow.owningApplication?.applicationName ?? "?")) at \(cfg.width)x\(cfg.height)")
    }

    /// Windows that aren't an ordinary app's: the desktop, the menu bar, the Dock, Control Center…, and ours.
    private static func systemWindows(_ content: SCShareableContent) -> [SCWindow] {
        let me = ProcessInfo.processInfo.processIdentifier
        return content.windows.filter { w in
            guard let app = w.owningApplication, app.processID != me else { return true }
            return NSRunningApplication(processIdentifier: app.processID)?.activationPolicy != .regular
        }
    }

    /// Windows-only screens: leaves out system windows that appeared since (new menu bar items and so on).
    func refreshApps() async {
        guard windowsOnly, let s = stream, let d = scDisplay,
              let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else { return }
        let hidden = Self.systemWindows(content)
        let ids = Set(hidden.map { $0.windowID })
        guard ids != excluded else { return }
        excluded = ids
        try? await s.updateContentFilter(SCContentFilter(display: d, excludingWindows: hidden))
    }

    /// Frames per second (lowered for screens out of view).
    private var rate = 0.0
    func setFrameRate(_ fps: Double) {
        guard let s = stream, let cfg = config, fps != rate else { return }
        rate = fps
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        s.updateConfiguration(cfg) { _ in }
    }

    /// The window was resized: stream it at its new size.
    func followSize(_ size: CGSize) {
        guard let s = stream, let cfg = config, size.width > 1, size.height > 1,
              abs(size.width - streamedSize.width) > 1 || abs(size.height - streamedSize.height) > 1 else { return }
        streamedSize = size
        cfg.width = Int(size.width * 2); cfg.height = Int(size.height * 2)
        s.updateConfiguration(cfg) { _ in }
    }

    func stop() async {
        guard let s = stream else { return }
        stream = nil
        isRunning = false
        try? await s.stopCapture()
        lock.withLock { latest = nil }
        Log.info("capture", "stopped display \(displayID)")
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: raw) == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let cache = textureCache else { return }
        let w = CVPixelBufferGetWidth(pixelBuffer), h = CVPixelBufferGetHeight(pixelBuffer)
        var tex: CVMetalTexture?
        let r = CVMetalTextureCacheCreateTextureFromImage(nil, cache, pixelBuffer, nil, .bgra8Unorm, w, h, 0, &tex)
        guard r == kCVReturnSuccess, let tex else { return }
        lock.lock()
        latest = tex
        latestSize = CGSize(width: w, height: h)
        frameCount += 1
        lock.unlock()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        isRunning = false
        failed = true
        Log.info("capture", "display \(displayID) stream stopped: \(error.localizedDescription)")
    }
}
