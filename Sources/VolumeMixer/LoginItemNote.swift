import Foundation

enum LoginItemNote {
    static let legacyDomain = "dev.philipp.VolumeMixer"
    static let dismissedKey = "EasyVolume.loginNoteDismissed"
    private static let hasLegacyPreferences = UserDefaults.standard.persistentDomain(forName: legacyDomain)?.isEmpty == false

    static func isShown(defaults: UserDefaults = .standard, legacyPrefs: (() -> [String: Any]?)? = nil) -> Bool {
        guard !defaults.bool(forKey: dismissedKey) else { return false }
        return legacyPrefs.map { $0()?.isEmpty == false } ?? hasLegacyPreferences
    }

    static func dismiss(defaults: UserDefaults = .standard) { defaults.set(true, forKey: dismissedKey) }
}
