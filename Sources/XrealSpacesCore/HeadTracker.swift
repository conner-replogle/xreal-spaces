import Foundation
import simd

/// A head orientation at a point in time, ready for rendering.
public struct HeadPose: Sendable {
    /// Rotates head-frame vectors into the (recentered) world frame.
    public var orientation: simd_quatd
    /// Angular velocity in body frame, rad/s (bias-corrected, smoothed for prediction).
    public var angularVelocity: SIMD3<Double>
    /// Angular acceleration in body frame, rad/s² (smoothed); used by the constant-acceleration predictor.
    public var angularAcceleration = SIMD3<Double>.zero
    public static let identity = HeadPose(orientation: simd_quatd(ix: 0, iy: 0, iz: 0, r: 1), angularVelocity: .zero)

    public init(orientation: simd_quatd, angularVelocity: SIMD3<Double>, angularAcceleration: SIMD3<Double> = .zero) {
        self.orientation = orientation
        self.angularVelocity = angularVelocity
        self.angularAcceleration = angularAcceleration
    }

    /// Extrapolates the orientation `dt` seconds ahead (constant velocity, optionally + acceleration).
    public func predicted(by dt: Double, useAcceleration: Bool = false) -> simd_quatd {
        guard dt > 0 else { return orientation }
        var rotation = angularVelocity * dt
        if useAcceleration { rotation += angularAcceleration * (0.5 * dt * dt) }
        let angle = simd_length(rotation)
        guard angle > 1e-9 else { return orientation }
        return simd_normalize(orientation * simd_quatd(angle: angle, axis: rotation / angle))
    }
}

/// Tunable parameters of the head tracker. Defaults were chosen with `xreal-sim` (stationary, desk,
/// car and car-looking scenarios, realistic 1S/MacBook sensor models, 20 ms display latency):
/// constant-acceleration prediction with light smoothing gave the least jitter and swim, a strict bias
/// gate stopped head sway being learned as gyro bias, and no low-pass on the laptop rotation was best in a car.
public struct TrackerTuning: Sendable, Equatable, CustomStringConvertible {
    /// Gravity (tilt) correction gain of the orientation filter.
    public var gravityGain = 0.1
    /// Smoothing time constant of the angular velocity used for prediction, seconds.
    public var rateTau = 0.003
    /// Smoothing time constant of the angular acceleration estimate, seconds.
    public var accelTau = 0.010
    /// Use the constant-acceleration predictor instead of constant velocity.
    public var predictAcceleration = true
    /// Longest prediction horizon, seconds.
    public var maxPrediction = 0.06
    /// Use the error-state Kalman filter (orientation + gyro bias + temperature slope) instead of the
    /// Mahony filter with a separate bias estimator.
    public var useESKF = true
    /// Adaptive prediction: when the head is nearly still, prediction mostly amplifies sensor noise and
    /// tremor, so only `predictionGainStill` of the horizon is used, rising smoothly to the full horizon at
    /// `predictionFullSpeed` (rad/s).
    public var adaptivePrediction = false
    public var predictionGainStill = 0.4
    public var predictionFullSpeed = 20 * Double.pi / 180
    /// World-mode gyro bias learning: "still" gate (rad/s) and time constant (s).
    public var biasStillThreshold = 0.5 * .pi / 180
    public var biasTau = 30.0
    /// Car mode: low-pass on the laptop rotation (Hz; 0 = none), relative-bias learning time constant (s; 0 = off),
    /// and slow yaw follow (s; 0 = off).
    public var carCutoffHz = 0.0
    public var relativeBiasTau = 10.0
    public var vehicleFollowSeconds = 0.0

    public init() {}

