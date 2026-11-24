import simd

/// Render/world frame used throughout: x right, y up, z toward the viewer (camera looks down -z).
public enum Frame {
    public static let up = SIMD3<Double>(0, 1, 0)
    public static let forward = SIMD3<Double>(0, 0, -1)
}

/// Maps raw sensor axes to the render frame. `matrix * raw = render`.
public struct AxisMap: Sendable, Equatable, Codable {
    public var gyro: simd_double3x3
    public var accel: simd_double3x3

    public init(gyro: simd_double3x3, accel: simd_double3x3) {
        self.gyro = gyro
        self.accel = accel
    }

    /// XREAL 1S raw frame: x right, y down, z forward (pocket-xr GLASSES.md). Gyro and accel share it
    /// (motion fit on a worn 1S, 2026-11-23) and accel is specific force (worn level: raw y ≈ -9.6).
    /// Render frame is x right, y up, z back, i.e. a 180° rotation about x applied to both sensors.
    /// Verified by wearer: turning left moves the view left with this mapping.
    public static let xrealOne: AxisMap = {
        let m = simd_double3x3(diagonal: SIMD3(1, -1, -1))
        return AxisMap(gyro: m, accel: m)
    }()

    public static let identity = AxisMap(gyro: matrix_identity_double3x3, accel: matrix_identity_double3x3)

    enum CodingKeys: CodingKey { case gyro, accel }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        gyro = Self.matrix(try c.decode([Double].self, forKey: .gyro))
        accel = Self.matrix(try c.decode([Double].self, forKey: .accel))
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Self.flat(gyro), forKey: .gyro)
        try c.encode(Self.flat(accel), forKey: .accel)
    }
    static func flat(_ m: simd_double3x3) -> [Double] { [m.columns.0, m.columns.1, m.columns.2].flatMap { [$0.x, $0.y, $0.z] } }
    static func matrix(_ a: [Double]) -> simd_double3x3 {
        guard a.count == 9 else { return matrix_identity_double3x3 }
        return simd_double3x3(SIMD3(a[0], a[1], a[2]), SIMD3(a[3], a[4], a[5]), SIMD3(a[6], a[7], a[8]))
    }
}

/// Mahony complementary filter. `orientation` rotates body vectors into the world frame.
/// Gravity (accelerometer) corrects pitch/roll; yaw is gyro-only (bias handled by `GyroBiasEstimator`).
public struct OrientationFilter: Sendable {
    public var kp: Double
    public var ki: Double
    public private(set) var orientation = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
    public private(set) var isInitialized = false
    private var integral = SIMD3<Double>.zero

    /// Above this angular speed (rad/s) the gravity correction is reduced: during head turns the
    /// accelerometer also measures the head's own acceleration.
    public var motionGateSpeed = 0.5

    /// kp 0.1: replaying a real 1S recording, kp 0.8 wobbled the view by up to 0.55° (≈20 px);
    /// kp 0.1 keeps it under ~0.08° (≈3 px) while still removing tilt drift.
    public init(kp: Double = 0.1, ki: Double = 0.0) {
        self.kp = kp
        self.ki = ki
    }

    public mutating func reset() {
        orientation = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
        integral = .zero
        isInitialized = false
    }

    /// - Parameters: gyro rad/s and accel m/s², both already in render frame; dt seconds.
    public mutating func update(gyro: SIMD3<Double>, accel: SIMD3<Double>, dt: Double) {
        let aNorm = simd_length(accel)
        if !isInitialized {
            guard aNorm > 1e-3 else { return }
            orientation = simd_quatd(from: accel / aNorm, to: Frame.up)
            isInitialized = true
            return
        }
        var w = gyro
        // Only trust the accelerometer when it measures roughly 1 g (not during strong motion).
        if aNorm > 0.85 * 9.80665, aNorm < 1.15 * 9.80665 {
            let a = accel / aNorm
            let v = orientation.inverse.act(Frame.up)      // estimated "up" in body frame
            let e = simd_cross(a, v)
            if ki > 0 { integral += e * dt }
            let gain = simd_length(gyro) > motionGateSpeed ? kp * 0.2 : kp
            w += gain * e + ki * integral
        }
        let angle = simd_length(w) * dt
        if angle > 0 {
            let dq = simd_quatd(angle: angle, axis: w / simd_length(w))
            orientation = simd_normalize(orientation * dq)
        }
    }
}

/// Estimates a constant gyro offset while the head is still. Removes most yaw drift.
public struct GyroBiasEstimator: Sendable {
    public private(set) var bias = SIMD3<Double>.zero
    public private(set) var hasEstimate = false
    /// Angular speed (rad/s, after bias removal) below which the head counts as still.
    public var stillThreshold = 0.035
    /// Seconds the head must stay still before bias adaptation starts.
    public var settleTime = 0.6
    /// Adaptation time constant, seconds.
    public var timeConstant = 1.5
    private var stillFor = 0.0
    private var calibSum = SIMD3<Double>.zero
    private var calibCount = 0

    public init() {}

    public var isStill: Bool { stillFor >= settleTime }
    /// Whether the current estimate came from a still period in this session (vs. a seeded value).
    public private(set) var measuredThisSession = false

    /// Starts from a known bias (e.g. saved from an earlier session).
    public mutating func seed(_ b: SIMD3<Double>) {
        bias = b
        hasEstimate = true
    }

    /// Feed a raw (render-frame) gyro sample and return the bias-corrected value.
    public mutating func process(gyro: SIMD3<Double>, accel: SIMD3<Double>, dt: Double) -> SIMD3<Double> {
        let g = 9.80665
        let accelCalm = abs(simd_length(accel) - g) < 0.4
        let corrected = gyro - bias
        // Before the first estimate exists, use a looser threshold so a large factory bias is accepted.
        let threshold = hasEstimate ? stillThreshold : max(stillThreshold, 0.15)
        if accelCalm && simd_length(corrected) < threshold {
            stillFor += dt
        } else {
            stillFor = 0
            calibSum = .zero
            calibCount = 0
        }
        if stillFor >= settleTime {
            if !hasEstimate {
                calibSum += gyro
                calibCount += 1
                if Double(calibCount) * dt >= 0.5 {
                    bias = calibSum / Double(calibCount)
                    hasEstimate = true
                    measuredThisSession = true
                }
            } else {
                let alpha = min(1, dt / timeConstant)
                bias += alpha * (gyro - bias)
                measuredThisSession = true
            }
        }
        return gyro - bias
    }
}
