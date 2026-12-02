import Foundation
import Testing
import simd
@testable import XrealSpacesCore

@Suite struct ImuParserTests {
    let sample = ImuSample(timestampNs: 123_456_789_012, gyro: SIMD3(0.1, -0.2, 0.3), accel: SIMD3(0.5, -9.8, 0.25), temperatureC: 31.5)

    @Test func parsesBothHeaderVariants() {
        for header in [UInt8(0x28), 0x27] {
            var p = ImuFrameParser()
            let out = p.feed(ImuFrameParser.encode(sample, headerByte: header))
            #expect(out == [sample])
        }
    }

    @Test func handlesSplitDeliveryAndGarbage() {
        var p = ImuFrameParser()
        let bytes: [UInt8] = [0xFF, 0x00, 0x36] + ImuFrameParser.encode(sample) + ImuFrameParser.encode(sample, headerByte: 0x27)
        var got: [ImuSample] = []
        for chunk in stride(from: 0, to: bytes.count, by: 7) {
            got += p.feed(bytes[chunk..<min(chunk + 7, bytes.count)])
        }
        #expect(got.count == 2)
        #expect(p.skippedBytes == 3)
    }

    @Test func skipsNonImuReports() {
        var p = ImuFrameParser()
        let out = p.feed(ImuFrameParser.encode(sample, reportType: 0x04) + ImuFrameParser.encode(sample))
        #expect(out.count == 1)
        #expect(p.nonImuFrames == 1)
    }
}

@Suite struct FilterTests {
    @Test func initializesLevelFromGravity() {
        var f = OrientationFilter()
        f.update(gyro: .zero, accel: SIMD3(0, 9.81, 0), dt: 0.001)
        let fwd = f.orientation.act(Frame.forward)
        #expect(simd_distance(fwd, Frame.forward) < 1e-9)
    }

    @Test func integratesYawRotation() {
        var f = OrientationFilter()
        let up = SIMD3<Double>(0, 9.81, 0)
        f.update(gyro: .zero, accel: up, dt: 0.001)
        // Turn left at 90°/s for 1 s (positive rotation about +y turns -z toward -x).
        for _ in 0..<1000 { f.update(gyro: SIMD3(0, .pi / 2, 0), accel: up, dt: 0.001) }
        let fwd = f.orientation.act(Frame.forward)
        #expect(simd_distance(fwd, SIMD3(-1, 0, 0)) < 1e-3)
    }

    @Test func gravityCorrectsTiltError() {
        var f = OrientationFilter(kp: 2)
        f.update(gyro: .zero, accel: SIMD3(0, 9.81, 0), dt: 0.001)
        // Gyro bias of 0.05 rad/s about x would pitch the estimate; gravity should hold it near level.
        for _ in 0..<20_000 { f.update(gyro: SIMD3(0.05, 0, 0), accel: SIMD3(0, 9.81, 0), dt: 0.001) }
        let up = f.orientation.act(SIMD3(0, 1, 0))
        let tiltDeg = acos(min(1, simd_dot(up, Frame.up))) * 180 / .pi
        #expect(tiltDeg < 2)
    }

    @Test func biasEstimatorLearnsOffsetWhenStill() {
        var b = GyroBiasEstimator()
        let offset = SIMD3<Double>(0.01, -0.02, 0.015)
        var out = SIMD3<Double>.zero
        for _ in 0..<5000 { out = b.process(gyro: offset, accel: SIMD3(0, 9.80665, 0), dt: 0.001) }
        #expect(b.hasEstimate)
        #expect(simd_length(out) < 1e-3)
    }

    @Test func biasEstimatorIgnoresRealMotion() {
        var b = GyroBiasEstimator()
        for _ in 0..<5000 { _ = b.process(gyro: SIMD3(0, 1.0, 0), accel: SIMD3(0, 9.80665, 0), dt: 0.001) }
        #expect(!b.hasEstimate)
    }
}

@Suite struct TrackerTests {
    @Test func recenterRemovesYawOnly() {
        let t = HeadTracker(axisMap: .identity)
        var ts: UInt64 = 1_000_000
        func feed(_ g: SIMD3<Float>, n: Int) {
            for _ in 0..<n {
                ts += 1_000_000
                t.ingest(ImuSample(timestampNs: ts, gyro: g, accel: SIMD3(0, 9.81, 0)), hostTime: Double(ts) * 1e-9)
            }
        }
        feed(.zero, n: 10)
        feed(SIMD3(0, Float.pi / 4, 0), n: 1000)   // turn 45° left
        var fwd = t.pose(at: 0).pose.orientation.act(Frame.forward)
        #expect(fwd.x < -0.6)
        t.recenter()
        feed(.zero, n: 2)
        fwd = t.pose(at: 0).pose.orientation.act(Frame.forward)
        #expect(simd_distance(fwd, Frame.forward) < 1e-3)
    }

    @Test func predictionExtrapolates() {
        let p = HeadPose(orientation: simd_quatd(ix: 0, iy: 0, iz: 0, r: 1), angularVelocity: SIMD3(0, 1, 0))
        let q = p.predicted(by: 0.1)
        #expect(abs(q.angle - 0.1) < 1e-9)
    }
}

@Suite struct LayoutTests {
    @Test func focusedScreenIsStraightAhead() {
        let l = ScreenLayout()
        #expect(l.centerAzimuth(index: 0, count: 2) == 0)
        #expect(l.centerAzimuth(index: 1, count: 2) > 0)
    }

    @Test func twoScreensAreSymmetric() {
        var l = ScreenLayout()
        l.focusIndex = nil
        #expect(abs(l.centerAzimuth(index: 0, count: 2) + l.centerAzimuth(index: 1, count: 2)) < 1e-12)
        #expect(abs(l.centerAzimuth(index: 1, count: 2) - 21 * .pi / 180) < 1e-9)
    }

    @Test func curvedVerticesLieOnCylinder() {
        let l = ScreenLayout()
        for v in l.mesh(index: 0, count: 2, aspect: 9.0 / 16) {
            let r = sqrt(Double(v.position.x * v.position.x + v.position.z * v.position.z))
            #expect(abs(r - l.radius) < 1e-4)
        }
    }

    @Test func flatScreenIsPlanar() {
        var l = ScreenLayout()
        l.curvature = 0
        let m = l.mesh(index: 1, count: 2, aspect: 9.0 / 16)
        let a = SIMD3<Float>(m[0].position.x, 0, m[0].position.z)
        let b = SIMD3<Float>(m[m.count - 1].position.x, 0, m[m.count - 1].position.z)
        let mid = SIMD3<Float>(m[m.count / 2].position.x, 0, m[m.count / 2].position.z)
        let n = simd_normalize(simd_cross(b - a, SIMD3(0, 1, 0)))
        #expect(abs(simd_dot(mid - a, n)) < 1e-4)
    }

    @Test func verticalFovFor1S() {
        let v = Projection.verticalFOV(diagonal: 52 * .pi / 180, aspect: 16.0 / 10) * 180 / .pi
        #expect(v > 28 && v < 30)
    }
}

@Suite struct ControlTests {
    @Test func encodesSetRequest() {
        let f = ControlFrame(command: ControlCommand.setSpatialMode.rawValue, transactionID: 1, body: ControlCodec.setBody(1))
        #expect(f.encoded() == [0x28, 0x2C, 0, 0, 0, 8, 0x80, 0, 0, 1, 0x1A, 0x02, 0x08, 0x01])
    }

    @Test func roundTripsFramesAndResponses() {
        let resp = ControlFrame(command: 0x271D, transactionID: 5, body: [0x22, 0x05, 0x12, 0x03] + Array("1.9".utf8))
        let bytes = resp.encoded(asRequest: true) + [0x27]
        let (frames, consumed) = ControlCodec.decodeFrames(bytes)
        #expect(consumed == bytes.count - 1)
        #expect(frames.first?.transactionID == 5)
        #expect(ControlCodec.parseResponse(frames[0].body) == .string("1.9"))
        #expect(ControlCodec.parseResponse([0x22, 0x00]) == .status(0))
        #expect(ControlCodec.parseResponse([0x22, 0x03, 0x08, 0x91, 0x4E]) == .status(10001))
    }
}

