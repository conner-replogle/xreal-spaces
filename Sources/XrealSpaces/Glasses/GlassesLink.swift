import AppKit
import CoreGraphics
import IOKit
import IOKit.usb

/// Finds the XREAL glasses on USB and their physical display.
enum GlassesLink {
    static let vendorID = 0x3318
    static let knownProducts: [Int: String] = [
        0x0435: "XREAL One Pro", 0x0436: "XREAL One Pro",
        0x0437: "XREAL One", 0x0438: "XREAL One",
        0x043D: "XREAL 1S", 0x043E: "XREAL 1S",
        0x0443: "XREAL One Pro+", 0x0444: "XREAL One Pro+",
    ]

    struct USBDevice { var productID: Int; var name: String }

    /// USB devices with the XREAL vendor ID.
    static func usbDevices() -> [USBDevice] {
        // Property matching on idVendor returns nothing on macOS 27, so enumerate and filter.
        guard let matching = IOServiceMatching("IOUSBHostDevice") else { return [] }
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iter) }
        var out: [USBDevice] = []
        while case let service = IOIteratorNext(iter), service != 0 {
            defer { IOObjectRelease(service) }
            let vid = (IORegistryEntryCreateCFProperty(service, kUSBVendorID as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int) ?? 0
            guard vid == vendorID else { continue }
            let pid = (IORegistryEntryCreateCFProperty(service, kUSBProductID as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int) ?? 0
            let name = (IORegistryEntryCreateCFProperty(service, "USB Product Name" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String)
                ?? knownProducts[pid] ?? String(format: "XREAL 0x%04X", pid)
            out.append(USBDevice(productID: pid, name: name))
        }
        return out
    }

    struct DisplayInfo {
        var id: CGDirectDisplayID
        var name: String
        var vendor: UInt32
        var model: UInt32
        var bounds: CGRect
        var pixelWidth: Int
        var pixelHeight: Int
        var refresh: Double
        var isBuiltin: Bool
        var mirrored: Bool
    }

    static func activeDisplays() -> [DisplayInfo] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        let names = Dictionary(NSScreen.screens.compactMap { s -> (CGDirectDisplayID, String)? in
            guard let n = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return (n.uint32Value, s.localizedName)
        }, uniquingKeysWith: { a, _ in a })
        return ids.map { id in
            let mode = CGDisplayCopyDisplayMode(id)
            return DisplayInfo(id: id, name: names[id] ?? "Display \(id)", vendor: CGDisplayVendorNumber(id), model: CGDisplayModelNumber(id),
                               bounds: CGDisplayBounds(id), pixelWidth: mode?.pixelWidth ?? 0, pixelHeight: mode?.pixelHeight ?? 0,
                               refresh: mode?.refreshRate ?? 0, isBuiltin: CGDisplayIsBuiltin(id) != 0,
                               mirrored: CGDisplayIsInMirrorSet(id) != 0)
        }
    }

    /// Best guess at the glasses' display: name mentions XREAL, else the only external non-virtual display.
    static func findGlassesDisplay(excluding virtualIDs: [CGDirectDisplayID]) -> DisplayInfo? {
        let candidates = activeDisplays().filter { !$0.isBuiltin && !virtualIDs.contains($0.id) && $0.vendor != 0x5853 }
        if let named = candidates.first(where: { $0.name.localizedCaseInsensitiveContains("xreal") || $0.name.localizedCaseInsensitiveContains("nreal") }) {
            return named
        }
        return candidates.count == 1 ? candidates[0] : nil
    }

    static func screen(for id: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id }
    }
}
