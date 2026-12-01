import Foundation
import XrealSpacesCore

/// Persistent user settings (UserDefaults, JSON-encoded).
/// How the screens are kept fixed in space.
enum OutputMode: String, Codable, CaseIterable {
    /// The glasses' chip anchors a 3840x1080 UltraWide canvas (steadiest); the Mac composes it flat.
    case glassesAnchored
    /// The Mac renders the screens in 3D from the head pose (works with any glasses mode).
    case macTracked
    /// Host render: the Mac renders the screens in 3D and stamps each frame with its head pose; the glasses'
    /// X1 chip re-aims every strip of the frame to the newest head pose as it lights up (late warp). Screens
    /// anywhere, no recentering, no visible render latency. Needs glasses firmware 2.1.0 or later.
    case hostRender

    /// The Mac draws the 3D space from the head pose (as opposed to the glasses' one flat canvas).
    var rendersFromHead: Bool { self != .glassesAnchored }
}

struct Settings: Codable, Equatable {
    var outputMode = OutputMode.hostRender
    /// Level correction for the view, degrees (pitch up +, roll left +): fixes screens that look tilted
    /// because the displays sit at an angle to the motion sensor, or the glasses sit tilted on the face.
    /// Head-tracking filter: the Kalman filter (default) or the classic complementary filter.
    var classicFilter = false
    var levelPitch = 0.0
    var levelRoll = 0.0
    /// Gyro bias of the glasses (render frame, rad/s) from the last still calibration; reused at start.
    var savedGyroBias: [Double]? = nil
    /// Learned bias change per °C (rad/s/°C) — warm-up drift compensation carried across sessions.
    var savedBiasPerDegree: [Double]? = nil
    /// Which estimator produced the saved calibration (2 = Kalman filter with rest detection). Older
    /// calibrations could include head motion, so they are discarded.
    var calibrationVersion: Int? = nil
    /// Glasses-anchored car mode: how far the picture may slide inside the canvas before the glasses
    /// recenter (degrees), the slide scale (1 = exact) and the canvas' pixels per degree at its centre.
    var carSlideMarginDegrees = 6.0
    var carCompensationStrength = 1.0
    var canvasPixelsPerDegree = 41.5
    var refreshRate = 60.0
    /// Host render: the half-angle tangent of the glasses' displays, from their factory calibration.
    var hostRenderTanX: Double? = nil
    /// Set once host render became the default (moves existing users onto it once).
    var hostRenderIntroduced = false
    /// The arrangement of screens in the space (MacBook screen + virtual screens), and saved layouts.
    var space = SpaceLayoutPreset.dual
    var savedLayouts: [SpaceLayoutPreset] = []
    /// Fade the screens out while looking down (keyboard, phone), back in when looking up.
    var seeThrough = true
    /// Move the pointer to the screen you look at after a short dwell.
    var lookToFocus = true
    /// Diagonal field of view of the glasses, degrees (XREAL 1S ≈ 52°).
    var diagonalFOV = 52.0
    /// Extra prediction added on top of sample age, seconds (display scan-out latency).
    var extraPrediction = 0.020
    /// Put the glasses into Follow mode / stabilizer off over the control channel on start.
    var configureGlassesOnStart = true
    /// Start drawing in the glasses automatically when they are plugged in (off: use the menu).
    var autoStartOnPlug = false
    /// World (desk) or vehicle (cancel car turns with the MacBook IMU).
    var motionMode = MotionMode.world
    /// Vehicle mode: very slow re-center that absorbs residual drift, seconds.
    var vehicleDriftSeconds = 0.0
    /// Optional jitter smoothing (One-Euro minimum cutoff, Hz; nil = off). Off by default: any lag in the
    /// head pose makes world-locked screens swim with small head movements.
    var smoothingMinCutoff: Double? = nil
    /// Car mode: low-pass on the MacBook's rotation, Hz. Car turns/bumps are slow; taps on the laptop
    /// (typing, trackpad) are sharp and get filtered out.
    var carRotationCutoffHz = 0.0
    /// Force a specific output display (CGDirectDisplayID) instead of auto-detecting the glasses.
    var outputDisplayOverride: UInt32? = nil

    private static let key = "settings.v7"

    static func load() -> Settings {
        guard let data = UserDefaults.standard.data(forKey: key) else { return Settings() }
        // Tolerate missing keys from older versions by merging over defaults.
        if let s = try? JSONDecoder().decode(Settings.self, from: data) { return s.migrated() }
        guard var dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let defaults = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(Settings())) as? [String: Any] else { return Settings() }
        dict.merge(defaults) { old, _ in old }
        guard let merged = try? JSONSerialization.data(withJSONObject: dict),
              let s = try? JSONDecoder().decode(Settings.self, from: merged) else { return Settings() }
        return s.migrated()
    }

    private func migrated() -> Settings {
        var s = self
        if !s.hostRenderIntroduced { s.hostRenderIntroduced = true; s.outputMode = .hostRender; s.save() }
        return s
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.key) }
    }
}
