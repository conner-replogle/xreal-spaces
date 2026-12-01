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
    private(set) var specs: [Spec] = []

    var displayIDs: [CGDirectDisplayID] { displays.map(\.displayID) }

    /// The desk: one large display that holds every window placed in the space. Made once; adding,
    /// moving or removing windows never reconfigures the Mac's displays.
    private var desk: CGVirtualDisplay?
    static let deskSpec = Spec(pointsWide: 3200, pointsHigh: 2000, hiDPI: true, refreshRate: 60)
    var deskID: CGDirectDisplayID? { desk?.displayID }

    func ensureDesk(refreshRate: Double) {
        guard desk == nil else { return }
        var spec = Self.deskSpec
        spec.refreshRate = refreshRate
        desk = makeDisplay(index: 0, spec: spec, name: "XR Desk", shape: 0x0400)
    }

    func isOurs(_ id: CGDirectDisplayID) -> Bool { displayIDs.contains(id) || id == deskID }

    /// Makes the virtual displays match `wanted` (one spec per display, in order). Displays whose spec
    /// is unchanged are kept, so their capture streams are not disturbed (SCK bug FB17797423 on reconnects);
    /// from the first changed index on, displays are recreated.
    func ensure(specs wanted: [Spec]) {
        var keep = 0
        while keep < min(displays.count, wanted.count), specs[keep] == wanted[keep] { keep += 1 }
        while displays.count > keep { displays.removeLast(); specs.removeLast() }
        while displays.count < wanted.count {
            let index = displays.count
            guard let d = makeDisplay(index: index, spec: wanted[index]) else { break }
            displays.append(d)
            specs.append(wanted[index])
        }
    }

    func destroyAll() {
        desk = nil
        displays.removeAll()
        specs.removeAll()
    }

    private func makeDisplay(index: Int, spec: Spec, name: String? = nil, shape fixedShape: UInt32? = nil) -> CGVirtualDisplay? {
        let scale = spec.hiDPI ? 2 : 1
        let desc = CGVirtualDisplayDescriptor()
        desc.setDispatchQueue(DispatchQueue.main)
        desc.name = name ?? "XR Screen \(index + 1)"
        desc.maxPixelsWide = UInt32(spec.pointsWide * scale)
        desc.maxPixelsHigh = UInt32(spec.pointsHigh * scale)
        // ~27" 1920-point-wide panel density (0.31 mm per point) gives macOS a sensible default DPI.
        let mmPerPoint = 597.0 / 1920
        desc.sizeInMillimeters = CGSize(width: Double(spec.pointsWide) * mmPerPoint, height: Double(spec.pointsHigh) * mmPerPoint)
        desc.vendorID = Self.vendorID
        // Distinct IDs per shape so macOS keeps separate saved settings for portrait/ultrawide screens.
        let shape: UInt32 = fixedShape ?? (spec.pointsHigh > spec.pointsWide ? 0x0200 : (spec.pointsWide >= spec.pointsHigh * 3 ? 0x0300 : 0x0100))
        desc.productID = shape + UInt32(index)
        desc.serialNum = 0x5100 + shape + UInt32(index)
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
