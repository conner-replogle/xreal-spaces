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
    @Test func twoScreensAreSymmetric() {
        let l = ScreenLayout()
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
        // Front edge up (raw gyro -x) tilts the screen-side down: render rotation about +x is negative.
        #expect(MacIMU.gyro(raw: SIMD3(-65536, 0, 0)).x < 0)
    }

    @Test func yawFromTiltedDevice() {
        var v = VehicleYawEstimator()
        // Device tilted 30° about x; vehicle turns left at 20°/s about world up for 3 s.
        let tilt = simd_quatd(angle: 30 * .pi / 180, axis: SIMD3(1, 0, 0))
        let upBody = tilt.inverse.act(SIMD3(0, 1, 0))
        let rate = 20 * Double.pi / 180
        for _ in 0..<3000 { v.update(gyro: upBody * 0, accel: upBody * g, dt: 0.001) }   // settle gravity
        for _ in 0..<3000 { v.update(gyro: upBody * rate, accel: upBody * g, dt: 0.001) }
        #expect(abs(v.yaw - 60 * .pi / 180) < 0.02)
    }

    @Test func vehicleTurnIsCancelled() {
        let t = HeadTracker(axisMap: .identity)
        var ts: UInt64 = 1_000_000
        var carYaw = 0.0
        let rate = 30 * Double.pi / 180
        for i in 0..<3000 {
            ts += 1_000_000
            // Car (and head with it) turns left; head does not move relative to the car.
            let turning = i > 100
            if turning { carYaw += rate * 0.001 }
            t.setVehicleYaw(carYaw, rate: turning ? rate : 0)
            t.ingest(ImuSample(timestampNs: ts, gyro: SIMD3(0, turning ? Float(rate) : 0, 0), accel: SIMD3(0, Float(g), 0)), hostTime: Double(ts) * 1e-9)
        }
        let fwd = t.pose(at: 0).pose.orientation.act(Frame.forward)
        #expect(simd_distance(fwd, Frame.forward) < 0.01)   // still looking at the screens
    }

    @Test func travelModeRecenters() {
        let t = HeadTracker(axisMap: .identity)
        t.setFollow(timeConstant: 2)
        var ts: UInt64 = 1_000_000
        func feed(_ gy: Float, _ n: Int) {
            for _ in 0..<n { ts += 1_000_000; t.ingest(ImuSample(timestampNs: ts, gyro: SIMD3(0, gy, 0), accel: SIMD3(0, Float(g), 0)), hostTime: Double(ts) * 1e-9) }
        }
        feed(0, 10)
        feed(Float.pi / 4, 1000)                       // turn 45° left and stay
        let after = HeadTracker.yaw(of: t.pose(at: 0).pose.orientation)
        feed(0, 15000)                                 // 15 s later the screens followed
        let later = HeadTracker.yaw(of: t.pose(at: 0).pose.orientation)
        #expect(after > 0.3)
        #expect(abs(later) < 0.01)
    }
}

/// `MAC_REPLAY=/path/mac_motion.txt swift test --filter MacReplay` (lines: "t a|g x y z").
@Suite struct MacReplayTests {
    @Test func replayMacCapture() throws {
        guard let path = ProcessInfo.processInfo.environment["MAC_REPLAY"] else { return }
        var v = VehicleYawEstimator()
        var accel = SIMD3<Double>(0, 9.8, 0)
        var lastT: Double?
        var nextPrint = 0.0
        var t0: Double?
        for line in try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n") {
            let f = line.split(separator: " ")
            guard f.count == 5, let t = Double(f[0]), let x = Int32(f[2]), let y = Int32(f[3]), let z = Int32(f[4]) else { continue }
            if t0 == nil { t0 = t }
            if f[1] == "a" { accel = MacIMU.accel(raw: SIMD3(x, y, z)); continue }
            if let l = lastT { v.update(gyro: MacIMU.gyro(raw: SIMD3(x, y, z)), accel: accel, dt: t - l) }
            lastT = t
            if t - t0! >= nextPrint {
                nextPrint += 1
                print(String(format: "t=%4.1f vehicle yaw %+7.1f° rate %+6.1f°/s up %+.2f %+.2f %+.2f", t - t0!, v.yaw * 180 / .pi, v.yawRate * 180 / .pi, v.up.x, v.up.y, v.up.z))
            }
        }
    }
}
