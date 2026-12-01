import Foundation
import XrealSpacesCore

/// Persistent user settings (UserDefaults, JSON-encoded).
struct Settings: Codable, Equatable {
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
    var refreshRate = 60.0
    /// Host render: the half-angle tangent of the glasses' displays, from their factory calibration.
    var hostRenderTanX: Double? = nil
    /// The displays' rotation in the IMU's frame (x y z w, display → IMU) from the factory calibration.
    var displayRotation: [Double]? = nil
    /// The gyro's offset per temperature from the factory calibration: [temp °C, x, y, z rad/s] (sensor axes).
    var gyroTemperatureTable: [[Double]]? = nil
    /// Host render: the glasses scale the picture by their own screen-size setting (their status line's
    /// fov factor), so the record's tangents are scaled by this (x, y) to land every pixel at its true angle.
    var hostRecordScale: [Double]? = nil
    /// The arrangement of screens in the space (MacBook screen + virtual screens), and saved layouts.
    var space = SpaceLayoutPreset.dual
    var savedLayouts: [SpaceLayoutPreset] = []
    /// Fade the screens out while looking down (keyboard, phone), back in when looking up.
    var seeThrough = true
    /// Grid placement: dragged screens snap into rows and columns (edge to edge, 2° gaps). Off: free.
    var gridPlacement = true
    /// The surface curved screens lie on: 2 = cylinder with cones above and below (default), 1 = sphere.
    var screenSurface = 2.0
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
    /// Car mode: low-pass on the MacBook's rotation, Hz. Car turns/bumps are slow; taps on the laptop
    /// (typing, trackpad) are sharp and get filtered out.
    var carRotationCutoffHz = 0.0
    /// Force a specific output display (CGDirectDisplayID) instead of auto-detecting the glasses.
    var outputDisplayOverride: UInt32? = nil

    private static let key = "settings.v7"

    static func load() -> Settings {
        guard let data = UserDefaults.standard.data(forKey: key) else { return Settings() }
        // Tolerate missing keys from older versions by merging over defaults.
        if let s = try? JSONDecoder().decode(Settings.self, from: data) { return s }
        guard var dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let defaults = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(Settings())) as? [String: Any] else { return Settings() }
        dict.merge(defaults) { old, _ in old }
        guard let merged = try? JSONSerialization.data(withJSONObject: dict),
              let s = try? JSONDecoder().decode(Settings.self, from: merged) else { return Settings() }
        return s
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.key) }
    }
}
