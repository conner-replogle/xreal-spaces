import Foundation
import simd

/// IMU characteristics for the simulated sensors.
public struct SensorModel: Sendable {
    public var rateHz: Double
    /// White noise density, rad/s/√Hz and m/s²/√Hz.
    public var gyroNoiseDensity: Double
    public var accelNoiseDensity: Double
    /// Constant bias magnitude per axis (random sign/size up to this), rad/s.
    public var gyroBiasMax: Double
    /// Gyro output quantisation step, rad/s (0 = none).
    public var gyroQuantum: Double
    /// Sensor → host arrival delay: mean and uniform jitter, seconds.
    public var transportDelay: Double
    public var transportJitter: Double
    /// Gyro scale-factor error per axis (fraction, e.g. 0.01 = reads 1% high); random sign.
    public var gyroScaleError: Double = 0
    /// Temperature: start, rise (°C) and warm-up time constant (s) — the glasses heat up after plugging in.
    public var temperatureStart = 30.0, temperatureRise = 0.0, warmupTime = 600.0
    /// Gyro bias change per °C (rad/s per °C, random direction per axis).
    public var biasPerDegree: Double = 0

    /// XREAL 1S over its USB-ethernet stream (measured: 1 kHz, ~0.2–0.5 ms arrival jitter; at rest the
    /// gyro spread is 0.125 °/s RMS over 3 axes at 1 kHz → ≈0.0032 °/s/√Hz per axis).
    public static let xreal1S = SensorModel(rateHz: 1000, gyroNoiseDensity: 0.0032 * .pi / 180, accelNoiseDensity: 0.0015,
                                            gyroBiasMax: 0.3 * .pi / 180, gyroQuantum: 0, transportDelay: 0.001, transportJitter: 0.0005)
    /// The 1S with the effects a long session brings: warm-up from 30 to 42 °C (bias moves ~0.012 °/s per °C,
    /// typical for consumer MEMS gyros) and 0.5% scale error. Assumptions — refine once measured.
    public static let xreal1SWarmup: SensorModel = {
        var m = xreal1S
        m.gyroScaleError = 0.005
        m.temperatureRise = 12
        m.warmupTime = 240
        m.biasPerDegree = 0.012 * .pi / 180
        return m
    }()
    /// MacBook SPU IMU (measured: ~400 Hz, gyro quantised to ~0.061 °/s).
    public static let macBook = SensorModel(rateHz: 400, gyroNoiseDensity: 0.015 * .pi / 180, accelNoiseDensity: 0.003,
                                            gyroBiasMax: 0.5 * .pi / 180, gyroQuantum: 4000.0 / 65536 * .pi / 180,
                                            transportDelay: 0.002, transportJitter: 0.001)
    /// Ideal sensor (for sanity checks).
    public static let ideal = SensorModel(rateHz: 1000, gyroNoiseDensity: 0, accelNoiseDensity: 0, gyroBiasMax: 0, gyroQuantum: 0,
                                          transportDelay: 0, transportJitter: 0)
}

/// Everything about one simulated run that we might tune or that describes the real system.
public struct PipelineConfig: Sendable, CustomStringConvertible {
    public var tuning = TrackerTuning()
    /// The app's extra prediction on top of the frame's target time (the "Latency Compensation" setting).
    public var predictionOffset = 0.020
    /// Real time from the frame's vsync to light reaching the eye (Mac compositor + scan-out + glasses).
    public var displayLatency = 0.020
    public var refreshHz = 120.0
    /// How long before vsync the renderer reads the pose.
    public var latchLead = 0.005
    /// Track the head relative to the MacBook (car mode).
    public var vehicleMode = false
    public var glasses = SensorModel.xreal1S
    public var laptop = SensorModel.macBook
    public var seed: UInt64 = 7

    public init() {}

    public var description: String {
        String(format: "%@ pred=%.0fms latency=%.0fms%@", tuning.description, predictionOffset * 1000, displayLatency * 1000, vehicleMode ? " car-mode" : "")
    }
}

