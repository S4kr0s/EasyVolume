import EasyKit
@testable import EasyVolume
import XCTest

/// `LegacyMigration` as App.swift calls it, against throwaway preference domains.
@MainActor
final class MigrationTests: XCTestCase {
    var old = "", new = ""

    override func setUp() async throws {
        old = "EasyVolumeTests.old.\(UUID().uuidString)"
        new = "EasyVolumeTests.new.\(UUID().uuidString)"
    }

    override func tearDown() async throws {
        UserDefaults.standard.removePersistentDomain(forName: old)
        UserDefaults.standard.removePersistentDomain(forName: new)
    }

    private var destination: [String: Any] { UserDefaults.standard.persistentDomain(forName: new) ?? [:] }

    func testFreshInstall() throws {
        XCTAssertTrue(try LegacyMigration.run(oldDomain: old, newDomain: new))
        XCTAssertEqual(destination.keys.sorted(), ["EasyKit.migrated"])
    }

    func testOldDomainOnlyIsCopiedAndKept() throws {
        UserDefaults.standard.setPersistentDomain(["appSettings": Data([1]), "discordClientID": "42"], forName: old)
        try LegacyMigration.run(oldDomain: old, newDomain: new)
        XCTAssertEqual(destination["discordClientID"] as? String, "42")
        XCTAssertEqual(destination["appSettings"] as? Data, Data([1]))
        XCTAssertEqual(UserDefaults.standard.persistentDomain(forName: old)?["discordClientID"] as? String, "42",
                       "Volume Mixer's own preferences stay")
    }

    func testExistingDestinationValuesWin() throws {
        UserDefaults.standard.setPersistentDomain(["discordClientID": "old"], forName: old)
        UserDefaults.standard.setPersistentDomain(["discordClientID": "new"], forName: new)
        try LegacyMigration.run(oldDomain: old, newDomain: new)
        XCTAssertEqual(destination["discordClientID"] as? String, "new")
    }

    func testRepeatedLaunchIsANoOp() throws {
        UserDefaults.standard.setPersistentDomain(["discordClientID": "1"], forName: old)
        XCTAssertTrue(try LegacyMigration.run(oldDomain: old, newDomain: new))
        UserDefaults.standard.setPersistentDomain(["discordClientID": "2"], forName: old)
        XCTAssertFalse(try LegacyMigration.run(oldDomain: old, newDomain: new))
        XCTAssertEqual(destination["discordClientID"] as? String, "1")
    }

    /// Only the shipped bundle ID takes over Volume Mixer's preferences. A copy under another ID (the
    /// update smoke test in Scripts/check-update.sh) must not write its marker into EasyVolume's domain.
    func testOnlyTheShippedAppMigrates() {
        let domains = PreferenceMigration.domains(forBundleID: "de.sakros.EasyVolume")
        XCTAssertEqual(domains?.old, "dev.philipp.VolumeMixer")
        XCTAssertEqual(domains?.new, "de.sakros.EasyVolume")
        XCTAssertNil(PreferenceMigration.domains(forBundleID: "de.sakros.EasyVolume.UpdateTest"))
        XCTAssertNil(PreferenceMigration.domains(forBundleID: nil))
    }
}
