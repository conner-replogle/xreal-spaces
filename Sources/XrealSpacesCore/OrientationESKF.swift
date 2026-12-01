import Foundation
import simd

/// Error-state Kalman filter for head orientation with gyro bias, temperature-compensated.
///
/// State: orientation `q` (body → world) and gyro bias `b` (body, rad/s). The filter tracks a 6-element
/// error state δx = [δθ (attitude, body frame), δb] with covariance P.
/// - Predict: integrate the bias-corrected gyro; the bias follows a random walk plus a learned
///   temperature slope, so warm-up drift is followed between calibrations.
/// - Gravity update: the accelerometer direction measures "up" in the body frame. Its noise is inflated
///   when the head accelerates or turns, so linear head motion is not mistaken for tilt.
/// - Still update: while the glasses are still, the gyro reading itself measures the bias on all three
///   axes (yaw bias is otherwise unobservable). Each such estimate also feeds the bias-vs-temperature fit.
public struct OrientationESKF: Sendable {
    public struct Config: Sendable, Equatable {
        /// Gyro white noise, rad/s/√Hz.
        public var gyroNoiseDensity = 0.01 * Double.pi / 180
        /// Bias random walk, rad/s/√s.
        public var biasRandomWalk = 0.0005 * Double.pi / 180
        /// Accelerometer direction noise (rad) at rest, and inflation per m/s² of non-gravity acceleration
        /// and per rad/s of rotation.
        public var accelNoise = 0.05
        public var accelNoisePerAccel = 0.25
        public var accelNoisePerRate = 0.6
        /// Still detection: rotation-rate gate (rad/s, after bias removal) and how long it must hold (s).
        public var stillGate = 0.5 * Double.pi / 180
        public var stillTime = 0.5
        /// Per-sample noise of a still measurement, rad/s (≈ sensor noise: rest detection already excludes
        /// a worn head, so a short rest gives a precise bias).
        public var stillNoise = 0.2 * Double.pi / 180
        /// Time constant of the rate average used for still detection (single samples are too noisy), s.
        public var stillRateTau = 0.05
        /// "Resting, not worn": the fast rotation (tremor/pulse band) must be near the sensor's own noise
        /// floor. A worn head always has ~1 °/s of tremor; glasses on a desk only have sensor noise.
        /// Threshold = max(minimum, factor × learned noise floor), rad/s RMS.
        public var restJitterMinimum = 0.4 * Double.pi / 180
        public var restJitterFactor = 1.6
        /// Learn and apply bias-vs-temperature slopes.
        public var temperatureCompensation = true
        /// Upper limit on how fast a gravity correction may turn the view, rad/s (keeps corrections
        /// invisible; a Kalman step can otherwise jump when it is still uncertain).
        public var maxCorrectionRate = 0.3 * Double.pi / 180
        /// Gravity-update gating as XREAL's filter does it (variances over 400-sample windows): full update when
        /// quiet, a yaw-free one while moving, none above these (the accelerometer then mostly sees the head
        /// swinging about the neck: false tilt that would roll and pitch the world as you turn).
        public var xrealGating = true
        public var quietGyroVariance = 0.003, quietAccelVariance = 0.01
        public var movingGyroVariance = 0.1, movingAccelVariance = 1.0
        public static let window = 400
        public init() {}
    }

