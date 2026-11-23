import Foundation

/// XREAL One-series control channel (TCP 169.254.2.1:52999).
/// Framing per Skarian/one-xr XrControlSession.kt / XrControlProtocol.kt:
/// `u16 BE command | u32 BE length (= 4 + body) | u32 BE txid (MSB set on requests) | body`.
/// Bodies are protobuf-like: GET = `18 00`, SET = `1A <len> 08 <varint>`,
/// response = `22 <len> { 08 status | 10 value | 12 string }`.
public enum ControlCommand: UInt16, Sendable {
    case brightness = 0x271C
    case softwareVersion = 0x271D
    case config = 0x271F
    case deviceID = 0x2729
    case keyStateChange = 0x272E
    case displayInputMode = 0x2822       // 0 regular, 1 SBS
    case getUltraWide = 0x2825
    case setUltraWide = 0x2826           // 1S: glasses re-advertise as 3840x1080 (32:9) when on
    case nativeRecenter = 0x2827
    case buttonsDisabled = 0x2829
    case setSpatialMode = 0x282C         // 0 Anchor, 1 Follow, 2 Side View, 3 UltraWide
    case getSpatialMode = 0x28B5
    case spatialRecenter = 0x28B6
    case getStabilizer = 0x28A6
    case setStabilizer = 0x28A7
}

public struct ControlFrame: Sendable, Equatable {
    public var command: UInt16
    public var transactionID: UInt32
    public var body: [UInt8]

    public init(command: UInt16, transactionID: UInt32, body: [UInt8]) {
        self.command = command
        self.transactionID = transactionID
        self.body = body
    }

    public func encoded(asRequest: Bool = true) -> [UInt8] {
        let len = UInt32(4 + body.count)
        let tx = asRequest ? (transactionID | 0x8000_0000) : transactionID
        return [UInt8(command >> 8), UInt8(command & 0xFF)]
            + withUnsafeBytes(of: len.bigEndian, Array.init)
            + withUnsafeBytes(of: tx.bigEndian, Array.init)
            + body
    }
}

public enum ControlCodec {
    public static func getBody() -> [UInt8] { [0x18, 0x00] }
    /// Body for argument-less actions such as recenter.
    public static func actionBody() -> [UInt8] { [0x1A, 0x00] }

    public static func setBody(_ value: UInt32) -> [UInt8] {
        let v = varint(UInt64(value))
        return [0x1A] + varint(UInt64(1 + v.count)) + [0x08] + v
    }

    public static func varint(_ value: UInt64) -> [UInt8] {
        var v = value
        var out: [UInt8] = []
        repeat {
            var b = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 { b |= 0x80 }
            out.append(b)
        } while v != 0
        return out
    }

    /// Splits a byte stream into frames. Returns parsed frames and number of bytes consumed.
    public static func decodeFrames(_ bytes: [UInt8]) -> (frames: [ControlFrame], consumed: Int) {
        var i = 0
        var frames: [ControlFrame] = []
        while bytes.count - i >= 10 {
            let cmd = UInt16(bytes[i]) << 8 | UInt16(bytes[i + 1])
            let len = Int(bytes[i + 2]) << 24 | Int(bytes[i + 3]) << 16 | Int(bytes[i + 4]) << 8 | Int(bytes[i + 5])
            guard len >= 4, len < 1 << 24 else { i = bytes.count; break }   // corrupt stream; drop
            guard bytes.count - i >= 6 + len else { break }
            let tx = UInt32(bytes[i + 6]) << 24 | UInt32(bytes[i + 7]) << 16 | UInt32(bytes[i + 8]) << 8 | UInt32(bytes[i + 9])
            frames.append(ControlFrame(command: cmd, transactionID: tx & 0x7FFF_FFFF, body: Array(bytes[(i + 10)..<(i + 6 + len)])))
            i += 6 + len
        }
        return (frames, i)
    }

    public enum Response: Sendable, Equatable {
        case status(UInt32)
        case number(UInt32)
        case string(String)
        case raw([UInt8])
    }

    public static func parseResponse(_ body: [UInt8]) -> Response {
        var r = Reader(body)
        guard r.varint() == 0x22, let n = r.varint(), let nested = r.bytes(Int(n)) else { return .raw(body) }
        if nested.isEmpty { return .status(0) }
        var inner = Reader(nested)
        switch inner.varint() {
        case 0x08: return inner.varint().map { .status(UInt32(truncatingIfNeeded: $0)) } ?? .raw(body)
        case 0x10: return inner.varint().map { .number(UInt32(truncatingIfNeeded: $0)) } ?? .raw(body)
        case 0x12:
            guard let l = inner.varint(), let s = inner.bytes(Int(l)) else { return .raw(body) }
            return .string(String(decoding: s, as: UTF8.self))
        default: return .raw(body)
        }
    }

    struct Reader {
        let data: [UInt8]
        var i = 0
        init(_ d: [UInt8]) { data = d }
        mutating func varint() -> UInt64? {
            var result: UInt64 = 0, shift: UInt64 = 0
            while i < data.count, shift < 64 {
                let b = data[i]; i += 1
                result |= UInt64(b & 0x7F) << shift
                if b & 0x80 == 0 { return result }
                shift += 7
            }
            return nil
        }
        mutating func bytes(_ n: Int) -> [UInt8]? {
            guard n >= 0, i + n <= data.count else { return nil }
            defer { i += n }
            return Array(data[i..<(i + n)])
        }
    }
}
