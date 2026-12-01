import Foundation
import simd

/// The glasses' host render ("late warp", LSR): we draw every screen from our head pose, stamp each frame
/// with the pose it was drawn for, and stream our head poses to the glasses. Just before each 32-line strip
/// lights up, the X1 chip turns it from the frame's pose to the newest head pose. Our render latency and
/// prediction errors drop out, and screens can be anywhere (no single canvas, no recentering).
///
/// Formats from pablo-collantes/xreal-spatial-desk (`tools/linux/desk/hostrender.c`, read from firmware
/// 2.1.0 and proven on an XREAL 1S); the encoders here are checked byte for byte against that code.
///
/// Axes: OpenGL camera (x right, y up, looking down −z), head → world, quaternions as x y z w — the same
/// convention as `HeadTracker`'s orientation.
public enum HostRender {
    // Control port messages
    public static let heartbeatCommand: UInt16 = 0x2710
    public static let sceneModeCommand: UInt16 = 0x2829      // {1: 1} host render on; empty set = off
    public static let netLogCommand: UInt16 = 0x2828
    public static let deviceMessage: UInt16 = 0x2AF8
    public static let getConfigCommand: UInt16 = 0x271F

    static let perceptionCategory: UInt64 = 0x10
    static let renderingCategory: UInt64 = 32
    static let remoteTracker = "nr_perception_head_tracking_remote"
    /// The remote tracker's 3DoF consumer: poses in ns on the glasses' IMU clock.
    static let definition3DoF: UInt64 = 1
    /// Any value; the record's and the poses' GUIDs must match. (Same as the reference, for byte checks.)
    static let guidHigh: UInt64 = 0x5844_4553_0000_0001
    static let magic: UInt32 = 0x5AF4_8B7B
    static let magicLow: UInt32 = 0xB2DC_F8E6
    static let warpFull: UInt64 = 2
    static let planeMetres: Float = 1.6
    public static let recordRows = 2
    static let pixelsPerByte = 9
    static let framing = 4

    /// Half-angle tangent of this 1S's displays (960 / fx of its factory calibration, 42.2° wide), used
    /// until the glasses' own calibration is read.
    public static let defaultTanX = 0.3855

    // MARK: Protobuf (proto3: zero values left out, as the glasses' parser expects)

    struct Proto {
        var b: [UInt8] = []
        mutating func raw(_ v: UInt64) {
            var v = v
            while v & ~0x7F != 0 { b.append(UInt8(v & 0x7F) | 0x80); v >>= 7 }
            b.append(UInt8(v))
        }
        mutating func varint(_ field: Int, _ v: UInt64) {
            guard v != 0 else { return }
            raw(UInt64(field) << 3); raw(v)
        }
        mutating func float(_ field: Int, _ v: Float) {
            guard v.bitPattern != 0 else { return }
            raw(UInt64(field) << 3 | 5)
            withUnsafeBytes(of: v.bitPattern.littleEndian) { b += $0 }
        }
        mutating func message(_ field: Int, _ m: Proto) {
            raw(UInt64(field) << 3 | 2); raw(UInt64(m.b.count)); b += m.b
        }
        static func rotation(_ q: SIMD4<Float>) -> Proto {
            var p = Proto()
            p.float(1, q.x); p.float(2, q.y); p.float(3, q.z); p.float(4, q.w)
            return p
        }
    }

    /// x y z w floats of a head → world orientation.
    public static func xyzw(_ q: simd_quatd) -> SIMD4<Float> {
        SIMD4(Float(q.imag.x), Float(q.imag.y), Float(q.imag.z), Float(q.real))
    }

    // MARK: Poses for the glasses' remote tracker