/// Perceived error of the anchored screens, in pixels on the glasses (≈41.7 px per degree on the 1S).
public struct AnchorMetrics: Sendable, CustomStringConvertible {
    /// Fast error (> 2 Hz): what reads as jitter/shimmer.
    public var jitterRMS = 0.0, jitterP95 = 0.0
    /// 0.2–2 Hz error: lag/overshoot during head motion ("swim").
    public var swimRMS = 0.0, swimP95 = 0.0
    /// Slow error (< 0.2 Hz): peak-to-peak drift over the run.
    public var driftP2P = 0.0
    /// Slow error split by screen axis (peak-to-peak, px).
    public var driftX = 0.0, driftY = 0.0
    public var maxError = 0.0
    public var frames = 0

    public var description: String {
        String(format: "jitter %5.2f px rms (p95 %5.2f) | swim %5.2f px rms (p95 %5.2f) | drift %6.1f px p2p (h %5.0f v %5.0f) | max %6.1f px",
               jitterRMS, jitterP95, swimRMS, swimP95, driftP2P, driftX, driftY, maxError)
    }
}

/// One sensor sample as it reaches the host (render-frame values; glasses samples are mapped to the raw
/// sensor frame before being fed to the tracker, exactly like the real stream).
public struct SensorEvent: Sendable {
    public var arrival: Double
    public var isCar: Bool
    public var time: Double
    public var gyro: SIMD3<Double>
    public var accel: SIMD3<Double>
    public var temperature: Double
    public init(arrival: Double, isCar: Bool, time: Double, gyro: SIMD3<Double>, accel: SIMD3<Double>, temperature: Double = 30) {
        self.arrival = arrival; self.isCar = isCar; self.time = time; self.gyro = gyro; self.accel = accel; self.temperature = temperature
    }
}

public enum PipelineSimulator {
    public static let pixelsPerDegree = 1920.0 / 46.0
    /// Debug: called every simulated second with (time, true glasses gyro bias incl. temperature, tracker bias).
    nonisolated(unsafe) public static var debugBiasTrace: ((Double, SIMD3<Double>, SIMD3<Double>) -> Void)?
    nonisolated(unsafe) static var lastGlassesBias = SIMD3<Double>.zero
    /// Debug: called every 0.25 s of simulated time with (time, tracker).
    nonisolated(unsafe) public static var debugTrackerTrace: ((Double, HeadTracker) -> Void)?

    public struct FrameRecord: Sendable {
        public var time: Double
        /// Screen-space error (degrees): horizontal (yaw) and vertical (pitch).
        public var errorX: Double
        public var errorY: Double
        /// True head orientation (aligned to the tracker's frame) at photon time, and the orientation the
        /// frame was rendered for — for visual playback (world-locked grid vs. anchored screens).
        public var truth = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
        public var rendered = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
    }