/// Replays a raw IMU capture: `IMU_REPLAY=/path/motion.bin swift test --filter Replay`.
@Suite struct ReplayTests {
    @Test func replayCapture() throws {
        guard let path = ProcessInfo.processInfo.environment["IMU_REPLAY"] else { return }
        let bytes = try [UInt8](Data(contentsOf: URL(fileURLWithPath: path)))
        var parser = ImuFrameParser()
        let samples = parser.feed(bytes)
        let tracker = HeadTracker()
        let t0 = samples[0].timestampNs
        var nextPrint = 0.0
        for s in samples {
            let t = Double(s.timestampNs - t0) * 1e-9
            tracker.ingest(s, hostTime: t)
            if t >= nextPrint {
                nextPrint += 0.5
                let q = tracker.pose(at: t).pose.orientation
                let f = q.act(Frame.forward), r = q.act(SIMD3(1, 0, 0))
                let yaw = atan2(-f.x, -f.z) * 180 / .pi, pitch = asin(f.y) * 180 / .pi, roll = asin(r.y) * 180 / .pi
                print(String(format: "t=%5.1f yaw %+6.1f pitch %+6.1f roll %+6.1f", t, yaw, pitch, roll))
            }
        }
    }
}

@Suite struct VehicleTests {
    let g = 9.80665

    @Test func macIMUMapping() {
        // Flat on a desk: raw accel z ≈ -1 g (gravity vector) → specific force +y (up) in render frame.
        let a = MacIMU.accel(raw: SIMD3(0, 0, -65536))
        #expect(simd_distance(a, SIMD3(0, g, 0)) < 1e-9)
        // Counter-clockwise turn (raw +z) = turning left = +y rotation in render frame.
        let w = MacIMU.gyro(raw: SIMD3(0, 0, 65536 * 90))
        #expect(abs(w.y - .pi / 2) < 1e-9)
        #expect(MacIMU.gyro(raw: SIMD3(-65536, 0, 0)).x < 0)
    }

    /// Simulated drive: car yaws through a turn, pitches/rolls over bumps and brakes hard, with the laptop
    /// mounted tilted and the head rigidly riding along (turned 10° right of the laptop).
    func simulate(seconds: Double, headRelativeRate: SIMD3<Double> = .zero,
                  step: (_ t: Double, _ wHead: SIMD3<Double>, _ fHead: SIMD3<Double>, _ wCar: SIMD3<Double>, _ fCar: SIMD3<Double>) -> Void) {
        let dt = 0.001
        let mountTilt = simd_quatd(angle: 0.35, axis: simd_normalize(SIMD3(1, 0, 0.4)))   // laptop tilted ~20° on the seat
        var body = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)                                    // car body in world
        var rel = simd_quatd(angle: -10 * .pi / 180, axis: SIMD3(0, 1, 0))                  // head relative to car body (level)
        var t = 0.0
        while t < seconds {
            // Car motion in world: turn 0.5 rad/s for t in 1..3 s, bumps ±(0.3 rad/s) at 2 Hz, roll sway.
            let wWorld = SIMD3(0.3 * sin(2 * .pi * 2 * t), (t > 1 && t < 3) ? 0.5 : 0, 0.2 * sin(2 * .pi * 1.3 * t))
            // Braking 0.4 g along the car's forward direction for 2..4 s, cornering force during the turn.
            var aWorld = SIMD3<Double>.zero
            if t > 2 && t < 4 { aWorld += body.act(SIMD3(0, 0, 1)) * 0.4 * g }
            if t > 1 && t < 3 { aWorld += body.act(SIMD3(1, 0, 0)) * 0.3 * g }
            let fWorld = SIMD3(0, g, 0) + aWorld
            let car = body * mountTilt
            let head = body * rel
            let wCar = car.inverse.act(wWorld)
            let wHead = head.inverse.act(wWorld) + headRelativeRate
            step(t, wHead, head.inverse.act(fWorld), wCar, car.inverse.act(fWorld))
            body = simd_normalize(simd_quatd(angle: simd_length(wWorld) * dt, axis: simd_length(wWorld) > 0 ? simd_normalize(wWorld) : SIMD3(0, 1, 0)) * body)
            if simd_length(headRelativeRate) > 0 {
                rel = simd_normalize(rel * simd_quatd(angle: simd_length(headRelativeRate) * dt, axis: simd_normalize(headRelativeRate)))
            }
            t += dt
        }
    }

    @Test func relativeOrientationIgnoresTurnsBumpsAndBraking() {
        var f = RelativeOrientationFilter()
        var q0: simd_quatd?
        var worst = 0.0
        simulate(seconds: 6) { t, wh, fh, wc, fc in
            f.update(headGyro: wh, headAccel: fh, carGyro: wc, carAccel: fc, dt: 0.001)
            if t > 0.2 {
                if q0 == nil { q0 = f.q }
                worst = max(worst, (f.q * q0!.inverse).angle * 180 / .pi)
            }
        }
        // < 1°: the startup head-vs-laptop yaw offset is unknown, so bumps cause tiny transient corrections.
        #expect(worst < 1.0, "relative orientation moved \(worst)°")
    }

    @Test func headTurnInsideTurningCarIsTracked() {
        var f = RelativeOrientationFilter()
        var start: simd_quatd?
        simulate(seconds: 2, headRelativeRate: SIMD3(0, 0.35, 0)) { t, wh, fh, wc, fc in
            f.update(headGyro: wh, headAccel: fh, carGyro: wc, carAccel: fc, dt: 0.001)
            if start == nil, t > 0.0005 { start = f.q }
        }
        let turned = (start!.inverse * f.q).angle * 180 / .pi
        #expect(abs(turned - 0.35 * 2 * 180 / .pi) < 1.5)
    }

    @Test func trackerInVehicleModeKeepsScreensStill() {
        let tracker = HeadTracker(axisMap: .identity)
        tracker.setVehicleMode(true)
        var ts: UInt64 = 1_000_000
        var worst = 0.0
        var carTick = 0
        simulate(seconds: 6) { t, wh, fh, wc, fc in
            ts += 1_000_000
            carTick += 1
            if carTick % 10 == 0 { tracker.ingestCar(gyro: wc, accel: fc, hostTime: t) }   // MacBook at 100 Hz
            tracker.ingest(ImuSample(timestampNs: ts, gyro: SIMD3<Float>(wh), accel: SIMD3<Float>(fh)), hostTime: t)
            if t > 0.5 {
                let o = tracker.pose(at: t).pose.orientation
                let fwd = o.act(Frame.forward)
                let dev = acos(min(1, simd_dot(fwd, Frame.forward))) * 180 / .pi
                worst = max(worst, dev)
            }
        }
        #expect(worst < 1.5, "screens moved \(worst)°")
    }

    @Test func worldModeWouldBounce() {
        // Same drive without vehicle compensation: the screens swing a lot (sanity check of the scenario).
        let tracker = HeadTracker(axisMap: .identity)
        var ts: UInt64 = 1_000_000
        var worst = 0.0
        simulate(seconds: 6) { t, wh, fh, _, _ in
            ts += 1_000_000
            tracker.ingest(ImuSample(timestampNs: ts, gyro: SIMD3<Float>(wh), accel: SIMD3<Float>(fh)), hostTime: t)
            if t > 0.5 {
                let fwd = tracker.pose(at: t).pose.orientation.act(Frame.forward)
                worst = max(worst, acos(min(1, simd_dot(fwd, Frame.forward))) * 180 / .pi)
            }
        }
        #expect(worst > 20)
    }

    @Test func smootherDampsJitterButFollowsTurns() {
        var sm = OrientationSmoother()
        var maxJitter = 0.0
        for i in 0..<2000 {
            let noise = simd_quatd(angle: 0.004 * sin(Double(i) * 1.7), axis: SIMD3(1, 0, 0))   // ±0.23° buzz
            let out = sm.filter(noise, speed: 0.01, dt: 0.001)
            if i > 500 { maxJitter = max(maxJitter, out.angle) }
        }
        #expect(maxJitter < 0.0015)
        // Fast turn: within 50 ms of a 90°/s turn the lag stays small.
        var q = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
        var out = q
        for _ in 0..<200 {
            q = simd_normalize(q * simd_quatd(angle: .pi / 2 * 0.001, axis: SIMD3(0, 1, 0)))
            out = sm.filter(q, speed: .pi / 2, dt: 0.001)
        }
        #expect((out.inverse * q).angle * 180 / .pi < 2)
    }

}

