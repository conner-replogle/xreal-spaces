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