    /// Device message 0x2AF8 carrying one head pose (head → world, x y z w) at `timestampNs` on the glasses'
    /// IMU clock: control framing `u16 BE command | u32 BE length | body` (no transaction id), a 32-byte
    /// little-endian header (category, description length at 16, message length at 28), the description,
    /// then `PerceptionMsg {1: GUID, 3: definition, 4: DevicePose {1: {1: position, 2: rotation}, 2: time}}`.
    public static func poseMessage(_ q: SIMD4<Float>, timestampNs: UInt64) -> [UInt8] {
        var transform = Proto(), pose = Proto(), guid = Proto(), msg = Proto()
        transform.message(1, Proto()); transform.message(2, Proto.rotation(q))
        pose.message(1, transform); pose.varint(2, timestampNs)
        guid.varint(1, guidHigh); guid.varint(2, definition3DoF)
        msg.message(1, guid); msg.varint(3, definition3DoF); msg.message(4, pose)
        let desc = Array(remoteTracker.utf8)
        var header = [UInt8](repeating: 0, count: 32)
        put(perceptionCategory, into: &header, at: 0)
        put32(UInt32(desc.count), into: &header, at: 16)
        put32(UInt32(msg.b.count), into: &header, at: 28)
        return deviceFrame(header + desc + msg.b)
    }

    /// Glasses mode LSR: render message 205 `{3: 2}` inside a device message of category 32. No reply comes.
    /// (The 1S is in LSR already; XREAL's software sends it anyway.)
    public static func lateWarpMessage() -> [UInt8] {
        let inner: [UInt8] = [0x00, 205, 0, 0, 0, 2, 0x18, 2]      // >HI 205, 2, then {3: 2}
        var header = [UInt8](repeating: 0, count: 32)
        put(renderingCategory, into: &header, at: 0)
        put32(UInt32(inner.count), into: &header, at: 28)
        return deviceFrame(header + inner)
    }

    /// Heartbeat 0x2710 (every 50 ms on the connection that holds host render): 33 bytes, 1 then our clock (ns).
    public static func heartbeat(hostNs: UInt64) -> [UInt8] {
        var body = [UInt8](repeating: 0, count: 33)
        body[0] = 1
        put(hostNs, into: &body, at: 1)
        return [UInt8(heartbeatCommand >> 8), UInt8(heartbeatCommand & 0xFF)] + be32(UInt32(body.count)) + body
    }

    static func deviceFrame(_ payload: [UInt8]) -> [UInt8] {
        [UInt8(deviceMessage >> 8), UInt8(deviceMessage & 0xFF)] + be32(UInt32(payload.count)) + payload
    }
    static func be32(_ v: UInt32) -> [UInt8] { withUnsafeBytes(of: v.bigEndian, Array.init) }
    static func put(_ v: UInt64, into a: inout [UInt8], at i: Int) {
        withUnsafeBytes(of: v.littleEndian) { for k in 0..<8 { a[i + k] = $0[k] } }
    }
    static func put32(_ v: UInt32, into a: inout [UInt8], at i: Int) {
        withUnsafeBytes(of: v.littleEndian) { for k in 0..<4 { a[i + k] = $0[k] } }
    }

    // MARK: The record in every frame

    /// `FrameEmbeddedInfo` for one picture for both eyes: the pose it was drawn from, signed half-angle
    /// tangents (left < 0 < right, bottom < 0 < top) for the whole picture, a plane 1.6 m ahead, full late
    /// warp. `named`: the GUID that points the glasses at our pose stream; without it the record says "no
    /// turn" and `q` must be identity.
    /// `planeDistance`: the warp's stable plane, metres ahead (XREAL's own SDK sends 100 km: rotation only).
    public static func payload(_ q: SIMD4<Float>, tanX: Float, tanY: Float, poseNs: UInt64, frame: UInt64, named: Bool,
                               planeDistance: Float = 1.6) -> [UInt8] {
        var pose = Proto(), fov = Proto(), point = Proto(), normal = Proto(), eye = Proto(), body = Proto()
        pose.message(1, Proto()); pose.message(2, Proto.rotation(q))
        fov.float(1, -tanX); fov.float(2, tanX); fov.float(3, tanY); fov.float(4, -tanY)
        point.float(3, -planeDistance)
        normal.float(3, 1)
        body.varint(3, warpFull); body.varint(7, poseNs)
        if named { body.varint(4, guidHigh); body.varint(5, definition3DoF) }
        eye.message(2, pose); eye.message(3, fov); eye.message(4, point); eye.message(5, normal)
        body.message(8, eye)
        body.varint(9, frame)
        var out: [UInt8] = []
        withUnsafeBytes(of: magic.littleEndian) { out += $0 }
        out += be32(UInt32(body.b.count))
        withUnsafeBytes(of: magicLow.littleEndian) { out += $0 }
        return out + body.b
    }

