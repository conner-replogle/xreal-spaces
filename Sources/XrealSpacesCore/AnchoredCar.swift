import Foundation
import simd

/// Car compensation for the glasses-anchored mode (the glasses' chip world-locks one canvas).
///
/// The canvas stays fixed in the world, so when the car turns it drifts away from car-forward. We rotate
/// the picture inside the canvas by the car's heading change (`slide`), smoothly, with no glasses command.
/// Once the slide nears the margin and the head is looking straight ahead (level, steady), the glasses are
/// told to recenter — their canvas jumps to the head direction — and the slide is re-based on the head's
/// angle relative to the car, so content stays at car-forward with no overshoot.
public struct AnchoredCarController: Sendable {
    public struct Config: Sendable, Equatable {
        /// How far the picture may slide inside the canvas before a recenter, degrees.
        public var margin = 6.0
        /// Slide scale (1 = exact); corrects a wrong canvas pixels-per-degree estimate.
        public var gain = 1.0
        /// Recenter once the slide reaches this fraction of the margin…
        public var triggerFraction = 0.7
        /// …and the head is within this fraction of the margin of car-forward (the new slide = −head yaw)…
        public var headYawFraction = 0.6
        /// …level within this many degrees (the glasses recenter on pitch too)…
        public var maxHeadPitch = 6.0
        /// …and turning slower than this (°/s) for `steadyTime` seconds.
        public var maxHeadSpeed = 8.0
        public var steadyTime = 0.5
        /// Minimum time between recenters, seconds.
        public var minInterval = 1.0
        public init() {}
    }

    public var config: Config
    public private(set) var pan = CanvasPan()
    private var steadySince: Double?
    private var lastRecenter = -Double.infinity
    public private(set) var recenters = 0

    public init(config: Config = Config()) { self.config = config }

    /// Call when the canvas was (re)anchored with the head looking along car-forward (start, manual recenter).
    public mutating func reset(carHeading: Double) {
        pan.glassesRecentered(carHeading: carHeading, headYawRelativeToCar: 0)
        steadySince = nil
    }

    /// Picture rotation inside the canvas, degrees (+ = content moves left, toward a left turn), clamped.
    public func slide(carHeading: Double) -> Double {
        let deg = pan.offset(carHeading: carHeading) * 180 / .pi * config.gain
        return max(-config.margin, min(config.margin, deg))
    }

    /// Unclamped slide, degrees.
    public func rawSlide(carHeading: Double) -> Double { pan.offset(carHeading: carHeading) * 180 / .pi * config.gain }

    /// Decides whether to recenter the glasses now. Returns the head yaw (rad) to re-base on if so.
    /// - Parameters: head yaw (rad, relative to car-forward), pitch (degrees), angular speed (°/s).
    public mutating func update(now: Double, carHeading: Double, headYaw: Double, headPitch: Double, headSpeed: Double) -> Double? {
        guard now - lastRecenter > config.minInterval else { return nil }
        let c = config
        let ready = abs(headYaw * 180 / .pi) < c.headYawFraction * c.margin && abs(headPitch) < c.maxHeadPitch && headSpeed < c.maxHeadSpeed
        if !ready { steadySince = nil; return nil }
        if steadySince == nil { steadySince = now }
        guard abs(rawSlide(carHeading: carHeading)) > c.triggerFraction * c.margin, now - steadySince! >= c.steadyTime else { return nil }
        steadySince = nil
        lastRecenter = now
        recenters += 1
        return headYaw
    }

    /// The glasses confirmed the recenter that was requested with these values.
    public mutating func recentered(carHeading: Double, headYaw: Double) {
        pan.glassesRecentered(carHeading: carHeading, headYawRelativeToCar: headYaw)
    }
}

