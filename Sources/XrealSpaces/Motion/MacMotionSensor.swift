import Foundation
import IOKit
import IOKit.hid
import QuartzCore
import XrealSpacesCore

/// Reads the MacBook's built-in accelerometer + gyroscope (Apple SPU, vendor HID usages 0xFF00:3 / 0xFF00:9).
/// No public API exists; the sensors are powered on by setting driver properties (works without root
/// on macOS 27.2) and read as raw HID reports: int32 LE x/y/z at byte offsets 6/10/14.
final class MacMotionSensor {
    private static let usageAccel = 3, usageGyro = 9

    var onUpdate: ((_ yaw: Double, _ rate: Double) -> Void)?
    private(set) var estimator = VehicleYawEstimator()
    private(set) var gyroRate = 0.0
    private(set) var isRunning = false

    private var manager: IOHIDManager?
    private var devices: [IOHIDDevice] = []
    private var buffers: [UnsafeMutablePointer<UInt8>] = []
    private var thread: Thread?
    private var runLoop: CFRunLoop?
    private var lastAccel: SIMD3<Double>?
    private var lastGyroTime: Double?
    private var rateCount = 0
    private var rateStart = 0.0
    private let lock = NSLock()

    var snapshot: (rate: Double, yaw: Double, yawRate: Double, calibrated: Bool) {
        lock.withLock { (gyroRate, estimator.yaw, estimator.yawRate, estimator.biasCalibrated) }
    }

    /// Returns false when the sensors are not present.
    @discardableResult
    func start() -> Bool {
        guard !isRunning else { return true }
        guard Self.setSensorsEnabled(true) > 0 else {
            Log.info("macimu", "no SPU accel/gyro found")
            return false
        }
        isRunning = true
        lock.withLock { estimator = VehicleYawEstimator(); lastAccel = nil; lastGyroTime = nil }
        let t = Thread { [weak self] in self?.runThread() }
        t.name = "mac-imu"
        t.qualityOfService = .userInteractive
        thread = t
        t.start()
        return true
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        if let rl = runLoop { CFRunLoopStop(rl) }
        Self.setSensorsEnabled(false)
    }

    private func runThread() {
        runLoop = CFRunLoopGetCurrent()
        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatchingMultiple(mgr, [
            [kIOHIDPrimaryUsagePageKey: 0xFF00, kIOHIDPrimaryUsageKey: Self.usageAccel],
            [kIOHIDPrimaryUsagePageKey: 0xFF00, kIOHIDPrimaryUsageKey: Self.usageGyro],
        ] as CFArray)
        IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        let r = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        manager = mgr
        let found = (IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice>) ?? []
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        for d in found {
            // The internal keyboard/trackpad also matches these usage pairs; only take the SPU sensors.
            guard let usage = IOHIDDeviceGetProperty(d, kIOHIDPrimaryUsageKey as CFString) as? Int,
                  let product = IOHIDDeviceGetProperty(d, kIOHIDProductKey as CFString) as? String,
                  (usage == Self.usageAccel && product == "accel") || (usage == Self.usageGyro && product == "gyro") else { continue }
            let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
            buffers.append(buf)
            devices.append(d)
            let callback: IOHIDReportCallback = usage == Self.usageAccel
                ? { ctx, _, _, _, _, report, len in Unmanaged<MacMotionSensor>.fromOpaque(ctx!).takeUnretainedValue().handle(report, len, gyro: false) }
                : { ctx, _, _, _, _, report, len in Unmanaged<MacMotionSensor>.fromOpaque(ctx!).takeUnretainedValue().handle(report, len, gyro: true) }
            IOHIDDeviceRegisterInputReportCallback(d, buf, 64, callback, ctx)
        }
        Log.info("macimu", String(format: "HID open 0x%08x, %d sensor devices", r, devices.count))
        while isRunning { CFRunLoopRunInMode(.defaultMode, 0.5, false) }
        IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        manager = nil
        devices.removeAll()
        buffers.forEach { $0.deallocate() }
        buffers.removeAll()
        runLoop = nil
        Log.info("macimu", "stopped")
    }

    private func handle(_ report: UnsafeMutablePointer<UInt8>, _ len: CFIndex, gyro: Bool) {
        guard len >= 18 else { return }
        func i32(_ o: Int) -> Int32 {
            Int32(bitPattern: UInt32(report[o]) | UInt32(report[o + 1]) << 8 | UInt32(report[o + 2]) << 16 | UInt32(report[o + 3]) << 24)
        }
        let raw = SIMD3(i32(6), i32(10), i32(14))
        let now = CACurrentMediaTime()
        if !gyro {
            lock.withLock { lastAccel = MacIMU.accel(raw: raw) }
            return
        }
        let (yaw, rate): (Double, Double) = lock.withLock {
            if let last = lastGyroTime, let a = lastAccel {
                estimator.update(gyro: MacIMU.gyro(raw: raw), accel: a, dt: now - last)
            }
            lastGyroTime = now
            rateCount += 1
            if now - rateStart >= 1 { gyroRate = Double(rateCount) / (now - rateStart); rateCount = 0; rateStart = now }
            return (estimator.yaw, estimator.yawRate)
        }
        onUpdate?(yaw, rate)
    }

    /// Powers the SPU accel + gyro on/off. Returns the number of sensors configured.
    @discardableResult
    static func setSensorsEnabled(_ on: Bool) -> Int {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleSPUHIDDriver"), &it) == KERN_SUCCESS else { return 0 }
        defer { IOObjectRelease(it) }
        var n = 0
        while case let s = IOIteratorNext(it), s != 0 {
            defer { IOObjectRelease(s) }
            let usage = IORegistryEntryCreateCFProperty(s, "PrimaryUsage" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int
            guard usage == usageAccel || usage == usageGyro else { continue }
            let v = on ? 1 : 0
            var ok = IORegistryEntrySetCFProperty(s, "SensorPropertyReportingState" as CFString, v as CFNumber) == KERN_SUCCESS
            ok = IORegistryEntrySetCFProperty(s, "SensorPropertyPowerState" as CFString, v as CFNumber) == KERN_SUCCESS && ok
            if on { ok = IORegistryEntrySetCFProperty(s, "ReportInterval" as CFString, 10000 as CFNumber) == KERN_SUCCESS && ok }
            if ok { n += 1 }
        }
        return n
    }
}
