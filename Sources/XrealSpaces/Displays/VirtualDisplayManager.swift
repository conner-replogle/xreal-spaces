import CoreGraphics
import CVirtualDisplay
import Foundation

/// Creates macOS virtual displays through the private CGVirtualDisplay SPI.
/// Displays exist as long as the `CGVirtualDisplay` objects are retained.
@MainActor
final class VirtualDisplayManager {
    struct Spec: Equatable {
        var pointsWide: Int
        var pointsHigh: Int
        var hiDPI: Bool
        var refreshRate: Double
    }

    static let vendorID: UInt32 = 0x5853   // arbitrary, distinguishes our displays
    private(set) var displays: [CGVirtualDisplay] = []
    private(set) var spec: Spec?

    var displayIDs: [CGDirectDisplayID] { displays.map(\.displayID) }

    func isOurs(_ id: CGDirectDisplayID) -> Bool { displayIDs.contains(id) }

    /// Creates `count` displays. Existing displays are kept when the spec matches, so streams
    /// on them are never disturbed (works around SCK bug FB17797423 on reconnects).
    func ensure(count: Int, spec: Spec) {
        if spec != self.spec {
            destroyAll()
            self.spec = spec
        }
        while displays.count > count { displays.removeLast() }
        while displays.count < count {
            let index = displays.count
            guard let d = makeDisplay(index: index, spec: spec) else { break }
            displays.append(d)
        }
    }

    func destroyAll() {
        displays.removeAll()
        spec = nil
    }

    private func makeDisplay(index: Int, spec: Spec) -> CGVirtualDisplay? {
        let scale = spec.hiDPI ? 2 : 1
        let desc = CGVirtualDisplayDescriptor()
        desc.setDispatchQueue(DispatchQueue.main)
        desc.name = "XR Screen \(index + 1)"
        desc.maxPixelsWide = UInt32(spec.pointsWide * scale)
        desc.maxPixelsHigh = UInt32(spec.pointsHigh * scale)
        // ~27" 16:9 physical size gives macOS a sensible default DPI.
        let mmWide = 597.0
        desc.sizeInMillimeters = CGSize(width: mmWide, height: mmWide * Double(spec.pointsHigh) / Double(spec.pointsWide))
        desc.vendorID = Self.vendorID
        desc.productID = 0x0100 + UInt32(index)
        desc.serialNum = 0x5100 + UInt32(index)
        desc.terminationHandler = { _, display in
            Log.info("vdisplay", "terminated display \(display?.displayID ?? 0)")
        }
        guard let display = CGVirtualDisplay(descriptor: desc) else {
            Log.info("vdisplay", "CGVirtualDisplay init failed for screen \(index + 1)")
            return nil
        }
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = spec.hiDPI ? 1 : 0
        // Pixel modes. With hiDPI, macOS exposes the half-size points mode as the HiDPI variant.
        var modes = [CGVirtualDisplayMode(width: UInt(spec.pointsWide * scale), height: UInt(spec.pointsHigh * scale), refreshRate: spec.refreshRate)]
        if spec.hiDPI {
            modes.append(CGVirtualDisplayMode(width: UInt(spec.pointsWide), height: UInt(spec.pointsHigh), refreshRate: spec.refreshRate))
        }
        settings.modes = modes
        if !display.apply(settings) {
            Log.info("vdisplay", "applySettings failed for screen \(index + 1)")
            return nil
        }
        Log.info("vdisplay", "created \(desc.name) id=\(display.displayID) \(spec.pointsWide)x\(spec.pointsHigh) hiDPI=\(spec.hiDPI)")
        let id = display.displayID
        // Mode list appears asynchronously; pick the HiDPI points mode once it does.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [spec] in
            Self.selectPreferredMode(displayID: id, spec: spec)
        }
        return display
    }

    static func selectPreferredMode(displayID: CGDirectDisplayID, spec: Spec, attempt: Int = 0) {
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        let modes = (CGDisplayCopyAllDisplayModes(displayID, opts) as? [CGDisplayMode]) ?? []
        let scale = spec.hiDPI ? 2 : 1
        if let current = CGDisplayCopyDisplayMode(displayID),
           current.width == spec.pointsWide, current.pixelWidth == spec.pointsWide * scale {
            Log.info("vdisplay", "display \(displayID) already at \(current.width)x\(current.height) (\(current.pixelWidth)px)")
            return
        }
        guard let mode = modes.first(where: { $0.width == spec.pointsWide && $0.height == spec.pointsHigh && $0.pixelWidth == spec.pointsWide * scale }) else {
            if attempt < 5 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { selectPreferredMode(displayID: displayID, spec: spec, attempt: attempt + 1) }
            } else {
                let list = modes.map { "\($0.width)x\($0.height)@\($0.pixelWidth)px" }.joined(separator: ", ")
                Log.info("vdisplay", "no matching mode for \(displayID); available: \(list)")
            }
            return
        }
        var config: CGDisplayConfigRef?
        CGBeginDisplayConfiguration(&config)
        CGConfigureDisplayWithDisplayMode(config, displayID, mode, nil)
        let err = CGCompleteDisplayConfiguration(config, .forSession)
        Log.info("vdisplay", "set display \(displayID) to \(mode.width)x\(mode.height) (\(mode.pixelWidth)px): \(err.rawValue)")
    }
}