    public var config: Config
    public private(set) var q = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
    public private(set) var bias = SIMD3<Double>.zero
    public private(set) var isInitialized = false
    public private(set) var stillFor = 0.0
    private var rateAverage = SIMD3<Double>.zero
    private var stillUpdateTime = 0.0
    /// Recent raw gyro samples: still measurements are applied 0.3 s late, so the moment the glasses are
    /// picked up (before the tremor is detected) never reaches the bias.
    private var stillDelay: [(gyro: SIMD3<Double>, temp: Double?, dt: Double)] = []
    private var stillDelayTime = 0.0
    public static let stillLookAhead = 0.3
    /// RMS of the rate around its 50 ms average (the tremor band), and the lowest level seen (noise floor).
    public private(set) var jitterRMS = 0.0
    public private(set) var noiseFloor = Double.infinity
    private var runTime = 0.0
    // Spectral rest test: energy in the 4–15 Hz band (tremor, pulse) vs. above 100 Hz (sensor noise only).
    private var bpLow = SIMD3<Double>.zero, bpHigh = SIMD3<Double>.zero, hfLow = SIMD3<Double>.zero
    private var bandMS = 0.0, highMS = 0.0
    /// Band-to-high-frequency RMS ratio: ≈0.17 for white sensor noise, several for a worn head.
    public private(set) var tremorRatio = 0.0
    /// Bias calibration has been measured from a still period (vs. seeded / unknown).
    public private(set) var biasMeasured = false
    /// Learned bias change per °C, per axis.
    public private(set) var biasPerDegree = SIMD3<Double>.zero
    /// 6×6 covariance, row-major.
    private var P = [Double](repeating: 0, count: 36)
    private var lastTemperature: Double?
    // Temperature regression accumulators from still-period bias estimates.
    /// Per 0.25 °C bucket: temperature, mean raw gyro while still (= bias at that temperature), sample count.
    private var tempSamples: [(t: Double, b: SIMD3<Double>, n: Double)] = []

    public init(config: Config = Config()) {
        self.config = config
        // Initial uncertainty: tilt from the first accelerometer sample, yaw arbitrary, bias ±0.5°/s.
        for i in 0..<3 { P[i * 6 + i] = pow(0.02, 2) }
        for i in 3..<6 { P[i * 6 + i] = pow(0.3 * .pi / 180, 2) }
    }

    /// The gyro's offset against temperature from the factory (render axes, sorted by temperature). Only its
    /// changes are used: the absolute values differ from the stream's own offset.
    public var temperatureTable: [(t: Double, b: SIMD3<Double>)] = []

    /// Piecewise-linear lookup; the end values outside the table.
    static func interpolate(_ table: [(t: Double, b: SIMD3<Double>)], _ t: Double) -> SIMD3<Double> {
        guard let first = table.first, let last = table.last else { return .zero }
        if t <= first.t { return first.b }
        if t >= last.t { return last.b }
        var i = 1
        while table[i].t < t { i += 1 }
        let a = table[i - 1], b = table[i]
        let x = (t - a.t) / max(b.t - a.t, 1e-9)
        return a.b + (b.b - a.b) * x
    }

    // 400-sample windows of gyro and accel (running sums) for XREAL's gating.
    private var gWin: [SIMD3<Double>] = [], aWin: [SIMD3<Double>] = []
    private var winAt = 0
    private var gSum = SIMD3<Double>.zero, gSq = SIMD3<Double>.zero, aSum = SIMD3<Double>.zero, aSq = SIMD3<Double>.zero
    /// Diagnostics: the last gating decision (0 none, 1 moving/yaw-free, 2 quiet).
    public private(set) var gravityMode = 0

    private mutating func addToWindows(_ g: SIMD3<Double>, _ a: SIMD3<Double>) -> (gVar: Double, aVar: Double)? {
        let n = Config.window
        if gWin.count < n {
            gWin.append(g); aWin.append(a)
        } else {
            let og = gWin[winAt], oa = aWin[winAt]
            gSum -= og; gSq -= og * og; aSum -= oa; aSq -= oa * oa
            gWin[winAt] = g; aWin[winAt] = a
            winAt = (winAt + 1) % n
        }
        gSum += g; gSq += g * g; aSum += a; aSq += a * a
        guard gWin.count == n else { return nil }
        let c = Double(n)
        let gv = gSq / c - (gSum / c) * (gSum / c), av = aSq / c - (aSum / c) * (aSum / c)
        return (max(gv.x, gv.y, gv.z, 0), max(av.x, av.y, av.z, 0))
    }

    /// Skip gravity updates (e.g. in a moving car, where acceleration would corrupt tilt and bias).
    public var gravityUpdatesEnabled = true
    /// Debug: pure gyro integration with the current bias (no rest or gravity updates).
    public var frozen = false

