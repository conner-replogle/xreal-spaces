import Foundation
import XrealSpacesCore

/// Persistent user settings (UserDefaults, JSON-encoded).
struct Settings: Codable, Equatable {
    var screenCount = 2
    var pointsWide = 1920
    var pointsHigh = 1080
    var hiDPI = true
    var refreshRate = 60.0
    var layout = ScreenLayout()
    /// Diagonal field of view of the glasses, degrees (XREAL 1S ≈ 52°).
    var diagonalFOV = 52.0
    /// Extra prediction added on top of sample age, seconds (display scan-out latency).
    var extraPrediction = 0.012
    var axisMap = AxisMap.xrealOne
    /// Put the glasses into Follow mode / stabilizer off over the control channel on start.
    var configureGlassesOnStart = true
    /// Force a specific output display (CGDirectDisplayID) instead of auto-detecting the glasses.
    var outputDisplayOverride: UInt32? = nil

    private static let key = "settings.v1"

    static func load() -> Settings {
        guard let data = UserDefaults.standard.data(forKey: key),
              let s = try? JSONDecoder().decode(Settings.self, from: data) else { return Settings() }
        return s
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.key) }
    }
}
