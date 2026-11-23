import Foundation

/// One IMU report from the XREAL One-series TCP stream (169.254.2.1:52998).
/// Values are in the glasses' raw sensor frame (x right, y down, z forward per pocket-xr docs).
public struct ImuSample: Sendable, Equatable {
    /// Device timestamp, nanoseconds.
    public var timestampNs: UInt64
    /// Angular velocity, rad/s.
    public var gyro: SIMD3<Float>
    /// Specific force, m/s².
    public var accel: SIMD3<Float>
    public var temperatureC: Float

    public init(timestampNs: UInt64, gyro: SIMD3<Float>, accel: SIMD3<Float>, temperatureC: Float = 0) {
        self.timestampNs = timestampNs
        self.gyro = gyro
        self.accel = accel
        self.temperatureC = temperatureC
    }
}

/// Incremental parser for the One-series IMU byte stream.
///
/// Frame layout (Skarian/one-xr OneXrReportMessageParser.kt, rohitsangwan01/xreal_one_driver):
/// ```
/// header (6 B): [0x28 | 0x27] 0x36 | u32 BE body length (128)
/// body (LE):    0x00 u64 deviceId | 0x08 u64 timestamp ns | 0x18 u32 reportType (0x0B IMU, 0x04 mag)
///               0x1C gyro xyz f32 | 0x28 accel xyz f32 | 0x34 mag xyz f32 | 0x40 temp f32
/// ```
public struct ImuFrameParser: Sendable {
    public static let reportTypeImu: UInt32 = 0x0B
    public static let maxBodyLength = 4096

    private var buffer: [UInt8] = []
    public private(set) var skippedBytes = 0
    public private(set) var framesParsed = 0
    public private(set) var nonImuFrames = 0

    public init() {}

    public mutating func feed<C: Collection>(_ bytes: C) -> [ImuSample] where C.Element == UInt8 {
        buffer.append(contentsOf: bytes)
        var out: [ImuSample] = []
        var i = 0
        let n = buffer.count
        while n - i >= 6 {
            let b0 = buffer[i], b1 = buffer[i + 1]
            let len = Int(buffer[i + 2]) << 24 | Int(buffer[i + 3]) << 16 | Int(buffer[i + 4]) << 8 | Int(buffer[i + 5])
            guard (b0 == 0x28 || b0 == 0x27), b1 == 0x36, len >= 0x48, len <= Self.maxBodyLength else {
                i += 1
                skippedBytes += 1
                continue
            }
            guard n - i >= 6 + len else { break }
            let body = i + 6
            framesParsed += 1
            if readU32(body + 0x18) == Self.reportTypeImu {
                out.append(ImuSample(
                    timestampNs: readU64(body + 0x08),
                    gyro: SIMD3(readF32(body + 0x1C), readF32(body + 0x20), readF32(body + 0x24)),
                    accel: SIMD3(readF32(body + 0x28), readF32(body + 0x2C), readF32(body + 0x30)),
                    temperatureC: readF32(body + 0x40)
                ))
            } else {
                nonImuFrames += 1
            }
            i = body + len
        }
        if i > 0 { buffer.removeFirst(i) }
        return out
    }

    private func readU32(_ o: Int) -> UInt32 {
        UInt32(buffer[o]) | UInt32(buffer[o + 1]) << 8 | UInt32(buffer[o + 2]) << 16 | UInt32(buffer[o + 3]) << 24
    }

    private func readU64(_ o: Int) -> UInt64 {
        UInt64(readU32(o)) | UInt64(readU32(o + 4)) << 32
    }

    private func readF32(_ o: Int) -> Float { Float(bitPattern: readU32(o)) }
}

extension ImuFrameParser {
    /// Builds a wire frame; used by tests and the simulator.
    public static func encode(_ s: ImuSample, headerByte: UInt8 = 0x28, reportType: UInt32 = reportTypeImu) -> [UInt8] {
        var body = [UInt8](repeating: 0, count: 128)
        func put32(_ v: UInt32, _ o: Int) { for k in 0..<4 { body[o + k] = UInt8((v >> (8 * k)) & 0xFF) } }
        put32(UInt32(truncatingIfNeeded: s.timestampNs), 0x08)
        put32(UInt32(truncatingIfNeeded: s.timestampNs >> 32), 0x0C)
        put32(reportType, 0x18)
        for (k, v) in [s.gyro.x, s.gyro.y, s.gyro.z, s.accel.x, s.accel.y, s.accel.z].enumerated() {
            put32(v.bitPattern, 0x1C + 4 * k)
        }
        put32(s.temperatureC.bitPattern, 0x40)
        return [headerByte, 0x36, 0, 0, 0, 128] + body
    }
}