    public mutating func seedBias(_ b: SIMD3<Double>, perDegree: SIMD3<Double>? = nil) {
        bias = b
        biasMeasured = true
        if let k = perDegree { biasPerDegree = k }
        // As XREAL's ResetGyroBias: no attitude–bias cross-covariance, so a new bias never moves the view.
        for i in 0..<3 { for j in 3..<6 { P[i * 6 + j] = 0; P[j * 6 + i] = 0 } }
        for i in 3..<6 { P[i * 6 + i] = pow(0.05 * .pi / 180, 2) }
    }

    public var isStill: Bool { stillFor >= config.stillTime }
    /// Diagnostics: (bias-vs-temperature points, temperature span).
    public var temperatureFitInfo: (points: Int, span: Double) {
        let ts = tempSamples.map(\.t)
        return (ts.count, (ts.max() ?? 0) - (ts.min() ?? 0))
    }

    /// One IMU sample: gyro rad/s and specific force m/s² (render frame), temperature °C (optional).
    /// - Parameter restReference: rotation the glasses share with their surroundings, in the glasses' frame
    ///   (in a car: the car's rotation from the MacBook IMU). It is removed before rest detection and still
    ///   measurements, so glasses lying in a vibrating, turning car still count as resting.
    public mutating func update(gyro: SIMD3<Double>, accel: SIMD3<Double>, dt: Double, temperature: Double? = nil,
                                restReference: SIMD3<Double>? = nil) {
        let g = 9.80665
        let an = simd_length(accel)
        if !isInitialized {
            guard an > 1 else { return }
            q = simd_quatd(from: accel / an, to: SIMD3(0, 1, 0))
            isInitialized = true
            lastTemperature = temperature
            return
        }
        guard dt > 0, dt < 0.1 else { return }

        // Temperature-driven bias change since the last sample: the factory table's change when known,
        // else the slope learned from rests.
        if config.temperatureCompensation, let t = temperature, let lt = lastTemperature {
            if !temperatureTable.isEmpty {
                bias += Self.interpolate(temperatureTable, t) - Self.interpolate(temperatureTable, lt)
            } else {
                bias += biasPerDegree * (t - lt)
            }
        }
        if let t = temperature { lastTemperature = t }

        // ---- Predict ----
        let w = gyro - bias
        let angle = simd_length(w) * dt
        if angle > 0 { q = simd_normalize(q * simd_quatd(angle: angle, axis: w / simd_length(w))) }
        // Error dynamics: δθ' = -[w]× δθ - δb ; δb' = noise. Φ ≈ I + F dt.
        var F = [Double](repeating: 0, count: 36)
        for i in 0..<6 { F[i * 6 + i] = 1 }
        let wx = Self.skew(w)
        for r in 0..<3 { for c in 0..<3 { F[r * 6 + c] -= wx[r][c] * dt } }
        for i in 0..<3 { F[i * 6 + (i + 3)] = -dt }
        P = Self.mul(Self.mul(F, P), Self.transpose(F))
        let qg = pow(config.gyroNoiseDensity, 2) * dt, qb = pow(config.biasRandomWalk, 2) * dt
        for i in 0..<3 { P[i * 6 + i] += qg; P[(i + 3) * 6 + (i + 3)] += qb }

        // ---- Still detection & bias measurement ----
        let restGyro = gyro - (restReference ?? .zero)      // rotation relative to the surroundings
        let wRest = restGyro - bias
        // In a vehicle the felt acceleration is not just gravity; rest is judged by rotation alone there.
        let accelCalm = restReference != nil || abs(an - g) < 0.3
        rateAverage += (wRest - rateAverage) * min(1, dt / config.stillRateTau)
        let dev = simd_length_squared(wRest - rateAverage)
        jitterRMS = sqrt(jitterRMS * jitterRMS + (dev - jitterRMS * jitterRMS) * min(1, dt / 0.1))
        // Noise floor: follows the minimum quickly, relaxes upward slowly (sensor noise changes little).
        // Ignore the first second while the jitter average settles.
        runTime += dt
        if runTime > 1 {
            noiseFloor = jitterRMS < noiseFloor ? jitterRMS : noiseFloor + (jitterRMS - noiseFloor) * min(1, dt / 600)
        }
        // Band-pass 4–15 Hz (difference of two first-order low-passes) and high-pass above 100 Hz.
        bpLow += (restGyro - bpLow) * Self.lowPassAlpha(dt: dt, hz: 4)
        bpHigh += (restGyro - bpHigh) * Self.lowPassAlpha(dt: dt, hz: 15)
        hfLow += (restGyro - hfLow) * Self.lowPassAlpha(dt: dt, hz: 100)
        let band = bpHigh - bpLow, high = restGyro - hfLow
        bandMS += (simd_length_squared(band) - bandMS) * min(1, dt / 0.3)
        highMS += (simd_length_squared(high) - highMS) * min(1, dt / 0.3)
        tremorRatio = highMS > 0 ? sqrt(bandMS / highMS) : 0
        // Resting = no more 4–15 Hz energy than white sensor noise would give (×2 margin), or, for very
        // quiet sensors, below an absolute floor.
        let quiet = jitterRMS < max(config.restJitterMinimum, config.restJitterFactor * (noiseFloor.isFinite ? noiseFloor : 0))
        // In a car, the MacBook-referenced signal keeps some imperfectly cancelled engine vibration
        // (measured in simulation: ≈0.6 resting vs ≥1.4 worn), so the car threshold is higher.
        let ratioLimit = restReference != nil ? 1.0 : 0.35
        let resting = runTime > 1 && quiet && (tremorRatio < ratioLimit || sqrt(bandMS) < 0.1 * .pi / 180)
        if accelCalm && resting && simd_length(rateAverage) < (biasMeasured ? config.stillGate : max(config.stillGate, 0.05)) {
            stillFor += dt
        } else {
            stillFor = 0
        }
        if frozen { stillFor = 0 }
        if stillFor > 0 {
            // Measure with the raw gyro: while resting, the surroundings' vibration averages out, and the
            // reference sensor's own noise/bias would otherwise leak into the bias.
            stillDelay.append((gyro, temperature, dt))
            stillDelayTime += dt
        } else {
            stillDelay.removeAll(keepingCapacity: true)       // rest ended: drop the unconfirmed tail
            stillDelayTime = 0
        }
        // A sample is used once the rest has lasted stillTime before it and lookAhead after it.
        while stillFor >= config.stillTime + Self.stillLookAhead, stillDelayTime > Self.stillLookAhead, let old = stillDelay.first {
            stillDelay.removeFirst()
            stillDelayTime -= old.dt
            // z = gyro, h = b  →  residual = gyro − b, H = [0 I].
            let r = old.gyro - bias
            // Bias only: through the attitude–bias covariance a rest would otherwise also turn the view in
            // one step (by up to the drift since the last rest): a visible jump. The drift already shown stays.
            update(residual: [r.x, r.y, r.z], H: Self.stillH, noise: pow(config.stillNoise, 2), attitudeLocked: true)
            stillUpdateTime += old.dt
            if stillUpdateTime >= 0.5 { biasMeasured = true }
            if let t = old.temp, config.temperatureCompensation { recordTemperaturePoint(t, rawGyro: old.gyro) }
        }
        // Keep the buffer bounded while waiting for the rest to be long enough.
        while stillDelayTime > config.stillTime + Self.stillLookAhead + 0.1, let old = stillDelay.first, stillFor < config.stillTime + Self.stillLookAhead {
            stillDelay.removeFirst(); stillDelayTime -= old.dt
        }

        // ---- Gravity update ----
        let windows = addToWindows(gyro, accel)
        var stripYaw = false
        var gated = true
        var xrealSigma: Double?
        if config.xrealGating {
            if let w = windows {
                if w.gVar < config.quietGyroVariance && w.aVar < config.quietAccelVariance {
                    gravityMode = 2
                } else if w.gVar < config.movingGyroVariance && w.aVar < config.movingAccelVariance {
                    gravityMode = 1; stripYaw = true
                } else {
                    gravityMode = 0; gated = false
                }
                // σ = 0.2 + 5·√(accel std) m/s², as a direction error (rad).
                xrealSigma = min(20, max(0.2, 0.2 + 5 * sqrt(sqrt(w.aVar)))) / g
                stripYaw = true                              // a gravity update never turns the view about up
            } else {
                gravityMode = 0; gated = false               // windows not full yet
            }
        }
        if gravityUpdatesEnabled, gated, !frozen, an > 1 {
            let z = accel / an
            let h = q.inverse.act(SIMD3(0, 1, 0))
            let r = z - h
            let hx = Self.skew(h)
            var H = [Double](repeating: 0, count: 18)
            for row in 0..<3 { for c in 0..<3 { H[row * 6 + c] = hx[row][c] } }
            let sigma = xrealSigma ?? (config.accelNoise + config.accelNoisePerAccel * abs(an - g) + config.accelNoisePerRate * simd_length(w))
            update(residual: [r.x, r.y, r.z], H: H, noise: sigma * sigma, maxAttitudeStep: config.maxCorrectionRate * dt,
                   stripYaw: stripYaw)
        }
    }