    public var description: String {
        (useESKF ? "ESKF " : "") + String(format: "kp=%.2f rateTau=%.0fms %@%@ bias(gate %.1f°/s, %.0fs) car(lp %.0fHz, relBias %.0fs, follow %.0fs)",
               gravityGain, rateTau * 1000, predictAcceleration ? String(format: "CA(accelTau=%.0fms)", accelTau * 1000) : "CV",
               adaptivePrediction ? String(format: " adaptive(%.2f→1 @ %.0f°/s)", predictionGainStill, predictionFullSpeed * 180 / .pi) : "",
               biasStillThreshold * 180 / .pi, biasTau, carCutoffHz, relativeBiasTau, vehicleFollowSeconds)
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
    private var eskf = OrientationESKF()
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
    /// Integrated laptop (≈ car) attitude from the MacBook gyro, arbitrary start — for rotation deltas.
    private var carAttitude = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
    /// Low-pass cutoff for the vehicle rotation, Hz (removes taps/typing on the laptop).
    private var carCutoffHz = 0.0
    private var followTimeConstant: Double?
    private var smoother: OrientationSmoother?
    private var usingVehicle = false
    /// Angular velocity averaged over a few ms, used only for prediction (single samples are noisy).
    private var predictionRate = SIMD3<Double>.zero
    private var predictionAccel = SIMD3<Double>.zero
    private var tuning = TrackerTuning()
    /// Display-vs-sensor mounting correction (pitch/roll), applied in the head frame: the displays may sit
    /// at a slight angle to the IMU, or the glasses may sit tilted on the face.
    /// The camera relative to the motion sensor: the displays' factory rotation, then the user's level
    /// correction. Everything is drawn from (and streamed as) sensor orientation × displayMount.
    private var displayMount = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
    private var factoryMount = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
    private var levelMount = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
    private var current = HeadPose.identity
    private var stats = Stats()
    private var rateWindowStart: Double = 0
    private var rateWindowCount = 0

    public init(axisMap: AxisMap = .xrealOne, tuning: TrackerTuning = TrackerTuning()) {
        self.axisMap = axisMap
        self.tuning = tuning
        self.filter = OrientationFilter(kp: tuning.gravityGain)
        applyTuningLocked(tuning)
    }

    public func setTuning(_ t: TrackerTuning) {
        lock.withLock { tuning = t; filter.kp = t.gravityGain; applyTuningLocked(t) }
    }

    private func applyTuningLocked(_ t: TrackerTuning) {
        biasEstimator.stillThreshold = t.biasStillThreshold
        biasEstimator.timeConstant = t.biasTau
        carCutoffHz = t.carCutoffHz
        relative.relativeBiasTau = t.relativeBiasTau
    }

    public var currentTuning: TrackerTuning { lock.withLock { tuning } }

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
            let w: SIMD3<Double>
            let worldOrientation: simd_quatd
            let initialized: Bool
            if tuning.useESKF {
                // In car mode only the bias is used (relative tracking does the rest); car acceleration
                // would corrupt the gravity-based corrections.
                let inCar = vehicleEnabled && hostTime - carHostTime < 0.25
                eskf.gravityUpdatesEnabled = !inCar
                // In a car, judge rest relative to the car: remove the car's rotation (MacBook IMU), expressed
                // in the glasses' frame via the head-relative-to-car orientation.
                let carInHead: SIMD3<Double>? = inCar && relative.isInitialized ? relative.q.inverse.act(carGyro) : (inCar ? carGyro : nil)
                eskf.update(gyro: gyro, accel: accel, dt: dt, temperature: s.temperatureC != 0 ? Double(s.temperatureC) : nil,
                            restReference: carInHead)
                w = gyro - eskf.bias
                worldOrientation = eskf.q
                initialized = eskf.isInitialized
            } else {
                w = biasEstimator.process(gyro: gyro, accel: accel, dt: dt)
                filter.update(gyro: w, accel: accel, dt: dt)
                worldOrientation = filter.orientation
                initialized = filter.isInitialized
            }

            // Base orientation: head relative to the car (vehicle mode with fresh MacBook data) or to the world.
            let carFresh = vehicleEnabled && hostTime - carHostTime < 0.25
            var base = worldOrientation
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

            base = simd_normalize(base * displayMount)
            rate = displayMount.inverse.act(rate)
            let headYaw = Self.yaw(of: base)
            if needsRecenter && initialized {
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
            let previousRate = predictionRate
            predictionRate += (rate - predictionRate) * min(1, dt / max(tuning.rateTau, 1e-4))
            let rawAccel = (predictionRate - previousRate) / dt
            predictionAccel += (rawAccel - predictionAccel) * min(1, dt / max(tuning.accelTau, 1e-4))
            current = HeadPose(orientation: oriented, angularVelocity: predictionRate, angularAcceleration: predictionAccel)
            lastHostTime = hostTime

            stats.samples += 1
            stats.lastAccel = accel
            stats.lastGyro = w
            stats.gyroBias = tuning.useESKF ? eskf.bias : biasEstimator.bias
            stats.isStill = tuning.useESKF ? eskf.isStill : biasEstimator.isStill
            stats.biasCalibrated = tuning.useESKF ? eskf.biasMeasured : biasEstimator.hasEstimate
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
            if carCutoffHz > 0 {
                let tau = 1 / (2 * .pi * carCutoffHz)
                carGyroFiltered += (w - carGyroFiltered) * min(1, dt / (tau + dt))
            } else {
                carGyroFiltered = w
            }
            carGyro = carGyroFiltered
            // Ignore rates below 0.5°/s: at rest the gyro's residual drift would otherwise add up to
            // phantom "turns". Real car turns are well above this.
            let turnRate = simd_dot(carGyro, mount.up)
            if abs(turnRate) > 0.5 * .pi / 180 { carHeading += turnRate * dt }
            let ang = simd_length(carGyro) * dt
            if ang > 0 { carAttitude = simd_normalize(carAttitude * simd_quatd(angle: ang, axis: carGyro / simd_length(carGyro))) }
            carAccel = accel
            mount.update(carAccel: accel, carGyro: carGyro, dt: dt)
            carHostTime = hostTime
        }
    }

