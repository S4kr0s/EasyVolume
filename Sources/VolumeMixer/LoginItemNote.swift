import Foundation

/// Volume Mixer (the app's old name, bundle ID dev.philipp.VolumeMixer) had its own login item,
/// which macOS doesn't let another app read or move. Upgraders get a one-time note in Settings
/// instead; Launch at login itself is never changed without the user.
enum LoginItemNote {
    static let legacyDomain = "dev.philipp.VolumeMixer"
    static let dismissedKey = "EasyVolume.loginNoteDismissed"

    private static let hasLegacyPreferences =
        UserDefaults.standard.persistentDomain(forName: legacyDomain)?.isEmpty == false

    /// Checked at every launch (not only when the preference migration runs), so users whose
    /// preferences were already migrated see it too.
    static func isShown(defaults: UserDefaults = .standard,
                        legacyPrefs: (() -> [String: Any]?)? = nil) -> Bool {
        guard !defaults.bool(forKey: dismissedKey) else { return false }
        return legacyPrefs.map { $0()?.isEmpty == false } ?? hasLegacyPreferences
    }

    static func dismiss(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: dismissedKey)
    }
}