    static func lowPassAlpha(dt: Double, hz: Double) -> Double {
        let x: Double = dt * 2 * Double.pi * hz
        return min(1, x / (1 + x))
    }

    private static let stillH: [Double] = {
        var H = [Double](repeating: 0, count: 18)
        for i in 0..<3 { H[i * 6 + 3 + i] = 1 }
        return H
    }()

    /// Kalman update with a 3-row measurement (H is 3×6 row-major), isotropic noise.
    private mutating func update(residual r: [Double], H: [Double], noise: Double, maxAttitudeStep: Double = .infinity,
                                 attitudeLocked: Bool = false, stripYaw: Bool = false) {
        // S = H P Hᵀ + R (3×3), K = P Hᵀ S⁻¹ (6×3).
        var PHt = [Double](repeating: 0, count: 18)               // 6×3
        for i in 0..<6 { for j in 0..<3 { var s = 0.0; for k in 0..<6 { s += P[i * 6 + k] * H[j * 6 + k] }; PHt[i * 3 + j] = s } }
        var S = simd_double3x3()
        for i in 0..<3 { for j in 0..<3 { var s = 0.0; for k in 0..<6 { s += H[i * 6 + k] * PHt[k * 3 + j] }; S[j][i] = s + (i == j ? noise : 0) } }
        let Si = S.inverse
        var K = [Double](repeating: 0, count: 18)                 // 6×3
        for i in 0..<6 { for j in 0..<3 { var s = 0.0; for k in 0..<3 { s += PHt[i * 3 + k] * Si[j][k] }; K[i * 3 + j] = s } }
        // Attitude locked: a Schmidt ("consider") update; the attitude keeps its value and its uncertainty.
        if attitudeLocked { for i in 0..<9 { K[i] = 0 } }
        if stripYaw {
            // Remove the part of the attitude correction about world up (in body axes): heading is never changed.
            let u = q.inverse.act(SIMD3<Double>(0, 1, 0))
            for j in 0..<3 {
                let col = SIMD3(K[0 * 3 + j], K[1 * 3 + j], K[2 * 3 + j])
                let p = col - u * simd_dot(col, u)
                K[0 * 3 + j] = p.x; K[1 * 3 + j] = p.y; K[2 * 3 + j] = p.z
            }
        }
        var dx = [Double](repeating: 0, count: 6)
        for i in 0..<6 { dx[i] = K[i * 3] * r[0] + K[i * 3 + 1] * r[1] + K[i * 3 + 2] * r[2] }
        // Rate-limit the attitude part of the correction (the whole step is scaled to stay consistent).
        let step = sqrt(dx[0] * dx[0] + dx[1] * dx[1] + dx[2] * dx[2])
        if step > maxAttitudeStep, step > 0 {
            let k = maxAttitudeStep / step
            for i in 0..<6 { dx[i] *= k }
        }
        // P = (I − K H) P
        var KH = [Double](repeating: 0, count: 36)
        for i in 0..<6 { for j in 0..<6 { KH[i * 6 + j] = K[i * 3] * H[j] + K[i * 3 + 1] * H[6 + j] + K[i * 3 + 2] * H[12 + j] } }
        var IKH = KH.map { -$0 }
        for i in 0..<6 { IKH[i * 6 + i] += 1 }
        if attitudeLocked || stripYaw {
            // Joseph form, valid for a gain that is not the optimal one: P = (I−KH) P (I−KH)ᵀ + K R Kᵀ.
            P = Self.mul(Self.mul(IKH, P), Self.transpose(IKH))
            for i in 0..<6 { for j in 0..<6 {
                P[i * 6 + j] += noise * (K[i * 3] * K[j * 3] + K[i * 3 + 1] * K[j * 3 + 1] + K[i * 3 + 2] * K[j * 3 + 2])
            } }
        } else {
            P = Self.mul(IKH, P)
        }
        P = Self.symmetrize(P)
        // Inject the error state.
        let dth = SIMD3(dx[0], dx[1], dx[2])
        let a = simd_length(dth)
        if a > 1e-12 { q = simd_normalize(q * simd_quatd(angle: a, axis: dth / a)) }
        bias += SIMD3(dx[3], dx[4], dx[5])
    }

