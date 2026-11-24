import Foundation
import simd

/// Deterministic pseudo-random numbers (SplitMix64) so simulations are reproducible.
public struct SimRandom: Sendable {
    private var state: UInt64
    public init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    /// Uniform in [0, 1).
    public mutating func uniform() -> Double { Double(next() >> 11) / Double(1 << 53) }
    /// Standard normal (Box–Muller).
    public mutating func gaussian() -> Double {
        let u1 = max(uniform(), 1e-12), u2 = uniform()
        return sqrt(-2 * log(u1)) * cos(2 * .pi * u2)
    }
}

/// Band-limited random signal: a sum of sinusoids with random phases spread over a frequency band,
/// scaled to a target RMS. Smooth and differentiable, so angular rates are well defined.
public struct BandNoise: Sendable {
    private var freqs: [Double] = []
    private var phases: [Double] = []
    private var amp = 0.0

    public init(rms: Double, lowHz: Double, highHz: Double, components: Int = 24, random: inout SimRandom) {
        for i in 0..<components {
            let f = lowHz * pow(highHz / lowHz, (Double(i) + random.uniform()) / Double(components))
            freqs.append(f)
            phases.append(random.uniform() * 2 * .pi)
        }
        amp = rms * sqrt(2.0 / Double(components))
    }

    public func value(_ t: Double) -> Double {
        var v = 0.0
        for i in freqs.indices { v += sin(2 * .pi * freqs[i] * t + phases[i]) }
        return v * amp
    }

    /// Time derivative.
    public func rate(_ t: Double) -> Double {
        var v = 0.0
        for i in freqs.indices { v += 2 * .pi * freqs[i] * cos(2 * .pi * freqs[i] * t + phases[i]) }
        return v * amp
    }
}

/// Smooth point-to-point move (minimum jerk): returns (position fraction, rate fraction per second).
func minimumJerk(_ t: Double, start: Double, duration: Double) -> (Double, Double) {
    let x = (t - start) / duration
    if x <= 0 { return (0, 0) }
    if x >= 1 { return (1, 0) }
    let p = 10 * pow(x, 3) - 15 * pow(x, 4) + 6 * pow(x, 5)
    let v = (30 * pow(x, 2) - 60 * pow(x, 3) + 30 * pow(x, 4)) / duration
    return (p, v)
}

/// Ground truth at one instant.
public struct TruthSample: Sendable {
    public var time: Double
    /// Head orientation in the world (render convention: x right, y up, z back).
    public var head: simd_quatd
    /// Car body orientation in the world.
    public var car: simd_quatd
    /// Laptop (reference IMU) orientation in the world.
    public var laptop: simd_quatd
    /// Angular velocity, body frames, rad/s.
    public var headRate: SIMD3<Double>
    public var laptopRate: SIMD3<Double>
    /// Specific force, body frames, m/s².
    public var headForce: SIMD3<Double>
    public var laptopForce: SIMD3<Double>
}

