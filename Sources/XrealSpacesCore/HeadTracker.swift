import Foundation
import simd

/// A head orientation at a point in time, ready for rendering.
public struct HeadPose: Sendable {
    /// Rotates head-frame vectors into the (recentered) world frame.
    public var orientation: simd_quatd
    /// Angular velocity in body frame, rad/s (bias-corrected).
    public var angularVelocity: SIMD3<Double>
    public static let identity = HeadPose(orientation: simd_quatd(ix: 0, iy: 0, iz: 0, r: 1), angularVelocity: .zero)

    /// Extrapolates the orientation `dt` seconds ahead assuming constant angular velocity.
    public func predicted(by dt: Double) -> simd_quatd {
        let speed = simd_length(angularVelocity)
        guard dt > 0, speed > 1e-6 else { return orientation }
        return simd_normalize(orientation * simd_quatd(angle: speed * dt, axis: angularVelocity / speed))
    }
}

/// Thread-safe sensor fusion: raw IMU samples in, recentered head pose out.
public final class HeadTracker: @unchecked Sendable {
    public struct Stats: Sendable {
        public var sampleRate: Double = 0
        public var gyroBias = SIMD3<Double>.zero
        public var isStill = false
        public var biasCalibrated = false
        public var lastAccel = SIMD3<Double>.zero
        public var lastGyro = SIMD3<Double>.zero
        public var samples = 0
    }

    private let lock = NSLock()
    private var filter = OrientationFilter()
    private var biasEstimator = GyroBiasEstimator()
    private var axisMap: AxisMap
    private var lastTimestampNs: UInt64?
    private var lastHostTime: Double = 0
    private var referenceYaw = 0.0
    private var needsRecenter = true
    // Vehicle compensation (head relative to the MacBook), slow follow, smoothing.
    private var vehicleEnabled = false
    private var relative = RelativeOrientationFilter()
    private var mount = MountEstimator()
    private var carBias = GyroBiasEstimator()
    private var carGyro = SIMD3<Double>.zero
    private var carAccel = SIMD3<Double>(0, 9.80665, 0)
    private var carHostTime = -1.0
    private var lastCarHostTime: Double?
    private var carGyroFiltered = SIMD3<Double>.zero
    /// Integrated vehicle heading about true vertical, radians (positive = turned left).
    private var carHeading = 0.0
    /// Low-pass cutoff for the vehicle rotation, Hz (removes taps/typing on the laptop).
    private var carCutoffHz = 6.0
    private var followTimeConstant: Double?
    private var smoother: OrientationSmoother?
    private var usingVehicle = false
    /// Angular velocity averaged over a few ms, used only for prediction (single samples are noisy).
    private var predictionRate = SIMD3<Double>.zero
    private var current = HeadPose.identity
    private var stats = Stats()
    private var rateWindowStart: Double = 0
    private var rateWindowCount = 0

    public init(axisMap: AxisMap = .xrealOne) {
        self.axisMap = axisMap
    }

    public func setAxisMap(_ map: AxisMap) {
        lock.withLock { axisMap = map }
    }

    /// Feed one sample. `hostTime` is the receive time in seconds (CACurrentMediaTime clock).
    public func ingest(_ s: ImuSample, hostTime: Double) {
        lock.withLock {
            var dt = 0.001
            if let last = lastTimestampNs, s.timestampNs > last {
                dt = Double(s.timestampNs - last) * 1e-9
            }
            // Guard against timestamp glitches / reconnects.
            if dt <= 0 || dt > 0.05 { dt = 0.001 }
            lastTimestampNs = s.timestampNs
            let rawG = SIMD3<Double>(Double(s.gyro.x), Double(s.gyro.y), Double(s.gyro.z))
            let rawA = SIMD3<Double>(Double(s.accel.x), Double(s.accel.y), Double(s.accel.z))
            let gyro = axisMap.gyro * rawG
            let accel = axisMap.accel * rawA
            let w = biasEstimator.process(gyro: gyro, accel: accel, dt: dt)
            filter.update(gyro: w, accel: accel, dt: dt)

            // Base orientation: head relative to the car (vehicle mode with fresh MacBook data) or to the world.
            let carFresh = vehicleEnabled && hostTime - carHostTime < 0.25
            var base = filter.orientation
            var rate = w
            if carFresh {
                relative.update(headGyro: w, headAccel: accel, carGyro: carGyro, carAccel: carAccel, dt: dt)
                if relative.isInitialized {
                    base = simd_normalize(mount.levelling * relative.q)
                    rate = relative.relativeRate(headGyro: w, carGyro: carGyro)
                }
            }
            if carFresh != usingVehicle {
                // Frames differ between world and vehicle references: re-anchor on switch.
                usingVehicle = carFresh
                needsRecenter = true
                smoother?.reset()
            }

            let headYaw = Self.yaw(of: base)
            if needsRecenter && filter.isInitialized {
                referenceYaw = headYaw
                needsRecenter = false
                smoother?.reset()
            } else if let tau = followTimeConstant, tau > 0 {
                referenceYaw += Self.wrap(headYaw - referenceYaw) * min(1, dt / tau)
            }
            let reference = simd_quatd(angle: referenceYaw, axis: Frame.up)
            var oriented = simd_normalize(reference.inverse * base)
            if smoother != nil {
                oriented = smoother!.filter(oriented, speed: simd_length(rate), dt: dt)
            }
            predictionRate += (rate - predictionRate) * min(1, dt / 0.006)
            current = HeadPose(orientation: oriented, angularVelocity: predictionRate)
            lastHostTime = hostTime

            stats.samples += 1
            stats.lastAccel = accel
            stats.lastGyro = w
            stats.gyroBias = biasEstimator.bias
            stats.isStill = biasEstimator.isStill
            stats.biasCalibrated = biasEstimator.hasEstimate
            rateWindowCount += 1
            if hostTime - rateWindowStart >= 1 {
                if rateWindowStart > 0 { stats.sampleRate = Double(rateWindowCount) / (hostTime - rateWindowStart) }
                rateWindowStart = hostTime
                rateWindowCount = 0
            }
        }
    }