    public func setCarRotationCutoff(hz: Double) {
        lock.withLock { carCutoffHz = hz <= 0 ? 0 : max(0.2, hz); tuning.carCutoffHz = carCutoffHz }
    }

    /// Sets the level correction (degrees): pitch positive = view tilts up, roll positive = view rolls left.
    public func setLevel(pitch: Double, roll: Double) {
        lock.withLock {
            levelMount = Self.levelRotation(pitch: pitch, roll: roll)
            displayMount = simd_normalize(factoryMount * levelMount)
        }
    }

    /// The displays' rotation relative to the motion sensor (render axes), from the factory calibration. A
    /// camera turned from the displays by R turns the world by H R H⁻¹ as the head turns H: screens sway.
    public func setFactoryMount(_ q: simd_quatd) {
        lock.withLock {
            factoryMount = simd_normalize(q)
            displayMount = simd_normalize(factoryMount * levelMount)
        }
    }

    /// The factory rotation (x y z w, display → IMU, both in camera axes: x right, y down, z forward) in render
    /// axes (x right, y up, z back): conjugated by the half turn about x, i.e. y and z negated.
    public static func renderMount(fromDisplayToIMU d: SIMD4<Double>) -> simd_quatd {
        simd_normalize(simd_quatd(ix: d.x, iy: -d.y, iz: -d.z, r: d.w))
    }

    public static func levelRotation(pitch: Double, roll: Double) -> simd_quatd {
        simd_quatd(angle: pitch * .pi / 180, axis: SIMD3(1, 0, 0)) * simd_quatd(angle: roll * .pi / 180, axis: SIMD3(0, 0, 1))
    }

    /// "Level now": assuming the wearer holds their head level and looks straight ahead, returns the
    /// pitch/roll correction (degrees) that makes the current view level. Apply it with `setLevel`.
    public func levelCorrectionForCurrentPose() -> (pitch: Double, roll: Double)? {
        lock.withLock {
            guard filter.isInitialized || eskf.isInitialized else { return nil }
            // Current orientation without any correction (world, or relative to the car).
            let raw = simd_normalize(current.orientation * levelMount.inverse)
            let yawOnly = Self.yawOnly(raw)
            let tilt = simd_normalize(yawOnly.inverse * raw)        // pitch/roll part
            let fix = tilt.inverse                                   // raw × fix = level
            // Express as pitch (about x) then roll (about z).
            let f = fix.act(SIMD3<Double>(0, 0, -1)), u = fix.act(SIMD3<Double>(0, 1, 0))
            let pitch = asin(max(-1, min(1, f.y))) * 180 / .pi
            let pitchQ = simd_quatd(angle: pitch * .pi / 180, axis: SIMD3(1, 0, 0))
            let uLocal = pitchQ.inverse.act(u)
            let roll = atan2(-uLocal.x, uLocal.y) * 180 / .pi
            return (pitch, roll)
        }
    }

    /// Vehicle mode: render the head relative to the MacBook (all axes) when its data is fresh.
    public func setVehicleMode(_ on: Bool) {
        lock.withLock {
            vehicleEnabled = on
            relative.reset()
            relative.relativeBiasTau = tuning.relativeBiasTau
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

    /// Car attitude snapshot (MacBook gyro integration) for measuring the car's rotation between two moments.
    public var vehicleAttitude: simd_quatd { lock.withLock { carAttitude } }

    /// The car's rotation from `since` to now, expressed in the level car frame (laptop mounting removed).
    public func vehicleRotation(since: simd_quatd) -> simd_quatd {
        lock.withLock {
            let dl = since.inverse * carAttitude                  // laptop-frame rotation
            let L = mount.levelling
            return simd_normalize(L * dl * L.inverse)
        }
    }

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
            eskf = OrientationESKF()
            relative.reset()
            smoother?.reset()
            lastTimestampNs = nil
            needsRecenter = true
        }
    }

