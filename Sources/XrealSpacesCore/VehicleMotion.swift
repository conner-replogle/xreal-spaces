import Foundation
import simd

/// How head yaw is referenced.
public enum MotionMode: String, Sendable, Codable, CaseIterable {
    /// Screens fixed relative to the outside world (desk use).
    case world
    /// Screens fixed relative to the vehicle: the MacBook's gyro measures the car's turning,
    /// which is removed from the head pose. The MacBook must sit still relative to the car.
    case vehicle
    /// Screens slowly re-center toward where you face (no MacBook sensors needed).
    case travel
}

/// MacBook built-in IMU conventions, measured on an M2 Pro MacBook Pro (2026-11-23):
/// raw body frame x right, y toward the hinge, z up out of the keyboard; gyro right-handed in 1/65536 °/s;
/// accelerometer reports the gravity vector in 1/65536 g.
public enum MacIMU {
    /// Maps the MacBook body frame to the render convention (x right, y up, z toward the user).
    public static let toRender = simd_double3x3(rows: [
        SIMD3(1, 0, 0),
        SIMD3(0, 0, 1),
        SIMD3(0, -1, 0),
    ])

    public static func gyro(raw: SIMD3<Int32>) -> SIMD3<Double> {
        toRender * (SIMD3(Double(raw.x), Double(raw.y), Double(raw.z)) / 65536 * .pi / 180)
    }

    /// Specific force in m/s² (gravity vector negated).
    public static func accel(raw: SIMD3<Int32>) -> SIMD3<Double> {
        toRender * (SIMD3(Double(raw.x), Double(raw.y), Double(raw.z)) / -65536 * 9.80665)
    }
}

/// Integrates the vehicle's heading from a device that is fixed to it (the MacBook).
/// Only rotation about true vertical is tracked, so the device may sit at any tilt.
public struct VehicleYawEstimator: Sendable {
    /// Heading, radians, positive = turning left.
    public private(set) var yaw = 0.0
    public private(set) var yawRate = 0.0
    public private(set) var up = SIMD3<Double>(0, 1, 0)
    private var initialized = false
    private var bias = GyroBiasEstimator()
    /// Time constant of the gravity (up-vector) low-pass, seconds. Long, because car acceleration corrupts it.
    public var upTimeConstant = 2.0
    /// Time constant of the yaw-rate smoothing, seconds (removes lap jiggle; car turns are slow).
    public var rateTimeConstant = 0.03

    public init() {}

    public var biasCalibrated: Bool { bias.hasEstimate }

    public mutating func update(gyro: SIMD3<Double>, accel: SIMD3<Double>, dt: Double) {
        guard dt > 0, dt < 0.2 else { return }
        let n = simd_length(accel)
        if n > 1e-3 {
            let a = accel / n
            if !initialized {
                up = a
                initialized = true
            } else {
                up = simd_normalize(up + (a - up) * min(1, dt / upTimeConstant))
            }
        }
        let w = bias.process(gyro: gyro, accel: accel, dt: dt)
        let rate = simd_dot(w, up)
        yawRate += (rate - yawRate) * min(1, dt / rateTimeConstant)
        yaw += yawRate * dt
    }
}
