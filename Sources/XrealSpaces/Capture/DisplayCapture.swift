import CoreMedia
import CoreVideo
import Foundation
import Metal
import XrealSpacesCore
import ScreenCaptureKit

/// Streams one display with ScreenCaptureKit into zero-copy Metal textures.
final class DisplayCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    let displayID: CGDirectDisplayID
    /// Set for a display that holds one app window: only that app is captured, cropped to the window's area
    /// (no wallpaper, no menu bar), so the window is shown on its own.
    let window: WindowBinding?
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

    init(displayID: CGDirectDisplayID, device: MTLDevice, window: WindowBinding? = nil) {
        self.displayID = displayID
        self.window = window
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
        var windowApp: SCRunningApplication?
        if let window {
            let bounds = CGDisplayBounds(displayID)
            let area = await MainActor.run { WindowPlacer.contentRect(display: displayID) }
            let scale = bounds.width > 0 ? Double(pixelW) / bounds.width : 2
            cfg.sourceRect = CGRect(x: area.minX - bounds.minX, y: area.minY - bounds.minY, width: area.width, height: area.height)
            cfg.width = Int((area.width * scale).rounded())
            cfg.height = Int((area.height * scale).rounded())
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            windowApp = content.applications.first { $0.bundleIdentifier == window.bundleID }
        }
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.colorSpaceName = CGColorSpace.sRGB
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        cfg.queueDepth = 3
        cfg.showsCursor = true
        cfg.capturesAudio = false

        // Leave out our own windows (the Virtual Glasses viewer, the glasses view) — otherwise capturing the
        // screen they sit on shows them inside themselves.
        let filter = windowApp.map { SCContentFilter(display: scDisplay, including: [$0], exceptingWindows: []) } ?? ownApp.map { SCContentFilter(display: scDisplay, excludingApplications: [$0], exceptingWindows: []) }
            ?? SCContentFilter(display: scDisplay, excludingWindows: [])
        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
        isRunning = true
        Log.info("capture", "started display \(displayID) at \(cfg.width)x\(cfg.height)" + (window.map { " (only \($0.appName)'s window)" } ?? ""))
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
