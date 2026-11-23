import Foundation
import XrealSpacesCore

/// Persistent user settings (UserDefaults, JSON-encoded).
/// How the screens are kept fixed in space.
enum OutputMode: String, Codable, CaseIterable {
    /// The glasses' chip anchors a 3840x1080 UltraWide canvas (steadiest); the Mac composes it flat.
    case glassesAnchored
    /// The Mac renders the screens in 3D from the head pose (works with any glasses mode).
    case macTracked
}

struct Settings: Codable, Equatable {
    var outputMode = OutputMode.glassesAnchored
    /// Glasses-anchored car mode: recenter once the car has turned this far (degrees).
    var autoRecenterDegrees = 3.0
    /// Glasses-anchored travel mode: recenter after facing a new direction this far (degrees) for 4 s.
    var travelRecenterDegrees = 20.0
    /// Show the MacBook's own screen in the glasses (straight ahead).
    var mirrorMainDisplay = true
    /// Extra virtual screens, created only while the glasses are showing them.
    var screenCount = 1
    var pointsWide = 1920
    var pointsHigh = 1080
    var hiDPI = true
    var refreshRate = 60.0
    var layout = ScreenLayout()
    /// Diagonal field of view of the glasses, degrees (XREAL 1S ≈ 52°).
    var diagonalFOV = 52.0
    /// Extra prediction added on top of sample age, seconds (display scan-out latency).
    var extraPrediction = 0.020
    /// Put the glasses into Follow mode / stabilizer off over the control channel on start.
    var configureGlassesOnStart = true
    /// Start drawing in the glasses automatically when they are plugged in (off: use the menu).
    var autoStartOnPlug = false
    /// World (desk), vehicle (cancel car turns with the MacBook IMU) or travel (slow re-center).
    var motionMode = MotionMode.world
    /// Travel mode: how quickly screens re-center toward where you face, seconds.
    var travelFollowSeconds = 8.0
    /// Vehicle mode: very slow re-center that absorbs residual drift, seconds.
    var vehicleDriftSeconds = 90.0
    /// Optional jitter smoothing (One-Euro minimum cutoff, Hz; nil = off). Off by default: any lag in the
    /// head pose makes world-locked screens swim with small head movements.
    var smoothingMinCutoff: Double? = nil
    /// Car mode: low-pass on the MacBook's rotation, Hz. Car turns/bumps are slow; taps on the laptop
    /// (typing, trackpad) are sharp and get filtered out.
    var carRotationCutoffHz = 6.0
    /// Force a specific output display (CGDirectDisplayID) instead of auto-detecting the glasses.
    var outputDisplayOverride: UInt32? = nil

    private static let key = "settings.v4"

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