/// `MOTION_REPLAY=~/Library/Logs/XrealSpaces/motion-*.txt swift test --filter JitterAnalysis`
@Suite struct JitterAnalysis {
    @Test func analyzeRecording() throws {
        guard let path = ProcessInfo.processInfo.environment["MOTION_REPLAY"] else { return }
        var head: [(Double, SIMD3<Double>, SIMD3<Double>)] = []
        for line in try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n") {
            let f = line.split(separator: " ").compactMap { Double($0) }
            guard line.hasPrefix("h"), f.count == 7 else { continue }
            head.append((f[0], SIMD3(f[1], f[2], f[3]), SIMD3(f[4], f[5], f[6])))
        }
        let map = AxisMap.xrealOne
        // Gyro noise and motion content.
        var speeds: [Double] = []
        for h in head { speeds.append(simd_length(map.gyro * h.1)) }
        let sorted = speeds.sorted()
        print(String(format: "JIT samples %d over %.1f s; angular speed median %.2f°/s p90 %.1f°/s max %.0f°/s",
                     head.count, head.last!.0 - head.first!.0, sorted[sorted.count / 2] * 57.3, sorted[sorted.count * 9 / 10] * 57.3, sorted.last! * 57.3))
        // Compare filter output with pure gyro integration for different gravity gains.
        for kp in [0.8, 0.3, 0.1, 0.03] {
            var filt = OrientationFilter(kp: kp)
            var gyroOnly = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
            var diffs: [Double] = []
            var prevT = head[0].0
            var started = false
            for h in head {
                let dt = min(max(h.0 - prevT, 0), 0.01); prevT = h.0
                let w = map.gyro * h.1, a = map.accel * h.2
                filt.update(gyro: w, accel: a, dt: dt)
                if !started, filt.isInitialized { gyroOnly = filt.orientation; started = true; continue }
                if started {
                    let ang = simd_length(w) * dt
                    if ang > 0 { gyroOnly = simd_normalize(gyroOnly * simd_quatd(angle: ang, axis: w / simd_length(w))) }
                    diffs.append((filt.orientation * gyroOnly.inverse).angle * 180 / .pi)
                }
            }
            // High-frequency part of the correction: deviation from a 0.5 s moving average of the difference.
            var hf: [Double] = []
            let win = 500
            var sum = 0.0
            for i in 0..<diffs.count {
                sum += diffs[i]
                if i >= win { sum -= diffs[i - win] }
                if i >= win { hf.append(abs(diffs[i] - sum / Double(win))) }
            }
            let hs = hf.sorted()
            print(String(format: "JIT kp=%.2f correction wobble (vs gyro-only, >2 Hz): median %.3f° p95 %.3f° max %.3f°; total correction %.2f°",
                         kp, hs[hs.count / 2], hs[hs.count * 95 / 100], hs.last!, diffs.last!))
        }
    }
}

/// `STILL_REPLAY=/path/still.txt swift test --filter StillJitter` — frame-to-frame view jitter while still.
@Suite struct StillJitter {
    @Test func analyzeStill() throws {
        guard let path = ProcessInfo.processInfo.environment["STILL_REPLAY"] else { return }
        var samples: [ImuSample] = []
        for line in try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n") {
            let f = line.split(separator: " ").dropFirst().compactMap { Double($0) }
            guard f.count == 7 else { continue }
            samples.append(ImuSample(timestampNs: UInt64(f[0] * 1e9), gyro: SIMD3(Float(f[1]), Float(f[2]), Float(f[3])), accel: SIMD3(Float(f[4]), Float(f[5]), Float(f[6]))))
        }
        let pxPerDeg = 1920.0 / 46.0
        // Raw gyro statistics (render frame).
        let g = samples.map { AxisMap.xrealOne.gyro * SIMD3<Double>(Double($0.gyro.x), Double($0.gyro.y), Double($0.gyro.z)) }
        let mean = g.reduce(SIMD3<Double>.zero, +) / Double(g.count)
        let sd = (g.map { ($0 - mean) * ($0 - mean) }.reduce(SIMD3<Double>.zero, +) / Double(g.count)).squareRoot()
        print(String(format: "STILL gyro mean %+.3f %+.3f %+.3f °/s  sd %.3f %.3f %.3f °/s", mean.x * 57.3, mean.y * 57.3, mean.z * 57.3, sd.x * 57.3, sd.y * 57.3, sd.z * 57.3))

        for (label, extra) in [("prediction 20ms", 0.020), ("prediction 0", 0.0)] {
            let t = HeadTracker()
            let t0 = Double(samples[0].timestampNs) * 1e-9
            var nextFrame = t0 + 1.0     // skip 1 s settling
            var prev: simd_quatd?
            var steps: [Double] = []
            var yaws: [Double] = [], pitches: [Double] = []
            for s in samples {
                let ts = Double(s.timestampNs) * 1e-9
                t.ingest(s, hostTime: ts)
                while ts >= nextFrame {
                    let q = t.pose(at: nextFrame + 0.004 + extra).predicted   // ~vsync lead + extra
                    if let p = prev { steps.append((q * p.inverse).angle * 180 / .pi * pxPerDeg) }
                    let f = q.act(Frame.forward)
                    yaws.append(atan2(-f.x, -f.z) * 180 / .pi * pxPerDeg); pitches.append(asin(f.y) * 180 / .pi * pxPerDeg)
                    prev = q
                    nextFrame += 1.0 / 120
                }
            }
            let ss = steps.sorted()
            func p2p(_ a: [Double]) -> Double { a.max()! - a.min()! }
            // High-frequency jitter: deviation from 0.25 s moving average.
            func hf(_ a: [Double]) -> Double {
                var out: [Double] = []; let w = 30
                for i in w..<a.count { let m = a[(i - w)..<i].reduce(0, +) / Double(w); out.append(abs(a[i] - m)) }
                return out.sorted()[out.count * 95 / 100]
            }
            print(String(format: "STILL %@: frame step median %.2f px p95 %.2f px max %.2f px | HF jitter p95 yaw %.2f px pitch %.2f px | drift p2p yaw %.1f px pitch %.1f px",
                         label, ss[ss.count / 2], ss[ss.count * 95 / 100], ss.last!, hf(yaws), hf(pitches), p2p(yaws), p2p(pitches)))
        }
    }
}

@Suite struct SimulatorTests {
    func run(_ kind: MotionScenario.Kind, car: Bool = false, ideal: Bool = false, duration: Double = 30) -> AnchorMetrics {
        let truth = MotionScenario(kind: kind, duration: duration).generate()
        var c = PipelineConfig()
        c.vehicleMode = car
        if ideal { c.glasses = .ideal; c.laptop = .ideal; c.laptop.rateHz = 400 }
        let m = PipelineSimulator.run(truth: truth, config: c).metrics
        print("SIM \(kind.rawValue)\(car ? " car-mode" : "")\(ideal ? " ideal" : ""): \(m)")
        return m
    }

    @Test func idealSensorsDesk() {
        let m = run(.desk, ideal: true)
        #expect(m.jitterRMS < 2.0 && m.swimRMS < 1.5 && m.driftP2P < 15)
    }

    @Test func stationary() {
        let m = run(.stationary)
        #expect(m.jitterRMS < 1.5 && m.swimRMS < 1.0 && m.driftP2P < 25)
    }

    @Test func desk() {
        let m = run(.desk)
        #expect(m.jitterRMS < 2.0 && m.swimRMS < 2.5 && m.driftP2P < 25)
    }

    @Test func carMode() {
        let m = run(.car, car: true)
        #expect(m.jitterRMS < 4.5 && m.swimRMS < 3.0 && m.driftP2P < 60)
    }