/// Simulates the glasses-anchored car mode end to end: our tracker (car mode) and `AnchoredCarController`
/// on simulated glasses + MacBook IMUs, and a model of the glasses' own anchoring (world-locked canvas,
/// recentered on command after a delay). Measures where screen content appears relative to the car.
public enum AnchoredCarSimulator {
    /// Debug: called every simulated second with a description of the state.
    nonisolated(unsafe) public static var debugTrace: ((String) -> Void)?
    public struct Config: Sendable {
        public var pipeline = PipelineConfig()
        public var controller = AnchoredCarController.Config()
        /// Time from our recenter command until the glasses' canvas actually jumps, seconds.
        public var glassesRecenterDelay = 0.06
        /// Time until the glasses' reply reaches us (when we re-base the slide), seconds.
        public var replyDelay = 0.01
        /// Whether the glasses' recenter also takes the head's pitch (true on the One series).
        public var recenterIncludesPitch = true
        /// Canvas pixels per degree (error is reported in canvas pixels).
        public var canvasPixelsPerDegree = 41.5
        /// Compensate car turns at all (false = plain glasses anchoring in a car).
        public var compensate = true
        public init() { pipeline.vehicleMode = true }
    }

    public struct Result: Sendable, CustomStringConvertible {
        public var metrics: AnchorMetrics
        public var recenters: Int
        /// Visible jumps at recenters (px): mean and max.
        public var meanJump = 0.0, maxJump = 0.0
        public var description: String {
            metrics.description + String(format: " | recenters %d (jump mean %.1f px, max %.1f px)", recenters, meanJump, maxJump)
        }
    }