    /// Runs the real `HeadTracker` against simulated sensors and measures where the screens appear
    /// relative to where they should be at the moment light reaches the eye.
    /// - Parameter recorded: real sensor events to replay instead of synthesising them from `truth`.
    public static func run(truth: [TruthSample], config: PipelineConfig, recorded: [SensorEvent]? = nil,
                           slowWindow: Double = 5, settle: Double = 5) -> (metrics: AnchorMetrics, frames: [FrameRecord]) {
        guard truth.count > 2 else { return (AnchorMetrics(), []) }
        let step = truth[1].time - truth[0].time
        func truthAt(_ t: Double) -> TruthSample { truth[min(max(Int((t / step).rounded()), 0), truth.count - 1)] }
        var rng = SimRandom(seed: config.seed)
        let map = AxisMap.xrealOne
        let gyroToRaw = map.gyro.inverse, accelToRaw = map.accel.inverse

        // Build the sensor event streams (arrival time → sample).
        var events: [SensorEvent] = recorded ?? []
        func makeStream(_ model: SensorModel, kind: Int, rate: (TruthSample) -> SIMD3<Double>, force: (TruthSample) -> SIMD3<Double>) {
            let dt = 1 / model.rateHz
            let bias = SIMD3(rng.gaussian(), rng.gaussian(), rng.gaussian()) * (model.gyroBiasMax / 2)
            let scale = SIMD3(1 + model.gyroScaleError * (rng.uniform() < 0.5 ? -1 : 1),
                              1 + model.gyroScaleError * (rng.uniform() < 0.5 ? -1 : 1),
                              1 + model.gyroScaleError * (rng.uniform() < 0.5 ? -1 : 1))
            let tempDir = simd_normalize(SIMD3(rng.gaussian(), rng.gaussian(), rng.gaussian()))
            let gsd = model.gyroNoiseDensity * sqrt(model.rateHz / 2), asd = model.accelNoiseDensity * sqrt(model.rateHz / 2)
            var t = rng.uniform() * dt
            let end = truth.last!.time - 0.1
            while t < end {
                let s = truthAt(t)
                let temp = model.temperatureStart + model.temperatureRise * (1 - exp(-t / model.warmupTime))
                let tempBias = tempDir * (model.biasPerDegree * (temp - model.temperatureStart) * sqrt(3.0))
                if kind == 0 { PipelineSimulator.lastGlassesBias = bias + tempBias }
                var g = rate(s) * scale + bias + tempBias + SIMD3(rng.gaussian(), rng.gaussian(), rng.gaussian()) * gsd
                if model.gyroQuantum > 0 { g = (g / model.gyroQuantum).rounded(.toNearestOrEven) * model.gyroQuantum }
                let a = force(s) + SIMD3(rng.gaussian(), rng.gaussian(), rng.gaussian()) * asd
                let arrival = t + model.transportDelay + model.transportJitter * rng.uniform()
                events.append(SensorEvent(arrival: arrival, isCar: kind == 1, time: t, gyro: g, accel: a, temperature: temp))
                t += dt
            }
        }
        if recorded == nil {
            makeStream(config.glasses, kind: 0, rate: { $0.headRate }, force: { $0.headForce })
            if config.vehicleMode { makeStream(config.laptop, kind: 1, rate: { $0.laptopRate }, force: { $0.laptopForce }) }
            events.sort { $0.arrival < $1.arrival }
        }

        let tracker = HeadTracker(axisMap: map, tuning: config.tuning)
        tracker.setVehicleMode(config.vehicleMode)
        if config.vehicleMode, config.tuning.vehicleFollowSeconds > 0 { tracker.setFollow(timeConstant: config.tuning.vehicleFollowSeconds) }

        // Frames.
        var rendered: [(t: Double, r: simd_quatd, truth: simd_quatd)] = []
        var ei = 0
        let frameDt = 1 / config.refreshHz
        var vsync = 1.0
        let end = truth.last!.time - config.displayLatency - 0.2
        while vsync < end {
            let latch = vsync - config.latchLead
            if let trace = debugTrackerTrace, Int(vsync * config.refreshHz) % Int(config.refreshHz / 4) == 0 { trace(vsync, tracker) }
            if let trace = debugBiasTrace, Int(vsync * config.refreshHz) % Int(config.refreshHz * 10) == 0 {
                trace(vsync, lastGlassesBias, tracker.currentStats.gyroBias)
            }
            while ei < events.count, events[ei].arrival <= latch {
                let e = events[ei]
                if !e.isCar {
                    let rg = gyroToRaw * e.gyro, ra = accelToRaw * e.accel
                    tracker.ingest(ImuSample(timestampNs: UInt64(e.time * 1e9), gyro: SIMD3<Float>(rg), accel: SIMD3<Float>(ra),
                                             temperatureC: Float(e.temperature)), hostTime: e.arrival)
                } else {
                    tracker.ingestCar(gyro: e.gyro, accel: e.accel, hostTime: e.arrival)
                }
                ei += 1
            }
            let r = tracker.pose(at: vsync + config.predictionOffset).predicted
            let photon = truthAt(vsync + config.displayLatency)
            // What the image should have been drawn for: head in the world, or head relative to the car.
            let target = config.vehicleMode ? photon.car.inverse * photon.head : photon.head
            rendered.append((vsync, r, target))
            vsync += frameDt
        }

        // Align the tracker's frame with the truth frame (constant offset: recenter, laptop mounting yaw).
        var acc = simd_quatd(vector: .zero)
        var ref: simd_quatd?
        for f in rendered where f.t >= settle && f.t < settle + 2 {
            var a = f.r * f.truth.inverse
            if let r0 = ref, simd_dot(r0.vector, a.vector) < 0 { a = simd_quatd(vector: -a.vector) }
            if ref == nil { ref = a }
            acc = simd_quatd(vector: acc.vector + a.vector)
        }
        let align = simd_normalize(acc)
        var frames: [FrameRecord] = []
        for f in rendered where f.t >= settle {
            // Error as seen from the head: rotation from where the view should be to where it is.
            let e = (align * f.truth).inverse * f.r
            let v = (e.real < 0 ? -e.imag : e.imag) * 2 * 180 / .pi     // small-angle vector, degrees
            frames.append(FrameRecord(time: f.t, errorX: v.y, errorY: v.x, truth: align * f.truth, rendered: f.r))
        }
        return (metrics(frames, refreshHz: config.refreshHz, slowWindow: slowWindow), frames)
    }