    /// The Kalman filter (default) beats the Mahony filter on drift when the glasses warm up.
    @Test func kalmanFilterReducesWarmupDrift() {
        let truth = MotionScenario(kind: .desk, duration: 120).generate()
        var c = PipelineConfig()
        c.glasses = .xreal1SWarmup
        let kalman = PipelineSimulator.run(truth: truth, config: c).metrics
        c.tuning.useESKF = false
        let mahony = PipelineSimulator.run(truth: truth, config: c).metrics
        print("SIM desk warm-up: kalman \(kalman)\n                  mahony \(mahony)")
        #expect(kalman.driftP2P < mahony.driftP2P * 0.8)
        #expect(kalman.jitterRMS < mahony.jitterRMS * 1.05)
    }

    @Test func carModeBeatsWorldModeInACar() {
        let car = run(.car, car: true), world = run(.car)
        #expect(car.jitterRMS < world.jitterRMS / 2 && car.swimRMS < world.swimRMS / 2)
    }
}

/// Replays of real 1S recordings kept in Fixtures/recordings.
@Suite struct ReplayRegressionTests {
    static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/recordings")

    @Test func deskLookAroundReplay() throws {
        let rec = try RecordingReplay.load(path: Self.fixtures.appendingPathComponent("desk-lookaround-14s.txt").path)
        let m = PipelineSimulator.run(truth: rec.truth, config: PipelineConfig(), recorded: rec.events, slowWindow: 1, settle: 2).metrics
        print("REPLAY desk look-around: \(m)")
        #expect(m.jitterRMS < 4.0 && m.swimRMS < 4.0)
    }

    @Test func holdingStillReplay() throws {
        let rec = try RecordingReplay.load(path: Self.fixtures.appendingPathComponent("holding-still-10s.txt").path)
        let m = PipelineSimulator.run(truth: rec.truth, config: PipelineConfig(), recorded: rec.events, slowWindow: 1, settle: 2).metrics
        print("REPLAY holding still: \(m)")
        #expect(m.jitterRMS < 2.5 && m.swimRMS < 3.0)
    }
}

@Suite struct SpaceLayoutTests {
    let aspect = 9.0 / 16
    func a(_ s: ScreenPlacement) -> Double { s.resolution?.aspect ?? 9.0 / 16 }

    @Test func rayAnglesRoundTrip() {
        let r = SpaceGeometry.ray(yaw: 30, pitch: -10)
        let (y, p) = SpaceGeometry.angles(of: r)
        #expect(abs(y - 30) < 1e-9 && abs(p - -10) < 1e-9)
    }

    @Test func projectionHitsCentreAndEdges() {
        for c in [0.0, 1.0] {
            let s = ScreenPlacement(source: .mainDisplay, yaw: 42, pitch: 5, curvature: c)
            // The screen's own centre direction maps to uv (0.5, 0.5).
            let p = s.project(s.orientation.act(SIMD3(0, 0, -1)), aspect: aspect)!
            #expect(abs(p.uv.x - 0.5) < 1e-6 && abs(p.uv.y - 0.5) < 1e-6)
        }
        // On a curved screen, the right edge is exactly half the width (in degrees) to the right.
        let s = ScreenPlacement(source: .mainDisplay, yaw: 0, widthDegrees: 40, curvature: 1)
        let edge = s.project(SpaceGeometry.ray(yaw: 20, pitch: 0), aspect: aspect)!
        #expect(abs(edge.uv.x - 1) < 1e-6)
    }

    @Test func meshMatchesProjection() {
        let s = ScreenPlacement(source: .mainDisplay, yaw: -30, pitch: 10, distance: 1.2, widthDegrees: 36, curvature: 1)
        for v in s.mesh(aspect: aspect, segments: 8) {
            let p = SIMD3<Double>(Double(v.position.x), Double(v.position.y), Double(v.position.z))
            let hit = s.project(p, aspect: aspect)!
            #expect(abs(hit.uv.x - Double(v.uv.x)) < 0.01 && abs(hit.uv.y - Double(v.uv.y)) < 0.01)
        }
    }

    @Test func hitTestFindsContentHandlesAndNothing() {
        let screens = SpaceLayoutPreset.dual.screens
        let main = screens[0], second = screens[1]
        #expect(SpaceGeometry.hitTest(SpaceGeometry.ray(yaw: 0, pitch: 0), screens: screens, aspect: a).screen == main.id)
        #expect(SpaceGeometry.hitTest(SpaceGeometry.ray(yaw: 42, pitch: 2), screens: screens, aspect: a).screen == second.id)
        let halfH = main.heightDegrees(aspect: aspect) / 2, halfW = main.widthDegrees / 2
        let bar = Chrome.frame(.bar, halfW: halfW, halfH: halfH, widthDegrees: main.widthDegrees)
        #expect(SpaceGeometry.hitTest(SpaceGeometry.ray(yaw: 0, pitch: bar.dy), screens: screens, aspect: a) == .moveHandle(screen: main.id))
        let close = Chrome.frame(.close, halfW: halfW, halfH: halfH, widthDegrees: main.widthDegrees)
        #expect(SpaceGeometry.hitTest(SpaceGeometry.ray(yaw: close.dx, pitch: close.dy), screens: screens, aspect: a) == .close(screen: main.id))
        if case .resizeHandle(let id, 1, -1) = SpaceGeometry.hitTest(SpaceGeometry.ray(yaw: halfW + 0.4, pitch: -halfH - 0.4), screens: screens, aspect: a) {
            #expect(id == main.id)
        } else { Issue.record("expected the bottom-right corner handle of the main screen") }
        #expect(SpaceGeometry.hitTest(SpaceGeometry.ray(yaw: 170, pitch: 0), screens: screens, aspect: a) == .none)
    }

    @Test func dragMovesAndResizes() {
        let s = ScreenPlacement(source: .mainDisplay, yaw: 0, widthDegrees: 40)
        let move = ScreenDrag(hit: .moveHandle(screen: s.id), screens: [s], cursorYaw: 0, cursorPitch: 14)!
        let moved = move.apply(cursorYaw: 10, cursorPitch: 9, aspect: aspect)
        #expect(abs(moved.yaw - 10) < 1e-9 && abs(moved.pitch - -5) < 1e-9)
        // Drag the bottom-right corner 6° outward: width +6, left edge stays at -20.
        let resize = ScreenDrag(hit: .resizeHandle(screen: s.id, horizontal: 1, vertical: -1), screens: [s], cursorYaw: 21, cursorPitch: 0)!
        let r = resize.apply(cursorYaw: 27, cursorPitch: 0, aspect: aspect)
        #expect(abs(r.widthDegrees - 46) < 1e-9 && abs((r.yaw - r.widthDegrees / 2) - -20) < 1e-9)
    }

    @Test func presetsUseConsistentVirtualIndices() {
        for p in SpaceLayoutPreset.builtIn {
            let idx = p.screens.compactMap { if case .virtual(let i) = $0.source { return i }; return nil }
            #expect(Set(idx) == Set(0..<p.virtualCount), "\(p.name)")
            #expect(p.screens.filter { $0.source == .mainDisplay }.count == 1, "\(p.name)")
        }
    }
}

@Suite struct OverlayTests {
    @Test func surfacePointProjectsBack() {
        for c in [0.0, 0.5, 1.0] {
            let s = ScreenPlacement(source: .mainDisplay, yaw: 25, pitch: -8, distance: 1.4, widthDegrees: 38, curvature: c)
            for (dx, dy) in [(0.0, 0.0), (10.0, 5.0), (-19.0, -10.0)] {
                let p = s.project(s.surfacePoint(dx: dx, dy: dy), aspect: 9.0 / 16)!
                #expect(abs(p.dx - dx) < 0.6 && abs(p.dy - dy) < 0.6, "c=\(c) (\(dx),\(dy)) → (\(p.dx),\(p.dy))")
            }
        }
    }