    /// Pose predicted for `targetHostTime`; prediction horizon is capped at `maxPrediction`.
    public func pose(at targetHostTime: Double) -> (pose: HeadPose, predicted: simd_quatd, age: Double) {
        lock.withLock {
            let age = max(0, targetHostTime - lastHostTime)
            var horizon = min(age, tuning.maxPrediction)
            if tuning.adaptivePrediction {
                horizon *= Self.predictionGain(speed: simd_length(current.angularVelocity), still: tuning.predictionGainStill, full: tuning.predictionFullSpeed)
            }
            return (current, current.predicted(by: horizon, useAcceleration: tuning.predictAcceleration), age)
        }
    }

    /// Smoothstep from `still` (at rest) to 1 (at `full` rad/s).
    public static func predictionGain(speed: Double, still: Double, full: Double) -> Double {
        let x = min(1, max(0, speed / max(full, 1e-6)))
        return still + (1 - still) * x * x * (3 - 2 * x)
    }

    public var currentStats: Stats { lock.withLock { stats } }

    /// The newest head orientation (head → world, the same frame `pose(at:)` predicts in), unpredicted, and
    /// whether tracking has started. Host render streams this, one per IMU sample.
    public var latestOrientation: (orientation: simd_quatd, ready: Bool) {
        lock.withLock { (current.orientation, (tuning.useESKF ? eskf.isInitialized : filter.isInitialized) && !needsRecenter) }
    }

    /// Diagnostics of the Kalman filter's rest detector: (tremor ratio, jitter °/s, noise floor °/s, still s).
    public var restDiagnostics: (ratio: Double, jitter: Double, floor: Double, still: Double) {
        lock.withLock { (eskf.tremorRatio, eskf.jitterRMS * 180 / .pi, eskf.noiseFloor * 180 / .pi, eskf.stillFor) }
    }

    /// Gyro bias (render frame, rad/s) learned while the glasses were still, for saving between sessions.
    public var calibratedGyroBias: SIMD3<Double>? {
        lock.withLock { tuning.useESKF ? (eskf.biasMeasured ? eskf.bias : nil) : (biasEstimator.hasEstimate ? biasEstimator.bias : nil) }
    }

    /// Bias measured during a still period in this session (nil until the glasses have been still).
    public var gyroBiasMeasuredThisSession: SIMD3<Double>? {
        lock.withLock { tuning.useESKF ? (eskf.biasMeasured ? eskf.bias : nil) : (biasEstimator.measuredThisSession ? biasEstimator.bias : nil) }
    }

    /// Learned gyro bias change per °C (render frame, rad/s/°C), for saving between sessions.
    public var temperatureSlope: SIMD3<Double> { lock.withLock { eskf.biasPerDegree } }

    /// Debug: pure gyro integration (no filter corrections) while on.
    public func setGyroOnly(_ on: Bool) { lock.withLock { eskf.frozen = on } }

    /// The factory's gyro-offset-vs-temperature table (sensor axes, rad/s); replaces the learned slope.
    public func setGyroTemperatureTable(_ rows: [(t: Double, bias: SIMD3<Double>)]) {
        lock.withLock {
            eskf.temperatureTable = rows.sorted { $0.t < $1.t }.map { ($0.t, axisMap.gyro * $0.bias) }

        }
    }

    /// Forgets the gyro calibration (bias and temperature slope); it is re-learned at the next rest.
    public func clearGyroCalibration() {
        lock.withLock {
            biasEstimator = GyroBiasEstimator()
            applyTuningLocked(tuning)
            let cfg = eskf.config
            eskf = OrientationESKF(config: cfg)
            filter.reset()
            needsRecenter = true
        }
    }

    /// Starts from a previously saved bias so tracking is calibrated even if the glasses are worn at once.
    public func seedGyroBias(_ b: SIMD3<Double>, perDegree: SIMD3<Double>? = nil) {
        lock.withLock { biasEstimator.seed(b); eskf.seedBias(b, perDegree: perDegree) }
    }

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