    /// The pixel code: each byte as 9 pixels (8 data pixels, bit 0 leftmost, white = 1; then a parity pixel,
    /// white when the byte has an even number of ones), framed `[len lo][len hi][lo + hi + 0x3F] payload [sum]`,
    /// black after it. Returns one row of `width` 0/1 values, or nil if it doesn't fit.
    public static func bits(for payload: [UInt8], width: Int) -> [UInt8]? {
        let n = payload.count
        guard n <= width / pixelsPerByte - framing else { return nil }
        var framed: [UInt8] = [UInt8(n & 0xFF), UInt8((n >> 8) & 0xFF), UInt8((n + (n >> 8) + 0x3F) & 0xFF)]
        var sum = 0
        for p in payload { framed.append(p); sum += Int(p) }
        framed.append(UInt8(sum & 0xFF))
        var row = [UInt8](repeating: 0, count: width)
        for (i, byte) in framed.enumerated() {
            var ones = 0
            for bit in 0..<8 where byte >> bit & 1 == 1 { row[i * pixelsPerByte + bit] = 1; ones += 1 }
            if ones % 2 == 0 { row[i * pixelsPerByte + 8] = 1 }
        }
        return row
    }

    /// The record as one BGRA8 row `width` pixels wide (white / black, opaque), to be written over the
    /// frame's top `recordRows` rows. Nil if it doesn't fit.
    public static func recordRow(_ q: SIMD4<Float>, tanX: Float, tanY: Float, poseNs: UInt64, frame: UInt64, named: Bool, width: Int,
                                 planeDistance: Float = 1.6) -> [UInt8]? {
        guard let row = bits(for: payload(q, tanX: tanX, tanY: tanY, poseNs: poseNs, frame: frame, named: named, planeDistance: planeDistance),
                             width: width) else { return nil }
        var out = [UInt8](repeating: 0, count: width * 4)
        for i in 0..<width {
            let v: UInt8 = row[i] == 1 ? 255 : 0
            out[i * 4] = v; out[i * 4 + 1] = v; out[i * 4 + 2] = v; out[i * 4 + 3] = 255
        }
        return out
    }

    // MARK: Decoding (tests and self-checks)

    /// Reads a row of 0/1 pixels back into the payload; nil if the framing, parity or checksum is wrong.
    public static func decode(bits row: [UInt8]) -> [UInt8]? {
        func byte(_ i: Int) -> UInt8? {
            guard (i + 1) * pixelsPerByte <= row.count else { return nil }
            var v: UInt8 = 0, ones = 0
            for bit in 0..<8 where row[i * pixelsPerByte + bit] == 1 { v |= 1 << bit; ones += 1 }
            let parity = row[i * pixelsPerByte + 8] == 1
            return parity == (ones % 2 == 0) ? v : nil
        }
        guard let lo = byte(0), let hi = byte(1), let check = byte(2),
              check == UInt8((Int(lo) + Int(hi) + 0x3F) & 0xFF) else { return nil }
        let n = Int(lo) | Int(hi) << 8
        var out: [UInt8] = [], sum = 0
        for i in 0..<n { guard let b = byte(3 + i) else { return nil }; out.append(b); sum += Int(b) }
        guard let s = byte(3 + n), s == UInt8(sum & 0xFF) else { return nil }
        return out
    }

    // MARK: The glasses' own screen size (a float factor; their status line's "fov")

    public static let getScreenSize: UInt16 = 0x289D
    public static let setScreenSize: UInt16 = 0x289E