    @Test func handlesAndCursorProduceTriangles() {
        let s = SpaceLayoutPreset.single.screens[0]
        let h = OverlayGeometry.handles(for: s, aspect: 9.0 / 16, hover: .resizeHandle(screen: s.id, horizontal: 1, vertical: 1), dragging: true)
        #expect(h.count % 3 == 0 && h.count > 30)
        #expect(OverlayGeometry.cursor(yaw: 10, pitch: 0, distance: 1.4).count % 3 == 0)
        #expect(OverlayGeometry.roomGrid().count % 2 == 0)
    }
}

@Suite struct ESKFTests {
    let up = SIMD3<Double>(0, 9.80665, 0)

    @Test func convergesToGravityTilt() {
        var f = OrientationESKF()
        let tilt = simd_quatd(angle: 0.3, axis: SIMD3(1, 0, 0))
        let a = tilt.inverse.act(up)
        for _ in 0..<5000 { f.update(gyro: .zero, accel: a, dt: 0.001) }
        let measuredUp = f.q.act(simd_normalize(a))
        #expect(simd_distance(measuredUp, SIMD3(0, 1, 0)) < 1e-3)
    }

    @Test func integratesTurns() {
        var f = OrientationESKF()
        f.update(gyro: .zero, accel: up, dt: 0.001)
        for _ in 0..<1000 { f.update(gyro: SIMD3(0, .pi / 2, 0), accel: up, dt: 0.001) }
        #expect(simd_distance(f.q.act(SIMD3(0, 0, -1)), SIMD3(-1, 0, 0)) < 0.01)
    }

    /// Worn for a while with a wrong bias (the view drifts), then a rest: the bias is relearned, but the view
    /// must not jump back by the drift (a visible step in host render).
    @Test func restDoesNotJumpTheView() {
        var f = OrientationESKF()
        let b = SIMD3<Double>(0.0, 0.004, 0.0)                    // 0.23 °/s about up, unknown to the filter
        f.update(gyro: .zero, accel: up, dt: 0.001)
        for i in 0..<30_000 {                                     // 30 s worn: tremor, so no rest is detected
            let t = Double(i) * 0.001
            let tremor = SIMD3(0.02 * sin(2 * .pi * 8 * t), 0.02 * sin(2 * .pi * 7 * t + 1), 0.015 * sin(2 * .pi * 9 * t + 2))
            f.update(gyro: b + tremor, accel: up, dt: 0.001)
        }
        var maxStep = 0.0, last = f.q
        for _ in 0..<5_000 {                                      // then 5 s at rest
            f.update(gyro: b, accel: up, dt: 0.001)
            let step = 2 * acos(min(1, abs(simd_dot(last.vector, f.q.vector)))) * 180 / .pi
            maxStep = max(maxStep, step)
            last = f.q
        }
        #expect(f.biasMeasured)
        #expect(abs(f.bias.y - b.y) < 0.0005, "bias \(f.bias)")
        #expect(maxStep < 0.002, "the view jumped \(maxStep)° in one sample")
    }

    @Test func learnsAllThreeBiasAxesWhenStill() {
        var f = OrientationESKF()
        let b = SIMD3<Double>(0.004, -0.003, 0.002)            // ~0.2 °/s
        for _ in 0..<4000 { f.update(gyro: b, accel: up, dt: 0.001) }
        #expect(f.biasMeasured)
        #expect(simd_distance(f.bias, b) < 0.0003, "bias \(f.bias) vs \(b)")
    }

    @Test func learnsTemperatureSlopeAndFollowsWarmup() {
        var f = OrientationESKF()
        let slope = SIMD3<Double>(0.0002, -0.00015, 0.0001)   // rad/s per °C
        // Still at 30 °C, then still at 34 °C: the slope is learned.
        for _ in 0..<3000 { f.update(gyro: slope * 0, accel: up, dt: 0.001, temperature: 30) }
        for i in 0..<3000 { let t = 30 + 4 * Double(i) / 3000; f.update(gyro: slope * (t - 30), accel: up, dt: 0.001, temperature: t) }
        for _ in 0..<3000 { f.update(gyro: slope * 4, accel: up, dt: 0.001, temperature: 34) }
        #expect(simd_distance(f.biasPerDegree, slope) < 0.00005, "slope \(f.biasPerDegree) fit \(f.temperatureFitInfo) still \(f.stillFor)")
        // Now moving (no still updates) while warming to 40 °C: the bias follows the learned slope.
        let move = SIMD3<Double>(0, 0.5, 0)
        for i in 0..<6000 { let t = 34 + 6 * Double(i) / 6000; f.update(gyro: move + slope * (t - 30), accel: up, dt: 0.001, temperature: t) }
        #expect(simd_distance(f.bias, slope * 10) < 0.0004, "bias \(f.bias) vs \(slope * 10)")
    }
}

@Suite struct ESKFDebug {
    @Test func biasUnderNoise() {
        guard ProcessInfo.processInfo.environment["ESKF_DEBUG"] != nil else { return }
        for sway in [0.0, 0.3] {
            var r = SimRandom(seed: 3)
            var f = OrientationESKF()
            let b = SIMD3<Double>(0.002, 0.004, -0.003)
            let sd = 0.008 * .pi / 180 * sqrt(500.0)
            var yaw = 0.0
            for i in 0..<60000 {
                let t = Double(i) * 0.001
                let swayRate = t < 3 ? 0 : sway * .pi / 180 * 2 * .pi * 0.25 * cos(2 * .pi * 0.25 * t)   // ±sway° at 0.25 Hz, about yaw
                let g = SIMD3(0, swayRate, 0) + b + SIMD3(r.gaussian(), r.gaussian(), r.gaussian()) * sd
                let a = SIMD3<Double>(0, 9.80665, 0) + SIMD3(r.gaussian(), r.gaussian(), r.gaussian()) * 0.03
                f.update(gyro: g, accel: a, dt: 0.001)
                if i % 10000 == 0 {
                    let fwd = f.q.act(SIMD3(0, 0, -1)); let trueYaw = sway * sin(2 * .pi * 0.25 * t)
                    yaw = atan2(-fwd.x, -fwd.z) * 180 / .pi
                    print(String(format: "DBG sway %.1f t=%4.0f bias err (°/s) %+.3f %+.3f %+.3f  yaw err %+.2f°  still %.1f  tremorRatio %.2f", sway, t,
                                 (f.bias.x - b.x) * 57.3, (f.bias.y - b.y) * 57.3, (f.bias.z - b.z) * 57.3, yaw - trueYaw, f.stillFor, f.tremorRatio))
                }
            }
        }
    }
}

@Suite struct ESKFDeskDebug {
    @Test func deskBiasTrace() {
        guard ProcessInfo.processInfo.environment["ESKF_DEBUG"] != nil else { return }
        let kind: MotionScenario.Kind = ProcessInfo.processInfo.environment["ESKF_DEBUG"] == "car" ? .car : .desk
        let truth = MotionScenario(kind: kind, duration: 120).generate()
        for eskf in [false, true] {
            var c = PipelineConfig()
            c.tuning.useESKF = eskf
            c.vehicleMode = kind == .car
            if eskf {
                PipelineSimulator.debugTrackerTrace = { t, tr in
                    guard t < 4.5 else { return }
                    let d = tr.restDiagnostics
                    print(String(format: "DBG rest t=%.2f ratio %.2f jitter %.2f°/s floor %.2f°/s still %.2f s", t, d.ratio, d.jitter, d.floor, d.still))
                }
            }
            PipelineSimulator.debugBiasTrace = { t, trueB, est in
                let e = (est - trueB) * 57.2958
                print(String(format: "DBG %@ t=%4.0f bias err °/s  x %+.3f  y %+.3f  z %+.3f", eskf ? "eskf  " : "mahony", t, e.x, e.y, e.z))
            }
            _ = PipelineSimulator.run(truth: truth, config: c)
        }
        PipelineSimulator.debugBiasTrace = nil
        PipelineSimulator.debugTrackerTrace = nil
    }
}