    /// `slowWindow`: seconds of the baseline that separates swim from drift (5 s for simulated truth;
    /// 1 s for replays, whose offline truth cannot separate slow bias from real motion).
    static func metrics(_ frames: [FrameRecord], refreshHz: Double, slowWindow: Double = 5) -> AnchorMetrics {
        guard frames.count > 10 else { return AnchorMetrics() }
        let n = frames.count
        func movingAverage(_ x: [Double], window: Int) -> [Double] {
            var out = [Double](repeating: 0, count: x.count)
            var prefix = [0.0]
            for v in x { prefix.append(prefix.last! + v) }
            for i in 0..<x.count {
                let a = max(0, i - window / 2), b = min(x.count, i + window / 2 + 1)
                out[i] = (prefix[b] - prefix[a]) / Double(b - a)
            }
            return out
        }
        let ex = frames.map(\.errorX), ey = frames.map(\.errorY)
        let w2 = Int(refreshHz * 0.5), w02 = Int(refreshHz * slowWindow)
        let lx2 = movingAverage(ex, window: w2), ly2 = movingAverage(ey, window: w2)
        let lx02 = movingAverage(ex, window: w02), ly02 = movingAverage(ey, window: w02)
        let ppd = pixelsPerDegree
        var jitter: [Double] = [], swim: [Double] = [], total: [Double] = []
        for i in 0..<n {
            jitter.append(hypot(ex[i] - lx2[i], ey[i] - ly2[i]) * ppd)
            swim.append(hypot(lx2[i] - lx02[i], ly2[i] - ly02[i]) * ppd)
            total.append(hypot(ex[i], ey[i]) * ppd)
        }
        func rms(_ a: [Double]) -> Double { sqrt(a.reduce(0) { $0 + $1 * $1 } / Double(a.count)) }
        func p95(_ a: [Double]) -> Double { a.sorted()[Int(Double(a.count) * 0.95)] }
        let driftMag = (0..<n).map { hypot(lx02[$0], ly02[$0]) * ppd }
        var m = AnchorMetrics()
        m.jitterRMS = rms(jitter); m.jitterP95 = p95(jitter)
        m.swimRMS = rms(swim); m.swimP95 = p95(swim)
        m.driftP2P = (driftMag.max() ?? 0) - (driftMag.min() ?? 0)
        m.driftX = ((lx02.max() ?? 0) - (lx02.min() ?? 0)) * ppd
        m.driftY = ((ly02.max() ?? 0) - (ly02.min() ?? 0)) * ppd
        m.maxError = total.max() ?? 0
        m.frames = n
        return m
    }
}