    public static func run(truth: [TruthSample], config: Config) -> Result {
        let step = truth[1].time - truth[0].time
        func truthAt(_ t: Double) -> TruthSample { truth[min(max(Int((t / step).rounded()), 0), truth.count - 1)] }
        // Reuse the pipeline simulator's sensor synthesis by running it once to get events (vehicle mode).
        var rng = SimRandom(seed: config.pipeline.seed)
        let map = AxisMap.xrealOne
        let gyroToRaw = map.gyro.inverse, accelToRaw = map.accel.inverse
        var events: [SensorEvent] = []
        func stream(_ model: SensorModel, car: Bool) {
            let dt = 1 / model.rateHz
            let bias = SIMD3(rng.gaussian(), rng.gaussian(), rng.gaussian()) * (model.gyroBiasMax / 2)
            let gsd = model.gyroNoiseDensity * sqrt(model.rateHz / 2), asd = model.accelNoiseDensity * sqrt(model.rateHz / 2)
            var t = rng.uniform() * dt
            while t < truth.last!.time - 0.1 {
                let s = truthAt(t)
                var g = (car ? s.laptopRate : s.headRate) + bias + SIMD3(rng.gaussian(), rng.gaussian(), rng.gaussian()) * gsd
                if model.gyroQuantum > 0 { g = (g / model.gyroQuantum).rounded(.toNearestOrEven) * model.gyroQuantum }
                let a = (car ? s.laptopForce : s.headForce) + SIMD3(rng.gaussian(), rng.gaussian(), rng.gaussian()) * asd
                events.append(SensorEvent(arrival: t + model.transportDelay + model.transportJitter * rng.uniform(), isCar: car, time: t, gyro: g, accel: a))
                t += dt
            }
        }
        stream(config.pipeline.glasses, car: false)
        stream(config.pipeline.laptop, car: true)
        events.sort { $0.arrival < $1.arrival }

        let tracker = HeadTracker(axisMap: map, tuning: config.pipeline.tuning)
        tracker.setVehicleMode(true)
        var controller = AnchoredCarController(config: config.controller)

        // Glasses' canvas anchor (world), pending recenters (apply time) and pending re-bases.
        func anchorFrom(_ head: simd_quatd) -> simd_quatd {
            config.recenterIncludesPitch ? Self.yawPitch(head) : HeadTracker.yawOnly(head)
        }
        var anchor: simd_quatd?
        var pendingAnchor: [(time: Double, sendTime: Double)] = []
        var pendingRebase: [(time: Double, car: Double, head: Double)] = []
        var carAtAnchor = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
        var initialAnchor = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
        var started = false

        var frames: [PipelineSimulator.FrameRecord] = []
        var jumps: [Double] = []
        var lastError: SIMD2<Double>?
        var justRecentered = false
        var ei = 0
        let frameDt = 1.0 / 120
        var t = 0.5
        let end = truth.last!.time - 0.3
        while t < end {
            while ei < events.count, events[ei].arrival <= t {
                let e = events[ei]
                if e.isCar {
                    tracker.ingestCar(gyro: e.gyro, accel: e.accel, hostTime: e.arrival)
                } else {
                    tracker.ingest(ImuSample(timestampNs: UInt64(e.time * 1e9), gyro: SIMD3<Float>(gyroToRaw * e.gyro),
                                             accel: SIMD3<Float>(accelToRaw * e.accel), temperatureC: 30), hostTime: e.arrival)
                }
                ei += 1
            }
            let s = truthAt(t)
            if !started, t > 3.5 {
                // Initial anchor: user recenters while looking along car-forward.
                started = true
                tracker.recenter()
                anchor = anchorFrom(s.head)
                initialAnchor = anchor!
                carAtAnchor = s.car
                controller.reset(carHeading: tracker.vehicleHeading)
            }
            guard started, anchor != nil else { t += frameDt; continue }

            // Our controller (same logic as the app).
            let pose = tracker.pose(at: t).pose
            let f = pose.orientation.act(SIMD3(0, 0, -1))
            let headYaw = atan2(-f.x, -f.z)
            let pitch = asin(max(-1, min(1, f.y))) * 180 / .pi
            let speed = simd_length(pose.angularVelocity) * 180 / .pi
            if config.compensate, let hy = controller.update(now: t, carHeading: tracker.vehicleHeading, headYaw: headYaw, headPitch: pitch, headSpeed: speed) {
                pendingAnchor.append((t + config.glassesRecenterDelay, t))
                pendingRebase.append((t + config.replyDelay, tracker.vehicleHeading, hy))
            }
            for r in pendingRebase where r.time <= t { controller.recentered(carHeading: r.car, headYaw: r.head) }
            pendingRebase.removeAll { $0.time <= t }
            for p in pendingAnchor where p.time <= t {
                anchor = anchorFrom(s.head)       // the glasses re-anchor at the head direction when they act
                justRecentered = true
            }
            pendingAnchor.removeAll { $0.time <= t }

            // Where the screen centre appears in the world vs. where it should be (fixed to the car).
            let slide = config.compensate ? controller.slide(carHeading: tracker.vehicleHeading) : 0
            let inCanvas = simd_quatd(angle: slide * .pi / 180, axis: SIMD3(0, 1, 0)).act(SIMD3<Double>(0, 0, -1))
            let shown = anchor!.act(inCanvas)
            // Content should stay where it started relative to the car: initial anchor, carried by the car's rotation.
            let target = (s.car * carAtAnchor.inverse * initialAnchor).act(SIMD3<Double>(0, 0, -1))
            // Error in the head's view: yaw/pitch difference of the two directions.
            let toHead = s.head.inverse
            let ds = toHead.act(shown), dt = toHead.act(target)
            let ex = (atan2(ds.x, -ds.z) - atan2(dt.x, -dt.z)) * 180 / .pi
            let ey = (asin(max(-1, min(1, ds.y))) - asin(max(-1, min(1, dt.y)))) * 180 / .pi
            let err = SIMD2(ex, ey)
            if justRecentered, let le = lastError { jumps.append(simd_length(err - le) * config.canvasPixelsPerDegree); justRecentered = false }
            lastError = err
            frames.append(PipelineSimulator.FrameRecord(time: t, errorX: ex, errorY: ey))
            if let trace = debugTrace, Int(t * 120) % 120 == 0 {
                func yaw(_ q: simd_quatd) -> Double { HeadTracker.yaw(of: q) * 180 / .pi }
                func yawOf(_ v: SIMD3<Double>) -> Double { atan2(-v.x, -v.z) * 180 / .pi }
                trace(String(format: "t=%5.1f carYaw %+7.1f headYawWorld %+7.1f | vehHeading %+7.1f slide %+5.1f trackerHeadYaw %+5.1f | anchorYaw %+7.1f shown %+7.1f target %+7.1f err %+6.1f",
                             t, yaw(s.car), yaw(s.head), tracker.vehicleHeading * 180 / .pi, slide, headYaw * 180 / .pi,
                             yaw(anchor!), yawOf(shown), yawOf(target), ex))
            }
            t += frameDt
        }
        var r = Result(metrics: PipelineSimulator.metrics(frames, refreshHz: 120), recenters: controller.recenters)
        // Metrics use the 1S display's px/deg; rescale to canvas px.
        let k = config.canvasPixelsPerDegree / PipelineSimulator.pixelsPerDegree
        r.metrics.jitterRMS *= k; r.metrics.jitterP95 *= k; r.metrics.swimRMS *= k; r.metrics.swimP95 *= k
        r.metrics.driftP2P *= k; r.metrics.driftX *= k; r.metrics.driftY *= k; r.metrics.maxError *= k
        if !jumps.isEmpty { r.meanJump = jumps.reduce(0, +) / Double(jumps.count); r.maxJump = jumps.max()! }
        return r
    }