@Suite struct RecordingFormatTests {
    @Test func readsTemperatureColumnAndOldFormat() throws {
        let dir = FileManager.default.temporaryDirectory
        let url = dir.appendingPathComponent("rec-\(UUID().uuidString).txt")
        var lines = ""
        for i in 0..<300 {
            let t = Double(i) * 0.001
            // new format (9 fields) for half, old format (8 fields) for the rest
            lines += i % 2 == 0 ? String(format: "h %.6f 0 0 0 0 -9.8 0 %.2f\n", t, 35.5) : String(format: "h %.6f 0 0 0 0 -9.8 0\n", t)
        }
        try lines.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let rec = try RecordingReplay.load(path: url.path)
        #expect(rec.events.count == 300)
        #expect(rec.events[0].temperature == 35.5)
        #expect(rec.events[1].temperature == 30)
    }
}

@Suite struct LevelTests {
    /// Glasses whose sensor is mounted 6° pitched and 3° rolled relative to the displays: after "Level now"
    /// with the head level, the rendered view is level.
    @Test func levelNowRemovesMountingTilt() {
        let t = HeadTracker(axisMap: .identity)
        let mounting = HeadTracker.levelRotation(pitch: 6, roll: 3)
        let g = SIMD3<Double>(0, 9.80665, 0)
        let fBody = mounting.inverse.act(g)                   // sensor tilted by the mounting
        var ts: UInt64 = 1_000_000
        for _ in 0..<3000 { ts += 1_000_000; t.ingest(ImuSample(timestampNs: ts, gyro: .zero, accel: SIMD3<Float>(fBody)), hostTime: Double(ts) * 1e-9) }
        let c = t.levelCorrectionForCurrentPose()!
        t.setLevel(pitch: c.pitch, roll: c.roll)
        for _ in 0..<10 { ts += 1_000_000; t.ingest(ImuSample(timestampNs: ts, gyro: .zero, accel: SIMD3<Float>(fBody)), hostTime: Double(ts) * 1e-9) }
        let q = t.pose(at: Double(ts) * 1e-9).pose.orientation
        let fwd = q.act(SIMD3(0, 0, -1)), up = q.act(SIMD3(0, 1, 0))
        #expect(abs(fwd.y) < 0.002, "pitch residual \(asin(fwd.y) * 57.3)°")
        #expect(abs(up.x) < 0.002, "roll residual \(asin(up.x) * 57.3)°")
    }
}

@Suite struct HostRenderTests {
    static let golden: [String: String] = {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/hostrender-golden.txt")
        var out: [String: String] = [:]
        for line in (try? String(contentsOf: url, encoding: .utf8))?.split(separator: "\n") ?? [] {
            let p = line.split(separator: " ")
            if p.count == 2 { out[String(p[0])] = String(p[1]) }
        }
        return out
    }()
    static func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }
    let q = SIMD4<Float>(0.0123, -0.4567, 0.0089, 0.8895)

    @Test func poseMessageMatchesReference() {
        #expect(Self.hex(HostRender.poseMessage(q, timestampNs: 123_456_789_012_345)) == Self.golden["pose"])
    }

    @Test func recordPayloadMatchesReference() {
        #expect(Self.hex(HostRender.payload(q, tanX: 0.3855, tanY: 0.2409375, poseNs: 987_654_321, frame: 42, named: true)) == Self.golden["payload_named"])
        #expect(Self.hex(HostRender.payload(SIMD4(0, 0, 0, 1), tanX: 0.3855, tanY: 0.2409375, poseNs: 0, frame: 7, named: false)) == Self.golden["payload_unnamed"])
    }

    @Test func pixelCodeMatchesReferenceAndDecodes() throws {
        let p = HostRender.payload(q, tanX: 0.3855, tanY: 0.2409375, poseNs: 987_654_321, frame: 42, named: true)
        let row = try #require(HostRender.bits(for: p, width: 1920))
        #expect(row.map { String($0) }.joined() == Self.golden["row"])
        #expect(HostRender.decode(bits: row) == p)
        var broken = row; broken[40] ^= 1
        #expect(HostRender.decode(bits: broken) == nil)
        let bgra = try #require(HostRender.recordRow(q, tanX: 0.3855, tanY: 0.2409375, poseNs: 1, frame: 1, named: true, width: 1920))
        #expect(bgra.count == 1920 * 4 && Set(bgra).isSubset(of: [0, 255]))
    }

    @Test func controlMessages() {
        let lsr = HostRender.lateWarpMessage()
        #expect(Self.hex(lsr) == "2af800000028" + "2000000000000000" + String(repeating: "00", count: 20) + "08000000" + "00cd000000021802")
        let hb = HostRender.heartbeat(hostNs: 0x0102030405060708)
        #expect(hb.count == 6 + 33 && hb[0] == 0x27 && hb[1] == 0x10 && hb[5] == 33 && hb[6] == 1 && hb[7] == 0x08 && hb[14] == 0x01)
    }

    @Test func displayRotationFromCalibration() throws {
        // Displays pitched down 13° about the camera x axis (camera axes: x right, y down, z forward).
        let h = 13.0 * .pi / 180 / 2
        let json = #"{"display":{"target_type":"IMU","target_q_left_display":[\#(sin(h)),0,0,\#(cos(h))],"target_q_right_display":[\#(-sin(h)),0,0,\#(-cos(h))]}}"#
        let d = try #require(HostRender.displayRotation(fromCalibration: Data(json.utf8)))
        #expect(abs(d.x - sin(h)) < 1e-9 && abs(d.w - cos(h)) < 1e-9)          // the sign flip of one eye is undone
        // In render axes (y up, z back) a rotation about x keeps its axis: the camera forward tilts by 13°.
        let q = HeadTracker.renderMount(fromDisplayToIMU: d)
        let f = q.act(SIMD3<Double>(0, 0, -1))
        #expect(abs(abs(asin(f.y)) * 180 / .pi - 13) < 1e-6)
        // A camera-axes rotation about y (yaw, y down) becomes a render rotation about y up with the opposite sign.
        let yaw = HeadTracker.renderMount(fromDisplayToIMU: SIMD4(0, sin(0.1), 0, cos(0.1)))
        let cameraFwd = simd_quatd(ix: 0, iy: sin(0.1), iz: 0, r: cos(0.1)).act(SIMD3<Double>(0, 0, 1))      // camera axes
        let renderFwd = yaw.act(SIMD3<Double>(0, 0, -1))
        #expect(abs(cameraFwd.x - renderFwd.x) < 1e-9)                            // same physical direction (x right in both)
    }

    @Test func temperatureTableMovesTheBias() throws {
        let json = #"{"IMU":{"device_1":{"gyro_bias_temp_data":[{"temp":40,"bias":[0.002,0,0]},{"temp":30,"bias":[0.001,0,0]}]}}}"#
        let table = try #require(HostRender.gyroTemperatureTable(fromCalibration: Data(json.utf8)))
        #expect(table.map(\.t) == [30, 40])
        var f = OrientationESKF()
        f.temperatureTable = table.map { ($0.t, $0.bias) }
        f.update(gyro: .zero, accel: SIMD3(0, 9.80665, 0), dt: 0.001, temperature: 30)
        f.seedBias(SIMD3(0.005, 0, 0))
        f.update(gyro: .zero, accel: SIMD3(0, 9.80665, 0), dt: 0.001, temperature: 30)
        f.update(gyro: .zero, accel: SIMD3(0, 9.80665, 0), dt: 0.001, temperature: 35)
        #expect(abs(f.bias.x - 0.0055) < 1e-9, "the table's change (0.0005) is added to the measured offset: \(f.bias.x)")
    }

    @Test func screenSizeFloats() {
        #expect(HostRender.floatSetBody(1) == [0x1A, 0x05, 0x0D, 0x00, 0x00, 0x80, 0x3F])
        // Reply 22 07 08 00 15 <1.3f>: status 0, field 2 = 1.3.
        let reply: [UInt8] = [0x22, 0x07, 0x08, 0x00, 0x15] + withUnsafeBytes(of: Float(1.3).bitPattern.littleEndian, Array.init)
        #expect(HostRender.floatField2(reply) == 1.3)
        #expect(HostRender.floatField2([0x22, 0x02, 0x08, 0x00]) == nil)
    }

    @Test func calibrationAndFirmware() {
        let json = #"{"display":{"resolution":[1920,1080],"k_left_display":[2490.0,0,960],"k_right_display":[2490.4,0,960]}}"#
        let t = HostRender.tanX(fromCalibration: Data(json.utf8))
        #expect(t != nil && abs(t! - 960 / 2490.2) < 1e-9)
        #expect(HostRender.tanX(fromCalibration: Data("{}".utf8)) == nil)
        #expect(HostRender.firmwareSupportsHostRender("2.1.0.20261101"))
        #expect(HostRender.firmwareSupportsHostRender("2.3.1"))
        #expect(!HostRender.firmwareSupportsHostRender("1.8.1.20260318103929"))
        #expect(!HostRender.firmwareSupportsHostRender("2.0.9"))
    }
}

