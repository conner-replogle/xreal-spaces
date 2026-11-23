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
    // Vehicle compensation / slow follow.
    private var vehicleYaw = 0.0
    private var vehicleYawRate = 0.0
    private var followTimeConstant: Double?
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
            // Remove the vehicle's heading (zero unless vehicle mode feeds it).
            let vehicle = simd_quatd(angle: vehicleYaw, axis: Frame.up)
            let compensated = simd_normalize(vehicle.inverse * filter.orientation)
            let headYaw = Self.yaw(of: compensated)
            if needsRecenter && filter.isInitialized {
                referenceYaw = headYaw
                needsRecenter = false
            } else if let tau = followTimeConstant, tau > 0 {
                referenceYaw += Self.wrap(headYaw - referenceYaw) * min(1, dt / tau)
            }
            let reference = simd_quatd(angle: referenceYaw, axis: Frame.up)
            // Angular velocity relative to the vehicle, in head frame (for prediction).
            let vehicleRateBody = filter.orientation.inverse.act(Frame.up * vehicleYawRate)
            current = HeadPose(orientation: simd_normalize(reference.inverse * compensated), angularVelocity: w - vehicleRateBody)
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

    /// Vehicle heading from the MacBook IMU (radians, positive = left) and its rate (rad/s).
    public func setVehicleYaw(_ yaw: Double, rate: Double) {
        lock.withLock { vehicleYaw = yaw; vehicleYawRate = rate }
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
