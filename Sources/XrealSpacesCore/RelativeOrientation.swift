import Foundation
import simd

/// Head orientation relative to a vehicle-fixed reference IMU (the MacBook), on all three axes.
///
/// Fast path: gyro-only, q ← exp(-ω_car·dt) ⊗ q ⊗ exp(ω_head·dt), so car yaw/pitch/roll (turns, bumps,
/// sway) cancel without touching the accelerometers.
/// Drift correction: both IMUs ride in the same car and feel the same specific force (gravity plus
/// braking/cornering), so q is nudged until q·f_head ≈ f_car. Unlike gravity-only correction this
/// is not fooled by vehicle acceleration.
/// `q` rotates head-frame vectors into the reference (laptop) frame.
public struct RelativeOrientationFilter: Sendable {
    public private(set) var q = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
    public private(set) var isInitialized = false
    /// Tilt correction gain (rad/s per unit error). Small: corrections are slow and invisible.
    public var kp = 0.4
    /// Corrections fade out when the car's force direction departs from its long-term "up" by more than
    /// about this angle (braking, cornering): then the head-vs-laptop yaw offset, which is unknown,
    /// would be mistaken for tilt. The gyros carry those few seconds on their own.
    public var accelerationGateDegrees = 3.0
    /// Low-pass time constant applied identically to both specific-force signals, seconds.
    public var forceTimeConstant = 0.05
    /// Combined gyro bias (head minus car, head frame), learned while the head is steady relative to
    /// the car. In a moving car neither IMU is ever still, so per-sensor bias calibration cannot run.
    public private(set) var relativeBias = SIMD3<Double>.zero
    /// Learning time constant, seconds (0 = off) and the steadiness gate, rad/s.
    public var relativeBiasTau = 20.0
    public var relativeBiasGate = 0.05
    private var fHead = SIMD3<Double>.zero
    private var fCar = SIMD3<Double>.zero
    /// Long-term average of the car's force direction (≈ up in the laptop frame).
    private var upSlow = SIMD3<Double>(0, 1, 0)

    public init() {}

    public mutating func reset() {
        q = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
        isInitialized = false
        fHead = .zero
        fCar = .zero
        upSlow = SIMD3(0, 1, 0)
        relativeBias = .zero
    }

    /// - Parameters: head/car gyro rad/s and specific force m/s², each in its own body frame (render convention).
    public mutating func update(headGyro: SIMD3<Double>, headAccel: SIMD3<Double>,
                                carGyro: SIMD3<Double>, carAccel: SIMD3<Double>, dt: Double) {
        guard dt > 0 else { return }
        let alpha = min(1, dt / forceTimeConstant)
        if !isInitialized {
            fHead = headAccel
            fCar = carAccel
            guard simd_length(fHead) > 1, simd_length(fCar) > 1 else { return }
            q = simd_quatd(from: simd_normalize(fHead), to: simd_normalize(fCar))
            upSlow = simd_normalize(fCar)
            isInitialized = true
            return
        }
        fHead += (headAccel - fHead) * alpha
        fCar += (carAccel - fCar) * alpha
        if simd_length(fCar) > 1 { upSlow = simd_normalize(upSlow + (simd_normalize(fCar) - upSlow) * min(1, dt / 5)) }

        // Relative bias: the head-vs-car rotation rate averages to ~0 while you face the screens.
        var wHead = headGyro - relativeBias
        if relativeBiasTau > 0 {
            let rel = wHead - q.inverse.act(carGyro)
            if simd_length(rel) < relativeBiasGate {
                relativeBias += rel * min(1, dt / relativeBiasTau)
                wHead = headGyro - relativeBias
            }
        }
        // Gyro propagation.
        q = Self.exp(-carGyro * dt) * q * Self.exp(wHead * dt)

        // Shared-specific-force correction (skip when the head is accelerating on its own).
        let nh = simd_length(fHead), nc = simd_length(fCar)
        if nh > 4, nc > 4, abs(nh - nc) < 0.15 * nc {
            let a = fCar / nc
            let deviation = acos(min(1, simd_dot(a, upSlow))) * 180 / .pi
            let weight = Foundation.exp(-pow(deviation / accelerationGateDegrees, 2))
            let v = q.act(fHead / nh)            // head's force, expressed in car frame
            let e = simd_cross(v, a)             // rotate v toward the car's measurement
            q = Self.exp(e * kp * weight * dt) * q
        }
        q = simd_normalize(q)
    }

    /// Angular velocity of the head relative to the car, in head frame.
    public func relativeRate(headGyro: SIMD3<Double>, carGyro: SIMD3<Double>) -> SIMD3<Double> {
        headGyro - relativeBias - q.inverse.act(carGyro)
    }

    static func exp(_ rotationVector: SIMD3<Double>) -> simd_quatd {
        let a = simd_length(rotationVector)
        guard a > 1e-12 else { return simd_quatd(ix: 0, iy: 0, iz: 0, r: 1) }
        return simd_quatd(angle: a, axis: rotationVector / a)
    }
}

/// Removes how the reference IMU is mounted (e.g. a laptop tilted on a seat): slowly tracks the
/// car's average "up" in the laptop frame and rotates it to +y.
public struct MountEstimator: Sendable {
    public private(set) var up = SIMD3<Double>(0, 1, 0)
    /// Fast settling at first, then very slow (the laptop only moves when you move it).
    public var initialTimeConstant = 1.5
    public var settledTimeConstant = 60.0
    public var settleTime = 5.0
    private var initialized = false
    private var validTime = 0.0

    public init() {}

    /// Updates only while the car is neither accelerating nor rotating (felt force ≈ 1 g, low rotation),
    /// so braking/cornering do not tip the estimate.
    public mutating func update(carAccel: SIMD3<Double>, carGyro: SIMD3<Double> = .zero, dt: Double) {
        let n = simd_length(carAccel)
        guard n > 4 else { return }
        if !initialized { up = carAccel / n; initialized = true; return }
        guard abs(n - 9.80665) < 0.03 * 9.80665, simd_length(carGyro) < 0.08 else { return }
        validTime += dt
        let tau = validTime < settleTime ? initialTimeConstant : settledTimeConstant
        up = simd_normalize(up + (carAccel / n - up) * min(1, dt / tau))
    }

    /// Rotation from the laptop frame to a level, car-aligned frame (yaw is resolved by recentering).
    public var levelling: simd_quatd { simd_quatd(from: up, to: SIMD3(0, 1, 0)) }
}

/// One-Euro filter on orientation: strong smoothing when nearly still (kills jitter/vibration),
/// little lag during fast head turns.
public struct OrientationSmoother: Sendable {
    /// Cutoff when still, Hz.
    public var minCutoff = 1.2
    /// How fast the cutoff rises with angular speed (Hz per rad/s).
    public var beta = 4.0
    public private(set) var value: simd_quatd?

    public init(minCutoff: Double = 1.2, beta: Double = 4.0) {
        self.minCutoff = minCutoff
        self.beta = beta
    }

    public mutating func reset() { value = nil }

    public mutating func filter(_ q: simd_quatd, speed: Double, dt: Double) -> simd_quatd {
        guard let prev = value, dt > 0 else { value = q; return q }
        let cutoff = minCutoff + beta * speed
        let tau = 1 / (2 * .pi * cutoff)
        let alpha = 1 / (1 + tau / dt)
        // Shortest-path slerp.
        let target = simd_dot(prev.vector, q.vector) < 0 ? simd_quatd(vector: -q.vector) : q
        let out = simd_slerp(prev, target, alpha)
        value = out
        return out
    }
}