    /// Yaw and pitch of an orientation, roll removed.
    static func yawPitch(_ q: simd_quatd) -> simd_quatd {
        let f = q.act(SIMD3<Double>(0, 0, -1))
        let yaw = atan2(-f.x, -f.z), pitch = asin(max(-1, min(1, f.y)))
        return simd_quatd(angle: yaw, axis: SIMD3(0, 1, 0)) * simd_quatd(angle: pitch, axis: SIMD3(1, 0, 0))
    }
}

/// Glasses-anchored 3D mode with re-anchoring (works with car turns *and* looking around).
///
/// We render the scene into the glasses' anchored canvas from a camera we control. When the canvas is
/// re-anchored (glasses recenter → canvas centred on the head), our camera is set to the head's orientation
/// relative to the car at that moment, so content stays put. Between recenters the canvas is world-locked
/// while the car turns, so the camera rotates by the car's heading change. A recenter is requested whenever
/// the head's view nears the canvas edge — in any direction, for any reason (car turned or you looked away).
public struct AnchoredSpaceController: Sendable {
    public struct Config: Sendable, Equatable {
        /// Recenter when the view direction is this far (degrees) from the canvas centre horizontally /
        /// vertically. The 1S canvas is ~78° × 26° and the view ~46° × 29°.
        public var yawThreshold = 10.0
        public var pitchThreshold = 4.0
        /// The head must turn slower than this (°/s) for `steadyTime` seconds (re-anchor while the eye rests).
        public var maxHeadSpeed = 15.0
        public var steadyTime = 0.1
        public var minInterval = 0.25
        public init() {}
    }

    public var config: Config
    /// Camera (canvas centre) relative to the car at the last re-anchor: yaw (rad, + left) and pitch (rad, + up).
    public private(set) var cameraYaw = 0.0, cameraPitch = 0.0
    public private(set) var headingAtAnchor = 0.0
    /// Car attitude at the last re-anchor (full 3D compensation of turns *and* bumps).
    public private(set) var attitudeAtAnchor: simd_quatd?
    public private(set) var recenters = 0
    private var steadySince: Double?
    private var lastRecenter = -Double.infinity

    public init(config: Config = Config()) { self.config = config }

    /// The canvas was anchored with the head at (yaw, pitch) relative to the car.
    public mutating func anchored(headYaw: Double, headPitch: Double, carHeading: Double, carAttitude: simd_quatd? = nil) {
        cameraYaw = headYaw
        cameraPitch = headPitch
        headingAtAnchor = carHeading
        attitudeAtAnchor = carAttitude
    }

    /// Full 3D camera: the canvas stayed in the world while the car rotated by `carRotation` (in the car
    /// frame) since the anchor, so the camera is that rotation undone, then the anchor direction.
    public func cameraRotation(carRotation: simd_quatd) -> simd_quatd {
        carRotation.inverse * simd_quatd(angle: cameraYaw, axis: SIMD3(0, 1, 0)) * simd_quatd(angle: cameraPitch, axis: SIMD3(1, 0, 0))
    }

