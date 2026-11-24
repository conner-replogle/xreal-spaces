import Foundation
import simd

/// A real sensor capture replayed through the pipeline simulator.
///
/// Accepts the app's motion recordings (`h`/`c` lines: host time, gyro rad/s, accel m/s²; glasses raw
/// frame / MacBook render frame) and raw IMU captures (`h <device time> …`). The "truth" head path is an
/// offline reconstruction: gyro integration with the bias taken from the stillest second, started level
/// from gravity. That is accurate over the short time scales that matter for jitter and swim; slow drift
/// cannot be judged against it, so replays report jitter/swim only.
public struct RecordingReplay: Sendable {
    public var truth: [TruthSample]
    public var events: [SensorEvent]
    public var duration: Double { truth.last.map { $0.time } ?? 0 }
    public var hasCar: Bool

    public static func load(path: String, axisMap: AxisMap = .xrealOne) throws -> RecordingReplay {
        struct Row { var t: Double; var g: SIMD3<Double>; var a: SIMD3<Double>; var temp: Double = 30 }
        var head: [Row] = [], car: [Row] = []
        for line in try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n") {
            let f = line.split(separator: " ")
            // 8 fields, or 9 with the glasses' temperature (°C) at the end.
            guard f.count == 8 || f.count == 9, let t = Double(f[1]) else { continue }
            let v = f[2...].compactMap { Double($0) }
            guard v.count >= 6 else { continue }
            let row = Row(t: t, g: SIMD3(v[0], v[1], v[2]), a: SIMD3(v[3], v[4], v[5]), temp: v.count > 6 ? v[6] : 30)
            if f[0] == "h" {
                head.append(Row(t: t, g: axisMap.gyro * row.g, a: axisMap.accel * row.a, temp: row.temp))   // → render frame
            } else if f[0] == "c" {
                car.append(row)                                                            // already render frame
            }
        }
        guard head.count > 100 else { throw NSError(domain: "RecordingReplay", code: 1, userInfo: [NSLocalizedDescriptionKey: "no glasses samples in \(path)"]) }
        let t0 = head[0].t
        head = head.map { Row(t: $0.t - t0, g: $0.g, a: $0.a, temp: $0.temp) }
        car = car.filter { $0.t >= t0 }.map { Row(t: $0.t - t0, g: $0.g, a: $0.a) }

        func stillestBias(_ rows: [Row], window: Double) -> SIMD3<Double> {
            guard rows.count > 10 else { return .zero }
            var best = (Double.infinity, SIMD3<Double>.zero)
            var i = 0
            while i < rows.count {
                var j = i
                while j < rows.count, rows[j].t - rows[i].t < window { j += 1 }
                if j - i > 10 {
                    let seg = rows[i..<j].map(\.g)
                    let mean = seg.reduce(.zero, +) / Double(seg.count)
                    let v = seg.reduce(0.0) { $0 + simd_length_squared($1 - mean) } / Double(seg.count)
                    if v < best.0 { best = (v, mean) }
                }
                i += max(1, (j - i) / 4)
            }
            // Only trust it as bias if that window was genuinely still (< ~0.6 °/s spread).
            return best.0 < pow(0.01, 2) ? best.1 : .zero
        }
        func integrate(_ rows: [Row], bias: SIMD3<Double>) -> [(t: Double, q: simd_quatd, w: SIMD3<Double>, a: SIMD3<Double>)] {
            guard let first = rows.first else { return [] }
            var q = simd_quatd(from: simd_normalize(first.a), to: SIMD3(0, 1, 0))
            var out = [(first.t, q, first.g - bias, first.a)]
            for k in 1..<rows.count {
                let dt = min(max(rows[k].t - rows[k - 1].t, 0), 0.05)
                let w = rows[k].g - bias
                let ang = simd_length(w) * dt
                if ang > 0 { q = simd_normalize(q * simd_quatd(angle: ang, axis: w / simd_length(w))) }
                out.append((rows[k].t, q, w, rows[k].a))
            }
            return out
        }
        let headPath = integrate(head, bias: stillestBias(head, window: 1.0))
        let carPath = integrate(car, bias: stillestBias(car, window: 1.0))

        // Resample onto the simulator's uniform 0.5 ms grid.
        let step = 0.0005
        let end = headPath.last!.t
        var truth: [TruthSample] = []
        truth.reserveCapacity(Int(end / step) + 1)
        var hi = 0, ci = 0
        func lerpQ(_ a: simd_quatd, _ b: simd_quatd, _ x: Double) -> simd_quatd { simd_slerp(a, b, max(0, min(1, x))) }
        var t = 0.0
        while t <= end {
            while hi + 1 < headPath.count, headPath[hi + 1].t <= t { hi += 1 }
            let h0 = headPath[hi], h1 = headPath[min(hi + 1, headPath.count - 1)]
            let hx = h1.t > h0.t ? (t - h0.t) / (h1.t - h0.t) : 0
            var carQ = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1), carW = SIMD3<Double>.zero, carA = SIMD3<Double>(0, 9.80665, 0)
            if !carPath.isEmpty {
                while ci + 1 < carPath.count, carPath[ci + 1].t <= t { ci += 1 }
                let c0 = carPath[ci], c1 = carPath[min(ci + 1, carPath.count - 1)]
                carQ = lerpQ(c0.q, c1.q, c1.t > c0.t ? (t - c0.t) / (c1.t - c0.t) : 0)
                carW = c0.w; carA = c0.a
            }
            truth.append(TruthSample(time: t, head: lerpQ(h0.q, h1.q, hx), car: carQ, laptop: carQ,
                                     headRate: h0.w, laptopRate: carW, headForce: h0.a, laptopForce: carA))
            t += step
        }
        // Sensor events exactly as recorded (glasses events in render frame; the simulator maps them back).
        var events = head.map { SensorEvent(arrival: $0.t, isCar: false, time: $0.t, gyro: $0.g, accel: $0.a, temperature: $0.temp) }
        events += car.map { SensorEvent(arrival: $0.t, isCar: true, time: $0.t, gyro: $0.g, accel: $0.a) }
        events.sort { $0.arrival < $1.arrival }
        return RecordingReplay(truth: truth, events: events, hasCar: !car.isEmpty)
    }
}
