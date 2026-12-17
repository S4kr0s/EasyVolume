enum PreferenceMigration {
    static let shippedBundleID = "de.sakros.EasyVolume"

    static func domains(forBundleID bundleID: String?) -> (old: String, new: String)? {
        bundleID == shippedBundleID ? (LoginItemNote.legacyDomain, shippedBundleID) : nil
    }
}
