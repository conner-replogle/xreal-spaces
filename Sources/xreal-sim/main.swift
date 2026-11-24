import Foundation
import XrealSpacesCore

// xreal-sim — measures how steady the anchored screens are for simulated motion.
//
//   swift run -c release xreal-sim [--scenario stationary|desk|car|carLooking|all] [--duration 60]
//        [--latency 20[,30]] [--pred 0,10,20,30] [--car] [--ideal] [--kp 0.1] [--ca|--cv] [--rate-tau 6]
//        [--replay recording.txt] [--no-rest] [--car-lp Hz] [--rel-bias s] [--follow s] [--bias-gate °/s] [--bias-tau s]
//        [--seed 1] [--csv out.csv]

let args = Array(CommandLine.arguments.dropFirst())
func value(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
func list(_ name: String, _ def: [Double]) -> [Double] {
    value(name).map { $0.split(separator: ",").compactMap { Double($0) } } ?? def
}
let flag = { (n: String) in args.contains(n) }

let scenarios: [MotionScenario.Kind] = {
    let s = value("--scenario") ?? "all"
    return s == "all" ? MotionScenario.Kind.allCases : s.split(separator: ",").compactMap { MotionScenario.Kind(rawValue: String($0)) }
}()
let duration = Double(value("--duration") ?? "60") ?? 60
let latencies = list("--latency", [20])
let preds = list("--pred", [0, 10, 20, 30])
let seed = UInt64(value("--seed") ?? "1") ?? 1

var base = PipelineConfig()
if let kp = value("--kp").flatMap(Double.init) { base.tuning.gravityGain = kp }
if let tau = value("--rate-tau").flatMap(Double.init) { base.tuning.rateTau = tau / 1000 }
if let tau = value("--accel-tau").flatMap(Double.init) { base.tuning.accelTau = tau / 1000 }
if flag("--ca") { base.tuning.predictAcceleration = true }
if flag("--cv") { base.tuning.predictAcceleration = false }
if let v = value("--car-lp").flatMap(Double.init) { base.tuning.carCutoffHz = v }
// --adaptive gainStill,fullSpeedDegPerSec   (e.g. 0.4,20) · --no-adaptive
if let v = value("--adaptive") {
    let p = v.split(separator: ",").compactMap { Double($0) }
    base.tuning.adaptivePrediction = true
    if p.count > 0 { base.tuning.predictionGainStill = p[0] }
    if p.count > 1 { base.tuning.predictionFullSpeed = p[1] * .pi / 180 }
}
if flag("--no-adaptive") { base.tuning.adaptivePrediction = false }
if flag("--warmup") { base.glasses = .xreal1SWarmup }
if flag("--eskf") { base.tuning.useESKF = true }
if flag("--mahony") { base.tuning.useESKF = false }
if let v = value("--rel-bias").flatMap(Double.init) { base.tuning.relativeBiasTau = v }
if let v = value("--follow").flatMap(Double.init) { base.tuning.vehicleFollowSeconds = v }
if let v = value("--bias-gate").flatMap(Double.init) { base.tuning.biasStillThreshold = v * .pi / 180 }
if let v = value("--bias-tau").flatMap(Double.init) { base.tuning.biasTau = v }
if flag("--ideal") { base.glasses = .ideal; base.laptop = .ideal; base.laptop.rateHz = 400 }

// Glasses-anchored car mode: xreal-sim --anchored-car [--scenario car|carLooking] [--margin 6] [--recenter-delay 0.06]
//   [--no-compensate] [--yaw-only-recenter] [--duration 120]
if flag("--anchored-car") {
    var c = AnchoredCarSimulator.Config()
    c.pipeline.tuning = base.tuning
    if let v = value("--margin").flatMap(Double.init) { c.controller.margin = v }
    if let v = value("--recenter-delay").flatMap(Double.init) { c.glassesRecenterDelay = v }
    if let v = value("--trigger").flatMap(Double.init) { c.controller.triggerFraction = v }
    if let v = value("--interval").flatMap(Double.init) { c.controller.minInterval = v }
    if let v = value("--steady").flatMap(Double.init) { c.controller.steadyTime = v }
    if let v = value("--reply-delay").flatMap(Double.init) { c.replyDelay = v }
    if flag("--yaw-only-recenter") { c.recenterIncludesPitch = false }
    let kinds = (value("--scenario") ?? "car,carLooking").split(separator: ",").compactMap { MotionScenario.Kind(rawValue: String($0)) }
    for kind in kinds {
        let truth = MotionScenario(kind: kind, duration: duration, seed: seed).generate()
        if flag("--reanchor") {
            var sp = AnchoredSpaceController.Config()
            if let v = value("--yaw-thr").flatMap(Double.init) { sp.yawThreshold = v }
            if let v = value("--pitch-thr").flatMap(Double.init) { sp.pitchThreshold = v }
            if let v = value("--max-speed").flatMap(Double.init) { sp.maxHeadSpeed = v }
            if let v = value("--steady").flatMap(Double.init) { sp.steadyTime = v }
            let r = AnchoredCarSimulator.runReanchoring(truth: truth, config: c, space: sp, full3D: flag("--full3d"), contentAware: flag("--content-aware"))
            print("\(kind.rawValue.padding(toLength: 11, withPad: " ", startingAt: 0)) 3D re-anchor \(r)")
            continue
        }
        for comp in flag("--no-compensate") ? [false] : [false, true] {
            var cc = c
            cc.compensate = comp
            let r = AnchoredCarSimulator.run(truth: truth, config: cc)
            print("\(kind.rawValue.padding(toLength: 11, withPad: " ", startingAt: 0)) \(comp ? "car mode   " : "plain glass") \(r)")
        }
    }
    exit(0)
}

// Replay a real recording: xreal-sim --replay path [--car] [--latency …] [--pred …]
if let path = value("--replay") {
    do {
        let rec = try RecordingReplay.load(path: path)
        print(String(format: "replay %@: %.1f s, %d sensor events%@ — jitter/swim only (truth is reconstructed offline)",
                     (path as NSString).lastPathComponent, rec.duration, rec.events.count, rec.hasCar ? ", with MacBook data" : ""))
        print("tuning: \(base.tuning)")
        for lat in latencies {
            for p in preds {
                var c = base
                c.displayLatency = lat / 1000
                c.predictionOffset = p / 1000
                c.vehicleMode = flag("--car") && rec.hasCar
                let (m, _) = PipelineSimulator.run(truth: rec.truth, config: c, recorded: rec.events, slowWindow: 1, settle: 2)
                print(String(format: "latency %2.0f ms, pred %2.0f ms: jitter %5.2f px rms (p95 %5.2f) | swim %5.2f px rms (p95 %5.2f)",
                             lat, p, m.jitterRMS, m.jitterP95, m.swimRMS, m.swimP95))
            }
        }
    } catch {
        print("replay failed: \(error.localizedDescription)")
    }
    exit(0)
}

print("tuning: \(base.tuning)\(flag("--ideal") ? "  [ideal sensors]" : "")   (1S: ≈\(Int(PipelineSimulator.pixelsPerDegree)) px per degree)")
for kind in scenarios {
    let truth = MotionScenario(kind: kind, duration: duration, seed: seed, restTime: flag("--no-rest") ? 0 : 3).generate()
    let carModes: [Bool] = (kind == .car || kind == .carLooking) ? (flag("--car") ? [true] : (flag("--no-car") ? [false] : [false, true])) : [false]
    for vehicle in carModes {
        print("\n== \(kind.rawValue)\(vehicle ? " (car mode)" : "") ==")
        for lat in latencies {
            for p in preds {
                var c = base
                c.displayLatency = lat / 1000
                c.predictionOffset = p / 1000
                c.vehicleMode = vehicle
                let (m, frames) = PipelineSimulator.run(truth: truth, config: c)
                print(String(format: "latency %2.0f ms, pred %2.0f ms: ", lat, p) + m.description)
                if let path = value("--csv") {
                    var csv = "time,errX_deg,errY_deg\n"
                    for f in frames { csv += String(format: "%.4f,%.5f,%.5f\n", f.time, f.errorX, f.errorY) }
                    try? csv.write(toFile: path, atomically: true, encoding: .utf8)
                }
            }
        }
    }
}