/// Turning side to side, the IMU swings about the neck: its accelerometer sees ω²r and αr on top of gravity
/// (false tilt). A filter that trusts gravity then rolls/pitches the world as the head turns ("screens rotate
/// side to side"). XREAL gates and yaw-strips its gravity updates; so do we.
@Suite struct TurnTiltTests {
    static func worstTilt(gating: Bool) -> Double {
        var cfg = OrientationESKF.Config()
        cfg.xrealGating = gating
        var f = OrientationESKF(config: cfg)
        let r = SIMD3<Double>(0, -0.10, 0.08)                     // IMU relative to the neck pivot (below… behind is +z)
        let dt = 0.001, amp = 30.0 * .pi / 180, w0 = 2 * Double.pi * 1.0
        var worst = 0.0
        for _ in 0..<2_000 { f.update(gyro: .zero, accel: SIMD3(0, 9.80665, 0), dt: dt) }   // 2 s at rest first
        for i in 0..<20_000 {                                      // then 20 s of turning ±30° at 1 Hz
            let t = Double(i) * dt
            let yaw = amp * sin(w0 * t), rate = amp * w0 * cos(w0 * t), acc = -amp * w0 * w0 * sin(w0 * t)
            let q = simd_quatd(angle: yaw, axis: SIMD3(0, 1, 0))
            let wv = SIMD3(0, rate, 0), av = SIMD3(0, acc, 0)
            // Specific force at the IMU (world): gravity reaction + centripetal + tangential, into the body frame.
            let rw = q.act(r)
            let aWorld = SIMD3<Double>(0, 9.80665, 0) + simd_cross(av, rw) + simd_cross(wv, simd_cross(wv, rw))
            f.update(gyro: SIMD3(0, rate, 0), accel: q.inverse.act(aWorld), dt: dt)
            if t > 2 {
                let up = f.q.act(SIMD3<Double>(0, 1, 0))           // where the filter thinks body-up is, vs true up
                let trueUp = q.act(SIMD3<Double>(0, 1, 0))
                worst = max(worst, acos(min(1, simd_dot(up, trueUp))) * 180 / .pi)
            }
        }
        return worst
    }

    @Test func turningDoesNotTiltTheWorld() {
        let with = Self.worstTilt(gating: true), without = Self.worstTilt(gating: false)
        print(String(format: "worst tilt while turning: %.3f° with XREAL gating, %.3f° without", with, without))
        #expect(with < 0.05, "tilt \(with)°")
    }
}

@Suite struct SphereGridTests {
    let a: (ScreenPlacement) -> Double = { _ in 9.0 / 16 }

    @Test func spherePatchIsAtOneDistanceAndRoundTrips() throws {
        let s = ScreenPlacement(source: .mainDisplay, yaw: 25, pitch: 15, distance: 1.5, widthDegrees: 40, curvature: 1)
        for v in s.mesh(aspect: 9.0 / 16) {
            #expect(abs(simd_length(SIMD3<Float>(v.position.x, v.position.y, v.position.z)) - 1.5) < 1e-5)
        }
        let p = s.surfacePoint(dx: 12, dy: -5)
        let hit = try #require(s.project(simd_normalize(p), aspect: 9.0 / 16))
        #expect(abs(hit.dx - 12) < 1e-9 && abs(hit.dy + 5) < 1e-9)
        #expect(abs(s.heightDegrees(aspect: 9.0 / 16) - 22.5) < 1e-12)
    }

    @Test func snapsEdgeToEdgeInARow() {
        let left = ScreenPlacement(source: .mainDisplay, yaw: 0, widthDegrees: 40)
        let moving = ScreenPlacement(source: .virtual(0), yaw: 43.5, pitch: 1.2, widthDegrees: 40)
        let s = LayoutSnap.snapMove(moving, others: [left], aspect: a)
        #expect(abs(s.yaw - 40) < 1e-9, "edge to edge: \(s.yaw)")
        #expect(abs(s.pitch) < 1e-9, "same row: \(s.pitch)")
    }

    @Test func stacksAboveInAColumnAndFallsBackToTheGrid() {
        let below = ScreenPlacement(source: .mainDisplay, yaw: 0, widthDegrees: 40)        // 22.5° tall
        let moving = ScreenPlacement(source: .virtual(0), yaw: 2.5, pitch: 25.5, widthDegrees: 40)
        let s = LayoutSnap.snapMove(moving, others: [below], aspect: a)
        #expect(abs(s.yaw) < 1e-9 && abs(s.pitch - 22.5) < 1e-9, "\(s.yaw) \(s.pitch)")      // 11.25 + 11.25
        let far = LayoutSnap.snapMove(ScreenPlacement(source: .virtual(0), yaw: 97.4, pitch: -31.6), others: [below], aspect: a)
        #expect(far.yaw == 97 && far.pitch == -32)
    }
}

@Suite struct TemplateTests {
    @Test func gridSlotsDoNotOverlapAndCentreIsStraightAhead() {
        let t = SpaceTemplate.grid3x3
        #expect(t.slots.count == 9)
        #expect(t.slots[4].yaw == 0 && t.slots[4].pitch == 0)
        for i in t.slots.indices { for j in t.slots.indices where i < j {
            let a = t.slots[i], b = t.slots[j]
            let apartX = abs(a.yaw - b.yaw) >= (a.angularWidth + b.angularWidth) / 2 - 1e-9
            let apartY = abs(a.pitch - b.pitch) >= (a.heightDegrees + b.heightDegrees) / 2 - 1e-9
            #expect(apartX || apartY, "slots \(i) and \(j) overlap")
        } }
    }

    @Test func dropsIntoTheSlotUnderThePointerAndFitsPortrait() throws {
        let t = SpaceTemplate.grid3x3
        let right = try #require(t.slot(at: 41, pitch: -3))
        #expect(right == 5)
        #expect(t.slot(at: 0, pitch: 80) == nil)
        let item = ScreenPlacement(source: .virtual(0), yaw: 7, pitch: 9, widthDegrees: 50)
        let landscape = t.place(item, inSlot: 5, aspect: 9.0 / 16)
        #expect(landscape.yaw == t.slots[5].yaw && landscape.pitch == 0 && landscape.widthDegrees == 36 && landscape.slot == 5)
        #expect(landscape.curvature == 0)
        let portrait = t.place(item, inSlot: 5, aspect: 16.0 / 9)
        #expect(abs(portrait.heightDegrees(aspect: 16.0 / 9) - t.slots[5].heightDegrees) < 1e-6)
        #expect(t.freeSlot(among: [landscape]) == 4)
        let centre = t.place(item, inSlot: 4, aspect: 9.0 / 16)
        #expect([3, 5].contains(t.freeSlot(among: [centre])!), "beside the centre before above or below")
    }
}

@Suite struct SpatialArrangementTests {
    func item(_ k: Int, _ yaw: Double, _ pitch: Double) -> SpatialArrangement.Item {
        .init(key: k, yaw: yaw, pitch: pitch, heightDegrees: 20, size: CGSize(width: 1920, height: 1080))
    }