    /// Camera orientation (relative to the car) to render with now: the anchor direction carried back by
    /// the car's turn since then (the canvas stayed in the world while the car rotated).
    public func camera(carHeading: Double) -> (yaw: Double, pitch: Double) {
        (cameraYaw - (carHeading - headingAtAnchor), cameraPitch)
    }

    public func cameraRotation(carHeading: Double) -> simd_quatd {
        let c = camera(carHeading: carHeading)
        return simd_quatd(angle: c.yaw, axis: SIMD3(0, 1, 0)) * simd_quatd(angle: c.pitch, axis: SIMD3(1, 0, 0))
    }

    /// An angular rectangle (degrees): centre yaw (+ left) / pitch (+ up) and half extents.
    public struct AngularRect: Sendable, Equatable {
        public var yaw: Double, pitch: Double, halfWidth: Double, halfHeight: Double
        public init(yaw: Double, pitch: Double, halfWidth: Double, halfHeight: Double) {
            self.yaw = yaw; self.pitch = pitch; self.halfWidth = halfWidth; self.halfHeight = halfHeight
        }
        func intersection(_ o: AngularRect) -> AngularRect? {
            let x0 = max(yaw - halfWidth, o.yaw - o.halfWidth), x1 = min(yaw + halfWidth, o.yaw + o.halfWidth)
            let y0 = max(pitch - halfHeight, o.pitch - o.halfHeight), y1 = min(pitch + halfHeight, o.pitch + o.halfHeight)
            guard x1 > x0, y1 > y0 else { return nil }
            return AngularRect(yaw: (x0 + x1) / 2, pitch: (y0 + y1) / 2, halfWidth: (x1 - x0) / 2, halfHeight: (y1 - y0) / 2)
        }
        func contains(_ o: AngularRect, tolerance: Double) -> Bool {
            o.yaw - o.halfWidth >= yaw - halfWidth - tolerance && o.yaw + o.halfWidth <= yaw + halfWidth + tolerance &&
            o.pitch - o.halfHeight >= pitch - halfHeight - tolerance && o.pitch + o.halfHeight <= pitch + halfHeight + tolerance
        }
    }

    /// Content-aware recentering: only when part of a screen you can see falls outside the glasses' canvas
    /// (for `needTime`, with the head reasonably steady). Looking at empty space or at the keyboard, or moving
    /// within the canvas, never recenters.
    /// - Parameters: head yaw/pitch relative to the car/room (rad); screens as angular rects in the same
    ///   frame (yaw + left, degrees); view and canvas half extents (degrees).
    public mutating func updateContentAware(now: Double, carHeading: Double, headYaw: Double, headPitch: Double, headSpeed: Double,
                                            screens: [AngularRect], viewHalf: (w: Double, h: Double), canvasHalf: (w: Double, h: Double),
                                            needTime: Double = 0.3, tolerance: Double = 0.5) -> Bool {
        guard now - lastRecenter > config.minInterval else { return false }
        let cam = camera(carHeading: carHeading)
        let view = AngularRect(yaw: headYaw * 180 / .pi, pitch: headPitch * 180 / .pi, halfWidth: viewHalf.w, halfHeight: viewHalf.h)
        let canvas = AngularRect(yaw: cam.yaw * 180 / .pi, pitch: cam.pitch * 180 / .pi, halfWidth: canvasHalf.w, halfHeight: canvasHalf.h)
        let cutOff = screens.contains { s in
            guard let visible = s.intersection(view) else { return false }
            return !canvas.contains(visible, tolerance: tolerance)
        }
        guard cutOff, headSpeed < config.maxHeadSpeed else { steadySince = nil; return false }
        if steadySince == nil { steadySince = now }
        guard now - steadySince! >= needTime else { return false }
        steadySince = nil
        lastRecenter = now
        recenters += 1
        return true
    }