/// A scripted motion: the car's motion in the world and the head's motion relative to the car.
/// Integrated at a fine time step to produce consistent orientations, rates and forces.
public struct MotionScenario: Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        /// Seated, trying to hold still (breathing, pulse, tremor, sway).
        case stationary
        /// At a desk, looking back and forth between two screens.
        case desk
        /// In a car: turns, lane changes, bumps, vibration, braking; head mostly forward.
        case car
        /// In a car, also looking between the screens.
        case carLooking
    }

    public let kind: Kind
    public let duration: Double
    /// The glasses lie still (e.g. on the desk) for this long before being put on — the moment the
    /// tracker can calibrate gyro bias. 0 = worn from the start.
    public var restTime = 3.0
    private let g = 9.80665

    // Head micro-motion (relative to the body/car), per axis: pitch (x), yaw (y), roll (z).
    private var breathing: [BandNoise] = []
    private var tremor: [BandNoise] = []
    private var sway: [BandNoise] = []
    // Car motion.
    private var bumpPitch: BandNoise
    private var bumpRoll: BandNoise
    private var vibration: [BandNoise] = []
    private var headLooks: [(start: Double, duration: Double, from: Double, to: Double)] = []
    private var carTurns: [(start: Double, duration: Double, angle: Double)] = []
    private var brakes: [(start: Double, duration: Double, decel: Double)] = []
    /// Laptop mounting tilt in the car.
    public var laptopMount = simd_quatd(angle: 0.25, axis: simd_normalize(SIMD3(1, 0, 0.3)))

    public init(kind: Kind, duration: Double = 60, seed: UInt64 = 1, restTime: Double = 3.0) {
        self.kind = kind
        self.duration = duration
        self.restTime = restTime
        // Stable per-scenario seed (String.hashValue is randomised per process).
        let kindSalt = kind.rawValue.unicodeScalars.reduce(UInt64(1469598103934665603)) { ($0 ^ UInt64($1.value)) &* 1099511628211 }
        var r = SimRandom(seed: seed &+ kindSalt)
        // Calibrated against a real "holding still" capture: ~1 °/s gyro spread, ~1.3° slow sway over 9 s.
        let deg = Double.pi / 180
        for scale in [1.0, 0.6, 0.4] {   // pitch, yaw, roll
            breathing.append(BandNoise(rms: 0.25 * deg * scale, lowHz: 0.15, highHz: 0.4, components: 6, random: &r))
            tremor.append(BandNoise(rms: 0.02 * deg * scale, lowHz: 4, highHz: 12, random: &r))
            sway.append(BandNoise(rms: 0.4 * deg * scale, lowHz: 0.02, highHz: 0.15, components: 8, random: &r))
        }
        bumpPitch = BandNoise(rms: 0.5 * deg, lowHz: 1, highHz: 3, random: &r)
        bumpRoll = BandNoise(rms: 0.35 * deg, lowHz: 0.8, highHz: 2.5, random: &r)
        for _ in 0..<3 { vibration.append(BandNoise(rms: 0.03 * deg, lowHz: 10, highHz: 25, random: &r)) }

        let looking = kind == .desk || kind == .carLooking
        if looking {
            // Glance between screen centres (±21°) every 2–5 s, 0.35–0.7 s moves.
            var t = 2.0, current = 0.0
            while t < duration - 1 {
                let target = current == 0 ? (r.uniform() < 0.5 ? -21.0 : 21.0) : (r.uniform() < 0.6 ? 0 : -current)
                let d = 0.35 + 0.35 * r.uniform()
                headLooks.append((t, d, current * deg, target * deg))
                current = target
                t += d + 2 + 3 * r.uniform()
            }
        }
        if kind == .car || kind == .carLooking {
            // City drive after a parked start: 90° turns, lane changes, braking.
            var t = Self.parkedTime + 2
            while t < duration - 8 {
                let pick = r.uniform()
                if pick < 0.4 {
                    carTurns.append((t, 4 + 3 * r.uniform(), (r.uniform() < 0.5 ? 90.0 : -90.0) * deg))
                    t += 10
                } else if pick < 0.75 {
                    let a = (r.uniform() < 0.5 ? 6.0 : -6.0) * deg
                    carTurns.append((t, 1.5, a))
                    carTurns.append((t + 1.5, 1.5, -a))
                    t += 5
                } else {
                    brakes.append((t, 2 + 2 * r.uniform(), 0.25 * g + 0.15 * g * r.uniform()))
                    t += 6
                }
            }
        }
    }

    private var inCar: Bool { kind == .car || kind == .carLooking }
    /// Car scenarios start parked (engine idling, no bumps) so sensors can calibrate, then drive.
    public static let parkedTime = 6.0
    /// 0 while parked, ramping to 1 over 2 s as the car pulls away.
    private func driving(_ t: Double) -> Double { min(1, max(0, (t - Self.parkedTime) / 2)) }

    /// Car yaw (world), its rate, and the car's speed-related lateral/longitudinal acceleration.
    private func carYaw(_ t: Double) -> (yaw: Double, rate: Double) {
        var yaw = 0.0, rate = 0.0
        for c in carTurns {
            let (p, v) = minimumJerk(t, start: c.start, duration: c.duration)
            yaw += c.angle * p
            rate += c.angle * v
        }
        return (yaw, rate)
    }

    private func longitudinalAccel(_ t: Double) -> Double {
        var a = 0.0
        for b in brakes where t >= b.start && t <= b.start + b.duration {
            let x = (t - b.start) / b.duration
            a -= b.decel * sin(.pi * x)     // smooth onset/release
        }
        return a
    }

    /// Head orientation relative to the car body (or the room) as Euler-ish angles, and their rates.
    private func headRelative(_ t: Double) -> (angles: SIMD3<Double>, rates: SIMD3<Double>) {
        var a = SIMD3<Double>.zero, r = SIMD3<Double>.zero
        // Lying still before being put on (then the normal micro-motion takes over).
        if t < restTime { return (a, r) }
        for i in 0..<3 {
            a[i] = breathing[i].value(t) + tremor[i].value(t) + sway[i].value(t)
            r[i] = breathing[i].rate(t) + tremor[i].rate(t) + sway[i].rate(t)
        }
        // Each look moves from the previous target to a new one; summing the deltas gives the current yaw.
        for l in headLooks where t >= l.start {
            let (p, v) = minimumJerk(t, start: l.start, duration: l.duration)
            a.y += (l.to - l.from) * p
            r.y += (l.to - l.from) * v
        }
        if inCar {
            // Passive head pitch under braking (head nods forward ≈ 1.5° per 0.3 g, slight lag ignored).
            let ax = longitudinalAccel(t)
            a.x += -ax / (0.3 * g) * 1.5 * .pi / 180
        }
        return (a, r)
    }

    private static func quat(_ angles: SIMD3<Double>) -> simd_quatd {
        // yaw (about up), then pitch (about right), then roll (about back).
        simd_quatd(angle: angles.y, axis: SIMD3(0, 1, 0)) * simd_quatd(angle: angles.x, axis: SIMD3(1, 0, 0)) * simd_quatd(angle: angles.z, axis: SIMD3(0, 0, 1))
    }

    /// Samples the truth on a fixed grid. Rates/forces are computed by finite differences of the
    /// orientations so everything is exactly consistent.
    public func generate(step: Double = 0.0005) -> [TruthSample] {
        let n = Int(duration / step) + 2
        var out: [TruthSample] = []
        out.reserveCapacity(n)
        func carOrientation(_ t: Double) -> simd_quatd {
            guard inCar else { return simd_quatd(ix: 0, iy: 0, iz: 0, r: 1) }
            let d = driving(t)
            var pitch = bumpPitch.value(t) * d, roll = bumpRoll.value(t) * d
            // Engine idle vibration is small; road vibration once driving.
            let v = 0.25 + 0.75 * d
            pitch += vibration[0].value(t) * v; roll += vibration[2].value(t) * v
            // Body pitches back under braking (nose dives) — small.
            pitch += longitudinalAccel(t) / g * 0.6 * .pi / 180
            return Self.quat(SIMD3(pitch, carYaw(t).yaw + vibration[1].value(t) * v, roll))
        }
        func headOrientation(_ t: Double, car: simd_quatd) -> simd_quatd {
            car * Self.quat(headRelative(t).angles)
        }
        func bodyRate(_ q0: simd_quatd, _ q1: simd_quatd, _ dt: Double) -> SIMD3<Double> {
            let d = q0.inverse * q1
            let a = d.angle
            return a < 1e-12 ? .zero : d.axis * (a / dt)
        }
        let speed = 14.0   // m/s, for cornering acceleration
        for i in 0..<n {
            let t = Double(i) * step
            let c0 = carOrientation(t), c1 = carOrientation(t + step)
            let h0 = headOrientation(t, car: c0), h1 = headOrientation(t + step, car: c1)
            let l0 = c0 * laptopMount, l1 = c1 * laptopMount
            // World linear acceleration of the car (and everything in it).
            var aWorld = SIMD3<Double>.zero
            if inCar {
                let fwd = c0.act(SIMD3(0, 0, -1)), left = c0.act(SIMD3(-1, 0, 0))
                aWorld += fwd * longitudinalAccel(t)
                aWorld += left * (speed * carYaw(t).rate)       // centripetal toward the turn
            }
            let fWorld = SIMD3(0, g, 0) + aWorld
            out.append(TruthSample(time: t, head: h0, car: c0, laptop: l0,
                                   headRate: bodyRate(h0, h1, step), laptopRate: bodyRate(l0, l1, step),
                                   headForce: h0.inverse.act(fWorld), laptopForce: l0.inverse.act(fWorld)))
        }
        return out
    }
}