    @Test func gridMirrorsTheSpace() {
        // 3x3: keys row-major from top-left; the centre (4) is the anchor at the origin.
        var items: [SpatialArrangement.Item] = []
        for r in 0..<3 { for c in 0..<3 { items.append(item(r * 3 + c, Double(c - 1) * 38, Double(1 - r) * 22)) } }
        let o = SpatialArrangement.plan(items, anchorKey: 4)
        #expect(o[4] == CGPoint(x: 0, y: 0))
        #expect(o[5] == CGPoint(x: 1920, y: 0))       // right of centre: touching on the right
        #expect(o[3] == CGPoint(x: -1920, y: 0))
        #expect(o[1] == CGPoint(x: 0, y: -1080))      // above: touching on top
        #expect(o[7] == CGPoint(x: 0, y: 1080))
        #expect(o[0] == CGPoint(x: -1920, y: -1080))
    }

    @Test func mixedSizesStillTouch() {
        var a = item(0, 0, 0); a.size = CGSize(width: 1728, height: 1117)   // MacBook in the middle
        let b = item(1, 40, 0), c = item(2, 0, 24)                         // right, and above
        let o = SpatialArrangement.plan([a, b, c], anchorKey: 0)
        #expect(o[0] == CGPoint(x: 0, y: 0))
        #expect(o[1]!.x == 1728)                                            // touching the MacBook's right edge
        #expect(o[2]!.y + 1080 == o[0]!.y)                                  // directly above, touching
    }

    @Test func aloneInARowItSitsUnderItsColumn() {
        // Centre-left and centre in the middle row, one item bottom-left: it goes under centre-left.
        let o = SpatialArrangement.plan([item(0, -38, 0), item(1, 0, 0), item(2, -38, -22)], anchorKey: 1)
        #expect(o[0] == CGPoint(x: -1920, y: 0))
        #expect(o[2] == CGPoint(x: -1920, y: 1080))
    }

    @Test func rowsLineUpThroughTheirNeighbours() {
        // Top-right only, a middle row centre + right, bottom-right only: both line up under/over the right.
        let o = SpatialArrangement.plan([item(0, 0, 0), item(1, 38, 0), item(2, 38, 22), item(3, 38, -22)], anchorKey: 0)
        #expect(o[2] == CGPoint(x: 1920, y: -1080))
        #expect(o[3] == CGPoint(x: 1920, y: 1080))
    }
}


/// Flat panels facing the viewer, one panel-angle apart, share an edge exactly ("parallel, together").
@Suite struct FacetTests {
    @Test func neighboursInTheGridShareEdges() {
        let t = SpaceTemplate.grid3x3
        func flat(_ i: Int) -> ScreenPlacement {
            t.place(ScreenPlacement(source: .virtual(i), distance: 1.5), inSlot: i, aspect: 9.0 / 16)
        }
        let centre = flat(4), right = flat(5), above = flat(1)
        let h = centre.widthDegrees / 2, v = centre.heightDegrees(aspect: 9.0 / 16) / 2
        // The centre's right edge and the right panel's left edge are the same line in space.
        for dy in [-v, 0, v] {
            let a = centre.surfacePoint(dx: h, dy: dy), b = right.surfacePoint(dx: -h, dy: dy)
            #expect(simd_distance(a, b) < 1e-3, "right edge at dy \(dy): \(simd_distance(a, b)) m apart")
        }
        // The centre's top edge and the upper panel's bottom edge.
        for dx in [-h, 0, h] {
            let a = centre.surfacePoint(dx: dx, dy: v), b = above.surfacePoint(dx: dx, dy: -v)
            #expect(simd_distance(a, b) < 1e-3, "top edge at dx \(dx): \(simd_distance(a, b)) m apart")
        }
    }
}

/// Items never end up on top of one another.
@Suite struct NoOverlapTests {
    let aspect: (ScreenPlacement) -> Double = { _ in 9.0 / 16 }
    func panel(_ yaw: Double, _ pitch: Double, width: Double = 36) -> ScreenPlacement {
        ScreenPlacement(source: .virtual(0), yaw: yaw, pitch: pitch, distance: 1.5, widthDegrees: width, curvature: 0)
    }

    @Test func neighboursInTheGridDontOverlap() {
        let t = SpaceTemplate.grid3x3
        let a = t.place(panel(0, 0), inSlot: 4, aspect: 9.0 / 16), b = t.place(panel(0, 0), inSlot: 5, aspect: 9.0 / 16)
        #expect(!LayoutSnap.overlaps(a, b, aspect: aspect))
        #expect(LayoutSnap.overlaps(a, panel(10, 5), aspect: aspect))
    }

    @Test func untaggedItemsStillFillTheirSlot() {
        // A screen sitting in the centre without a slot tag: the centre is not offered as empty.
        let t = SpaceTemplate.grid3x3
        var centre = t.place(panel(0, 0), inSlot: 4, aspect: 9.0 / 16)
        centre.slot = nil
        let open = t.openSlots(among: [centre], aspect: aspect)
        #expect(!open.contains(4))
        #expect(open.count == 8)
        #expect([3, 5].contains(open.first!))                    // beside it at eye level first
    }

    @Test func aMoveOntoAnotherSlidesToTheNearestEmptySpot() {
        let t = SpaceTemplate.grid3x3
        let centre = t.place(panel(0, 0), inSlot: 4, aspect: 9.0 / 16)
        let moved = panel(20, 0)
        let slid = LayoutSnap.nearestFree(moved, among: [centre], aspect: aspect)!
        #expect(!LayoutSnap.overlaps(slid, centre, aspect: aspect))
        #expect(abs(slid.yaw - t.slots[5].yaw) < 0.01)            // pushed out to the right, edge to edge
    }
}

@Suite struct DeskMigrationTests {
    @Test func windowItemsMoveToTheDeskAndScreensRenumber() {
        let w = WindowBinding(bundleID: "a", appName: "A", title: "t")
        let l = SpaceLayoutPreset(name: "x", screens: [
            ScreenPlacement(source: .mainDisplay),
            ScreenPlacement(source: .virtual(0), window: w),
            ScreenPlacement(source: .virtual(1)),
            ScreenPlacement(source: .virtual(2), window: w),
            ScreenPlacement(source: .virtual(3)),
        ]).migratingWindowsToDesk()
        #expect(l.screens.map(\.source) == [.mainDisplay, .window, .virtual(0), .window, .virtual(1)])
        #expect(l.virtualCount == 2)
    }
}

@Suite struct NineGridTests {
    @Test func theMacInTheMiddleAndEightAround() {
        let l = NineGrid.layout(macSize: CGSize(width: 1728, height: 1117))
        #expect(l.virtualCount == 8)
        #expect(l.screens.count == 9)
        #expect(l.screens[4].source == .mainDisplay && abs(l.screens[4].yaw) < 1e-9 && abs(l.screens[4].pitch) < 1e-9)
        #expect(l.screens.filter { $0.source != .mainDisplay }.allSatisfy { $0.resolution == VirtualResolution(width: 1728, height: 1118, hiDPI: false) })
        // Right and upper neighbours share the Mac screen's edges.
        let a = 1117.0 / 1728
        let m = l.screens[4], right = l.screens[5], up = l.screens[1]
        let h = m.widthDegrees / 2, v = m.heightDegrees(aspect: a) / 2
        #expect(simd_distance(m.surfacePoint(dx: h, dy: 0), right.surfacePoint(dx: -h, dy: 0)) < 1e-3)
        #expect(simd_distance(m.surfacePoint(dx: 0, dy: v), up.surfacePoint(dx: 0, dy: -v)) < 1e-3)
    }

    @Test func macArrangementIsTheSameGrid() {
        let main = CGRect(x: 0, y: 0, width: 1728, height: 1117), cell = CGSize(width: 1728, height: 1118)
        let o = GridArrangement.origins(main: main, cell: cell, glasses: CGSize(width: 1920, height: 1200))
        #expect(o.cells[4] == .zero)
        #expect(o.cells[3] == CGPoint(x: -1728, y: 0) && o.cells[5] == CGPoint(x: 1728, y: 0))
        #expect(o.cells[1] == CGPoint(x: 0, y: -1118) && o.cells[7] == CGPoint(x: 0, y: 1117))
        #expect(o.cells[0] == CGPoint(x: -1728, y: -1118) && o.cells[8] == CGPoint(x: 1728, y: 1117))
        #expect(o.glasses == CGPoint(x: 0, y: 1117 + 1118))
    }
}