    /// Whether to recenter now. Head yaw/pitch relative to the car (rad), head angular speed (°/s).
    public mutating func update(now: Double, carHeading: Double, headYaw: Double, headPitch: Double, headSpeed: Double) -> Bool {
        guard now - lastRecenter > config.minInterval else { return false }
        let cam = camera(carHeading: carHeading)
        let dy = abs(remainder(headYaw - cam.yaw, 2 * .pi)) * 180 / .pi
        let dp = abs(headPitch - cam.pitch) * 180 / .pi
        guard dy > config.yawThreshold || dp > config.pitchThreshold else { steadySince = nil; return false }
        guard headSpeed < config.maxHeadSpeed else { steadySince = nil; return false }
        if steadySince == nil { steadySince = now }
        guard now - steadySince! >= config.steadyTime else { return false }
        steadySince = nil
        lastRecenter = now
        recenters += 1
        return true
    }
}

extension AnchoredCarSimulator {
    /// Simulates the 3D re-anchoring design (`AnchoredSpaceController`). Content: the screen centre fixed at
    /// car-forward.
    public static func runReanchoring(truth: [TruthSample], config: Config, space: AnchoredSpaceController.Config = .init(),
                                      full3D: Bool = false, contentAware: Bool = false) -> Result {
        let step = truth[1].time - truth[0].time
        func truthAt(_ t: Double) -> TruthSample { truth[min(max(Int((t / step).rounded()), 0), truth.count - 1)] }
        var rng = SimRandom(seed: config.pipeline.seed)
        let map = AxisMap.xrealOne
        let gyroToRaw = map.gyro.inverse, accelToRaw = map.accel.inverse
        var events: [SensorEvent] = []
        func stream(_ model: SensorModel, car: Bool) {
            let dt = 1 / model.rateHz
            let bias = SIMD3(rng.gaussian(), rng.gaussian(), rng.gaussian()) * (model.gyroBiasMax / 2)
            let gsd = model.gyroNoiseDensity * sqrt(model.rateHz / 2), asd = model.accelNoiseDensity * sqrt(model.rateHz / 2)
            var t = rng.uniform() * dt
            while t < truth.last!.time - 0.1 {
                let s = truthAt(t)
                var g = (car ? s.laptopRate : s.headRate) + bias + SIMD3(rng.gaussian(), rng.gaussian(), rng.gaussian()) * gsd
                if model.gyroQuantum > 0 { g = (g / model.gyroQuantum).rounded(.toNearestOrEven) * model.gyroQuantum }
                let a = (car ? s.laptopForce : s.headForce) + SIMD3(rng.gaussian(), rng.gaussian(), rng.gaussian()) * asd
                events.append(SensorEvent(arrival: t + model.transportDelay + model.transportJitter * rng.uniform(), isCar: car, time: t, gyro: g, accel: a))
                t += dt
            }
        }
        stream(config.pipeline.glasses, car: false)
        stream(config.pipeline.laptop, car: true)
        events.sort { $0.arrival < $1.arrival }

        let tracker = HeadTracker(axisMap: map, tuning: config.pipeline.tuning)
        tracker.setVehicleMode(true)
        var ctl = AnchoredSpaceController(config: space)
        func yawPitch(_ q: simd_quatd) -> (Double, Double) {
            let f = q.act(SIMD3<Double>(0, 0, -1)); return (atan2(-f.x, -f.z), asin(max(-1, min(1, f.y))))
        }
        var anchor: simd_quatd?
        var pending: [(apply: Double, yaw: Double, pitch: Double, heading: Double)] = []
        var target0 = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)   // world orientation of the content at start
        var car0 = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
        var frames: [PipelineSimulator.FrameRecord] = []
        var jumps: [Double] = []
        var lastErr: SIMD2<Double>?
        var jumpFrame = false
        var ei = 0
        var t = 0.5
        let end = truth.last!.time - 0.3
        while t < end {
            while ei < events.count, events[ei].arrival <= t {
                let e = events[ei]
                if e.isCar { tracker.ingestCar(gyro: e.gyro, accel: e.accel, hostTime: e.arrival) }
                else { tracker.ingest(ImuSample(timestampNs: UInt64(e.time * 1e9), gyro: SIMD3<Float>(gyroToRaw * e.gyro), accel: SIMD3<Float>(accelToRaw * e.accel), temperatureC: 30), hostTime: e.arrival) }
                ei += 1
            }
            let s = truthAt(t)
            let pose = tracker.pose(at: t).pose
            let (hy, hp) = yawPitch(pose.orientation)
            if anchor == nil {
                guard t > 3.5 else { t += 1.0 / 120; continue }
                tracker.recenter()
                anchor = AnchoredCarSimulator.yawPitch(s.head)
                ctl.anchored(headYaw: 0, headPitch: 0, carHeading: tracker.vehicleHeading, carAttitude: tracker.vehicleAttitude)
                car0 = s.car
                target0 = anchor!            // content starts at the canvas centre
                t += 1.0 / 120
                continue
            }
            let speed = simd_length(pose.angularVelocity) * 180 / .pi
            let screen = AnchoredSpaceController.AngularRect(yaw: 0, pitch: 0, halfWidth: 20, halfHeight: 11.5)
            let wants = contentAware
                ? ctl.updateContentAware(now: t, carHeading: tracker.vehicleHeading, headYaw: hy, headPitch: hp, headSpeed: speed,
                                         screens: [screen], viewHalf: (23, 14.5), canvasHalf: (38.9, 12.8))
                : ctl.update(now: t, carHeading: tracker.vehicleHeading, headYaw: hy, headPitch: hp, headSpeed: speed)
            if wants {
                pending.append((t + config.glassesRecenterDelay, hy, hp, tracker.vehicleHeading))
            }
            for p in pending where p.apply <= t {
                // The glasses re-anchor at the head; we set our camera to where the head was (relative to the car).
                anchor = AnchoredCarSimulator.yawPitch(s.head)
                // Use the head pose at apply time (the app re-bases when the glasses act, using the latest pose).
                ctl.anchored(headYaw: hy, headPitch: hp, carHeading: tracker.vehicleHeading, carAttitude: tracker.vehicleAttitude)
                jumpFrame = true
            }
            pending.removeAll { $0.apply <= t }
            // Content direction in the car frame = forward; inside the canvas it appears at camera⁻¹ · forward.
            let cam = full3D && ctl.attitudeAtAnchor != nil
                ? ctl.cameraRotation(carRotation: tracker.vehicleRotation(since: ctl.attitudeAtAnchor!))
                : ctl.cameraRotation(carHeading: tracker.vehicleHeading)
            let shown = anchor!.act(cam.inverse.act(SIMD3<Double>(0, 0, -1)))
            let target = (s.car * car0.inverse * target0).act(SIMD3<Double>(0, 0, -1))
            let toHead = s.head.inverse
            let a = toHead.act(shown), b = toHead.act(target)
            let ex = remainder(atan2(a.x, -a.z) - atan2(b.x, -b.z), 2 * .pi) * 180 / .pi
            let ey = (asin(max(-1, min(1, a.y))) - asin(max(-1, min(1, b.y)))) * 180 / .pi
            let err = SIMD2(ex, ey)
            if jumpFrame, let le = lastErr { jumps.append(simd_length(err - le) * config.canvasPixelsPerDegree); jumpFrame = false }
            lastErr = err
            frames.append(PipelineSimulator.FrameRecord(time: t, errorX: ex, errorY: ey))
            t += 1.0 / 120
        }
        var r = Result(metrics: PipelineSimulator.metrics(frames, refreshHz: 120), recenters: ctl.recenters)
        let k = config.canvasPixelsPerDegree / PipelineSimulator.pixelsPerDegree
        r.metrics.jitterRMS *= k; r.metrics.jitterP95 *= k; r.metrics.swimRMS *= k; r.metrics.swimP95 *= k
        r.metrics.driftP2P *= k; r.metrics.driftX *= k; r.metrics.driftY *= k; r.metrics.maxError *= k
        if !jumps.isEmpty { r.meanJump = jumps.reduce(0, +) / Double(jumps.count); r.maxJump = jumps.max()! }
        return r
    }
}
