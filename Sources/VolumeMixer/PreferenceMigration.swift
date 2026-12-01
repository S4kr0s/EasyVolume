/// Which preference domains `LegacyMigration` moves at launch.
enum PreferenceMigration {
    static let shippedBundleID = "de.sakros.EasyVolume"

    /// Volume Mixer's preferences move into EasyVolume's own domain, and only for the shipped app: a copy
    /// under another bundle ID (Scripts/check-update.sh uses one) keeps its own preferences and must not
    /// write the migration marker into EasyVolume's domain.
    static func domains(forBundleID bundleID: String?) -> (old: String, new: String)? {
        bundleID == shippedBundleID ? (LoginItemNote.legacyDomain, shippedBundleID) : nil
    }
}