    /// Feed one MacBook IMU sample (render convention, gyro rad/s, specific force m/s²).
    public func ingestCar(gyro: SIMD3<Double>, accel: SIMD3<Double>, hostTime: Double) {
        lock.withLock {
            let dt = lastCarHostTime.map { min(max(hostTime - $0, 0), 0.1) } ?? 0.01
            lastCarHostTime = hostTime
            let w = carBias.process(gyro: gyro, accel: accel, dt: dt)
            let tau = 1 / (2 * .pi * carCutoffHz)
            carGyroFiltered += (w - carGyroFiltered) * min(1, dt / (tau + dt))
            carGyro = carGyroFiltered
            // Ignore rates below 0.5°/s: at rest the gyro's residual drift would otherwise add up to
            // phantom "turns". Real car turns are well above this.
            let turnRate = simd_dot(carGyro, mount.up)
            if abs(turnRate) > 0.5 * .pi / 180 { carHeading += turnRate * dt }
            carAccel = accel
            mount.update(carAccel: accel, carGyro: carGyro, dt: dt)
            carHostTime = hostTime
        }
    }

    public func setCarRotationCutoff(hz: Double) {
        lock.withLock { carCutoffHz = max(0.2, hz) }
    }

    /// Vehicle mode: render the head relative to the MacBook (all axes) when its data is fresh.
    public func setVehicleMode(_ on: Bool) {
        lock.withLock {
            vehicleEnabled = on
            relative.reset()
            mount = MountEstimator()
            lastCarHostTime = nil
            carHostTime = -1
        }
    }

    /// Jitter smoothing (One-Euro on orientation); nil = off.
    public func setSmoothing(minCutoff: Double?, beta: Double = 4) {
        lock.withLock { smoother = minCutoff.map { OrientationSmoother(minCutoff: $0, beta: beta) } }
    }

    /// Vehicle heading from the MacBook IMU (radians, positive = left), for glasses-anchored recentering.
    public var vehicleHeading: Double { lock.withLock { carHeading } }

    public var carStats: (calibrated: Bool, mountUp: SIMD3<Double>, active: Bool) {
        lock.withLock { (carBias.hasEstimate, mount.up, usingVehicle) }
    }

    /// Slowly re-center yaw toward the current heading with this time constant (seconds); nil = off.
    public func setFollow(timeConstant: Double?) {
        lock.withLock { followTimeConstant = timeConstant }
    }

    /// Re-anchor the screens in front of the current gaze direction (yaw only, keeps the horizon level).
    public func recenter() {
        lock.withLock { needsRecenter = true }
    }

    public func resetFusion() {
        lock.withLock {
            filter.reset()
            relative.reset()
            smoother?.reset()
            lastTimestampNs = nil
            needsRecenter = true
        }
    }

    /// Pose predicted for `targetHostTime`; prediction horizon is capped at `maxPrediction`.
    public func pose(at targetHostTime: Double, maxPrediction: Double = 0.05) -> (pose: HeadPose, predicted: simd_quatd, age: Double) {
        lock.withLock {
            let age = max(0, targetHostTime - lastHostTime)
            return (current, current.predicted(by: min(age, maxPrediction)), age)
        }
    }

    public var currentStats: Stats { lock.withLock { stats } }

    /// Rotation about world-up that matches `q`'s heading.
    public static func yawOnly(_ q: simd_quatd) -> simd_quatd {
        simd_quatd(angle: yaw(of: q), axis: Frame.up)
    }

    /// Heading of `q`, radians, positive = turned left.
    public static func yaw(of q: simd_quatd) -> Double {
        let f = q.act(Frame.forward)
        return atan2(-f.x, -f.z)
    }

    static func wrap(_ a: Double) -> Double {
        var x = a.truncatingRemainder(dividingBy: 2 * .pi)
        if x > .pi { x -= 2 * .pi } else if x < -.pi { x += 2 * .pi }
        return x
    }
}