    /// SET body for a float: `1A 05 0D <f32 LE>`.
    public static func floatSetBody(_ v: Float) -> [UInt8] {
        [0x1A, 0x05, 0x0D] + withUnsafeBytes(of: v.bitPattern.littleEndian, Array.init)
    }

    /// Field 2 of a reply `22 <len> {…}` as a float (wire type 5), if present.
    public static func floatField2(_ body: [UInt8]) -> Float? {
        guard body.count >= 2, body[0] == 0x22 else { return nil }
        var i = 2
        let end = min(body.count, 2 + Int(body[1]))
        while i < end {
            let tag = body[i]; i += 1
            switch tag & 7 {
            case 0: while i < end, body[i] & 0x80 != 0 { i += 1 }; i += 1
            case 5:
                guard i + 4 <= end else { return nil }
                let bits = UInt32(body[i]) | UInt32(body[i + 1]) << 8 | UInt32(body[i + 2]) << 16 | UInt32(body[i + 3]) << 24
                if tag >> 3 == 2 { return Float(bitPattern: bits) }
                i += 4
            case 2: guard i < end else { return nil }; i += 1 + Int(body[i])
            case 1: i += 8
            default: return nil
            }
        }
        return nil
    }

    // MARK: The glasses' own display field of view

    /// Half-angle tangent from the factory calibration JSON (0x271F): `resolution[0] / 2 / fx`, with fx the
    /// mean of `k_left_display[0]` and `k_right_display[0]`. Nil if the JSON doesn't have them.
    public static func tanX(fromCalibration json: Data) -> Double? {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let d = root["display"] as? [String: Any],
              let res = d["resolution"] as? [Double], let w = res.first,
              let kl = d["k_left_display"] as? [Double], let kr = d["k_right_display"] as? [Double],
              let fl = kl.first, let fr = kr.first, fl > 0, fr > 0 else { return nil }
        let t = w / 2 / ((fl + fr) / 2)
        return t > 0.2 && t < 0.7 ? t : nil
    }

    /// The displays' rotation in the IMU's frame (x y z w, display → IMU; both eyes averaged) from the
    /// factory calibration's `target_q_left_display` / `target_q_right_display` (target_type "IMU").
    public static func displayRotation(fromCalibration json: Data) -> SIMD4<Double>? {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let d = root["display"] as? [String: Any], (d["target_type"] as? String) == "IMU",
              let l = d["target_q_left_display"] as? [Double], let r0 = d["target_q_right_display"] as? [Double],
              l.count == 4, r0.count == 4 else { return nil }
        let a = SIMD4(l[0], l[1], l[2], l[3])
        var b = SIMD4(r0[0], r0[1], r0[2], r0[3])
        if simd_dot(a, b) < 0 { b = -b }
        let q = a + b
        let n = simd_length(q)
        return n > 0.5 ? q / n : nil
    }

    /// The gyro's offset per temperature (`IMU.device_1.gyro_bias_temp_data`: temp °C, bias rad/s in the IMU's axes).
    public static func gyroTemperatureTable(fromCalibration json: Data) -> [(t: Double, bias: SIMD3<Double>)]? {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let imu = root["IMU"] as? [String: Any], let dev = imu["device_1"] as? [String: Any],
              let rows = dev["gyro_bias_temp_data"] as? [[String: Any]] else { return nil }
        let out = rows.compactMap { r -> (t: Double, bias: SIMD3<Double>)? in
            guard let t = r["temp"] as? Double, let b = r["bias"] as? [Double], b.count == 3 else { return nil }
            return (t, SIMD3(b[0], b[1], b[2]))
        }
        return out.count >= 2 ? out.sorted { $0.t < $1.t } : nil
    }

    /// Whether a firmware version string is one host render is known on (2.1.0 or later).
    public static func firmwareSupportsHostRender(_ version: String) -> Bool {
        let parts = version.split(separator: ".").prefix(2).compactMap { Int($0) }
        guard parts.count == 2 else { return false }
        return parts[0] > 2 || (parts[0] == 2 && parts[1] >= 1)
    }
}