    /// Bias-vs-temperature fit from still-period estimates (least squares per axis, ≥ 2 °C spread).
    private mutating func recordTemperaturePoint(_ t: Double, rawGyro: SIMD3<Double>) {
        // While still, the raw gyro *is* the bias; averaging it per bucket avoids the filter's lag.
        if let i = tempSamples.lastIndex(where: { abs($0.t - t) < 0.125 }) {
            let n = tempSamples[i].n
            tempSamples[i].b = (tempSamples[i].b * n + rawGyro) / (n + 1)
            tempSamples[i].n = min(n + 1, 5000)
        } else {
            tempSamples.append((t, rawGyro, 1))
            if tempSamples.count > 64 { tempSamples.removeFirst() }
        }
        guard temperatureTable.isEmpty else { return }        // the factory table is used instead
        let ts = tempSamples.map(\.t)
        guard let lo = ts.min(), let hi = ts.max(), hi - lo >= 2 else { return }
        let mt = ts.reduce(0, +) / Double(ts.count)
        let mb = tempSamples.map(\.b).reduce(SIMD3<Double>.zero, +) / Double(ts.count)
        var num = SIMD3<Double>.zero, den = 0.0
        for s in tempSamples { num += (s.b - mb) * (s.t - mt); den += (s.t - mt) * (s.t - mt) }
        if den > 0 { biasPerDegree = num / den }
    }

    // MARK: Small matrix helpers (6×6 row-major)

    static func skew(_ v: SIMD3<Double>) -> [[Double]] {
        [[0, -v.z, v.y], [v.z, 0, -v.x], [-v.y, v.x, 0]]
    }

    static func mul(_ a: [Double], _ b: [Double]) -> [Double] {
        var c = [Double](repeating: 0, count: 36)
        for i in 0..<6 { for k in 0..<6 { let x = a[i * 6 + k]; if x == 0 { continue }; for j in 0..<6 { c[i * 6 + j] += x * b[k * 6 + j] } } }
        return c
    }

    static func transpose(_ a: [Double]) -> [Double] {
        var t = [Double](repeating: 0, count: 36)
        for i in 0..<6 { for j in 0..<6 { t[j * 6 + i] = a[i * 6 + j] } }
        return t
    }

    static func symmetrize(_ a: [Double]) -> [Double] {
        var s = a
        for i in 0..<6 { for j in (i + 1)..<6 { let m = (a[i * 6 + j] + a[j * 6 + i]) / 2; s[i * 6 + j] = m; s[j * 6 + i] = m } }
        return s
    }
}
