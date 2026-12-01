import XCTest
@testable import EasyVolume

final class MemoryStore: CredentialStore {
    var items: [String: String]
    var failWrites = false
    var failKeys: Set<String> = []
    /// Writes left for a key before it fails like failKeys.
    var writesLeft: [String: Int] = [:]
    var reads = 0, writes = 0
    /// Reads of these keys fail the way a denied Keychain access prompt does.
    var deniedKeys: Set<String> = []
    init(_ items: [String: String] = [:]) { self.items = items }
    func get(_ key: String) -> String? { reads += 1; return deniedKeys.contains(key) ? nil : items[key] }
    func read(_ key: String) -> CredentialRead {
        // A missing item reads as missing even when access would be denied (errSecItemNotFound).
        if deniedKeys.contains(key), items[key] != nil { reads += 1; return .failed }
        return get(key).map(CredentialRead.value) ?? .missing
    }
    func set(_ value: String, for key: String) -> Bool {
        writes += 1
        guard !failWrites, !failKeys.contains(key), writesLeft[key].map({ $0 > 0 }) ?? true else { return false }
        writesLeft[key] = writesLeft[key].map { $0 - 1 }
        items[key] = value
        return true
    }
    /// Deletes fail the way a refused SecItemDelete does.
    var failDeletes = false
    var failDeleteKeys: Set<String> = []
    func delete(_ key: String) -> Bool {
        writes += 1
        guard !failDeletes, !failDeleteKeys.contains(key) else { return false }
        items[key] = nil
        return true
    }
}

/// Fails the test on any access: stands in for the Keychain where it must not be touched.
final class ForbiddenStore: CredentialStore {
    func get(_ key: String) -> String? { XCTFail("Keychain read of \(key)"); return nil }
    func set(_ value: String, for key: String) -> Bool { XCTFail("Keychain write of \(key)"); return false }
    func delete(_ key: String) -> Bool { XCTFail("Keychain delete of \(key)"); return false }
}

@MainActor
final class DiscordFeatureTests: XCTestCase {
    private func feature(_ defaults: UserDefaults, made: @escaping () -> Void = {}) -> (DiscordFeature, MixerModel) {
        let mixer = Harness(.granted, processes: [:]).mixer
        let feature = DiscordFeature(defaults: defaults) { _ in
            made()
            return DiscordController(mixer: mixer, defaults: defaults, store: MemoryStore())
        }
        return (feature, mixer)
    }

    func testFreshInstallIsOffAndCreatesNothing() {
        var made = 0
        let (f, _) = feature(makeDefaults()) { made += 1 }
        XCTAssertFalse(f.isEnabled)
        XCTAssertNil(f.controller, "no controller: no IPC, timer, network or Keychain")
        XCTAssertEqual(made, 0)
    }

    func testExistingSetupStartsOnOnce() {
        let d = makeDefaults()
        d.set("1234", forKey: "discordClientID")
        let (f, _) = feature(d)
        XCTAssertTrue(f.isEnabled)
        XCTAssertNotNil(f.controller)
        f.setEnabled(false)
        let (again, _) = feature(d)
        XCTAssertFalse(again.isEnabled, "a saved off choice wins on later launches")
        XCTAssertNil(again.controller)
    }

    func testOffOnOffInOneProcess() {
        var made = 0
        let (f, _) = feature(makeDefaults()) { made += 1 }
        f.setEnabled(true)
        let first = f.controller
        XCTAssertNotNil(first)
        XCTAssertTrue(first!.hasReconnectTimer)
        f.setEnabled(false)
        XCTAssertNil(f.controller)
        XCTAssertFalse(first!.hasReconnectTimer, "the old reconnect loop is stopped")
        XCTAssertFalse(first!.isConnectionOpen)
        f.setEnabled(true)
        XCTAssertEqual(made, 2)
        XCTAssertTrue(f.controller!.hasReconnectTimer)
        XCTAssertFalse(first!.hasReconnectTimer, "exactly one reconnect loop runs")
        f.setEnabled(true)
        XCTAssertEqual(made, 2, "switching on twice doesn't make a second controller")
    }

    func testSwitchingOffEndsTheDiscordMonitorTap() {
        let h = Harness(.granted, processes: [DiscordController.discordBundleID: true])
        h.mixer.setMonitored(true, for: DiscordController.discordBundleID)
        XCTAssertEqual(h.mixer.tapKind(for: DiscordController.discordBundleID), "monitor")
        let d = makeDefaults()
        let f = DiscordFeature(defaults: d) { _ in DiscordController(mixer: h.mixer, defaults: d, store: MemoryStore()) }
        f.setEnabled(true)
        f.setEnabled(false)
        XCTAssertNil(h.mixer.tapKind(for: DiscordController.discordBundleID), "no Discord monitor tap once off")
    }

    func testDiscordOffNeverTouchesTheKeychain() {
        let d = makeDefaults()
        let legacy = MemoryStore(["clientSecret": "s"])
        _ = DiscordFeature(defaults: d) { _ in
            XCTFail("controller made while off")
            return DiscordController(mixer: Harness(.granted).mixer, defaults: d,
                                     store: CredentialMigration.migrate(from: legacy, to: ForbiddenStore()))
        }
        XCTAssertEqual(legacy.reads + legacy.writes, 0)
    }
}

/// Records where `prepare` ran; reading the old app's Keychain items may block on a prompt.
final class PrepareLog: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [Bool] = []
    func record() { lock.lock(); calls.append(Thread.isMainThread); lock.unlock() }
    var onMain: [Bool] { lock.lock(); defer { lock.unlock() }; return calls }
}

@MainActor
final class DiscordPrepareTests: XCTestCase {
    private func feature(_ d: UserDefaults, _ log: PrepareLog, gate: DispatchSemaphore? = nil,
                         stores: @escaping (CredentialStore?) -> Void = { _ in }) -> DiscordFeature {
        let mixer = Harness(.granted, processes: [:]).mixer
        return DiscordFeature(defaults: d, prepare: { _ in
            log.record()
            gate?.wait()
            return MemoryStore(["clientSecret": "migrated"])
        }) { store in
            stores(store)
            return DiscordController(mixer: mixer, defaults: d, store: store ?? MemoryStore())
        }
    }

    private func waitFor(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    func testMigrationRunsOffTheMainThreadBeforeTheController() async {
        let d = makeDefaults(), log = PrepareLog(), gate = DispatchSemaphore(value: 0)
        var got: CredentialStore?
        let f = feature(d, log, gate: gate) { got = $0 }
        f.setEnabled(true)
        XCTAssertNil(f.controller, "no controller until the store is ready")
        XCTAssertTrue(f.isPreparing)
        gate.signal()
        await waitFor { f.controller != nil }
        XCTAssertNotNil(f.controller)
        XCTAssertEqual(log.onMain, [false], "a Keychain prompt must not block the main thread")
        XCTAssertEqual(got?.get("clientSecret"), "migrated")
        // Switched off and on again: the items may have changed meanwhile (deleted in Keychain
        // Access, say), so they are read again, in the background too.
        f.setEnabled(false)
        f.setEnabled(true)
        gate.signal()
        await waitFor { f.controller != nil && log.onMain.count == 2 }
        XCTAssertNotNil(f.controller)
        XCTAssertEqual(log.onMain, [false, false], "each start reads the items again, off the main thread")
    }

    func testTurnedOffWhilePreparingMakesNoController() async {
        let d = makeDefaults(), log = PrepareLog(), gate = DispatchSemaphore(value: 0)
        let f = feature(d, log, gate: gate)
        f.setEnabled(true)
        f.setEnabled(false)
        gate.signal()
        await waitFor { !f.isPreparing }
        XCTAssertFalse(f.isPreparing)
        XCTAssertNil(f.controller)
    }

    /// Switching off while the first old Keychain item is being read (say, behind an access prompt)
    /// stops the migration there: nothing is copied and no further item is read.
    func testTurnedOffWhileMigratingStopsTheCopy() async {
        let d = makeDefaults(), gate = DispatchSemaphore(value: 0)
        let legacy = GatedStore(["clientSecret": "s", "accessToken": "a", "refreshToken": "r"], gate: gate)
        let current = MemoryStore()
        let mixer = Harness(.granted, processes: [:]).mixer
        let finished = PrepareLog()
        nonisolated(unsafe) let migrationDefaults = d
        let f = DiscordFeature(defaults: d, prepare: { wanted in
            defer { finished.record() }
            return CredentialMigration.migrate(from: legacy, to: current, defaults: migrationDefaults, while: wanted)
        }) { store in DiscordController(mixer: mixer, defaults: d, store: store ?? MemoryStore()) }
        f.setEnabled(true)
        await waitFor { legacy.reads == 1 }
        f.setEnabled(false)
        gate.signal()
        // Switching off ends isPreparing at once; the worker itself must have finished before the checks.
        await waitFor { finished.onMain.count == 1 }
        XCTAssertEqual(finished.onMain.count, 1, "the migration worker finished")
        XCTAssertEqual(current.items, [:], "nothing copied while Discord is off")
        XCTAssertEqual(legacy.reads, 1, "no further Keychain reads")
        XCTAssertFalse(d.bool(forKey: CredentialMigration.doneKey), "the next start migrates again")
        XCTAssertNil(f.controller)
    }

    /// Switched off and on while a preparation still runs: the items may have changed meanwhile
    /// (deleted in Keychain Access), so the running preparation's result is not used.
    func testReenabledWhilePreparingReadsTheItemsAgain() async {
        let d = makeDefaults(), log = PrepareLog(), gate = DispatchSemaphore(value: 0)
        let keychain = MemoryStore(["clientSecret": "old"])
        let mixer = Harness(.granted, processes: [:]).mixer
        var got: CredentialStore?
        let f = DiscordFeature(defaults: d, prepare: { _ in
            let secret = keychain.get("clientSecret")
            log.record()
            gate.wait()
            return MemoryStore(secret.map { ["clientSecret": $0] } ?? [:])
        }) { store in
            got = store
            return DiscordController(mixer: mixer, defaults: d, store: store ?? MemoryStore())
        }
        f.setEnabled(true)
        await waitFor { log.onMain.count == 1 }
        f.setEnabled(false)
        _ = keychain.delete("clientSecret")
        f.setEnabled(true)
        gate.signal()
        gate.signal()
        await waitFor { f.controller != nil && !f.isPreparing }
        XCTAssertNotNil(f.controller)
        XCTAssertNil(got?.get("clientSecret"), "the deleted secret is not used")
    }

    /// A preparation from before an off/on switch finishes (or stops) before the next one starts, so
    /// a late Keychain write of the old one can't follow the new one's reads, or a Forget after it.
    func testPreparationsNeverOverlap() async {
        let d = makeDefaults(), log = PrepareLog(), gate = DispatchSemaphore(value: 0)
        let f = feature(d, log, gate: gate)
        f.setEnabled(true)
        await waitFor { log.onMain.count == 1 }
        f.setEnabled(false)
        f.setEnabled(true)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(log.onMain.count, 1, "the second preparation waits for the first")
        gate.signal()
        gate.signal()
        await waitFor { f.controller != nil && !f.isPreparing }
        XCTAssertEqual(log.onMain.count, 2)
        XCTAssertNotNil(f.controller)
    }

    func testOffNeverPrepares() {
        let log = PrepareLog()
        _ = feature(makeDefaults(), log)
        XCTAssertEqual(log.onMain, [])
    }
}

final class CredentialMigrationTests: XCTestCase {
    func testOldOnlyIsCopiedAndKept() {
        let old = MemoryStore(["clientSecret": "s", "refreshToken": "r"]), new = MemoryStore()
        let used = CredentialMigration.migrate(from: old, to: new)
        XCTAssertTrue((used as? PreloadedStore)?.wraps(new) == true)
        XCTAssertEqual(new.items, ["clientSecret": "s", "refreshToken": "r"])
        XCTAssertEqual(old.items.count, 2, "never deleted: the old app keeps working")
    }

    /// EasyVolume's own setup (its secret) is never mixed with the old app's tokens, which belong
    /// to whatever application the old app was set up with.
    func testOwnSecretIsNeverPairedWithOldTokens() {
        let old = MemoryStore(["clientSecret": "old", "accessToken": "a", "refreshToken": "r"])
        let new = MemoryStore(["clientSecret": "mine"])
        let used = CredentialMigration.migrate(from: old, to: new)
        XCTAssertEqual(new.items, ["clientSecret": "mine"])
        XCTAssertNil(used.get("accessToken"))
        XCTAssertNil(used.get("refreshToken"))
    }

    func testNewWins() {
        let old = MemoryStore(["clientSecret": "old"]), new = MemoryStore(["clientSecret": "new"])
        _ = CredentialMigration.migrate(from: old, to: new)
        XCTAssertEqual(new.items["clientSecret"], "new")
    }

    func testNewOnlyNeedsNothing() {
        let old = MemoryStore(), new = MemoryStore(["clientSecret": "n"])
        XCTAssertTrue((CredentialMigration.migrate(from: old, to: new) as? PreloadedStore)?.wraps(new) == true)
        XCTAssertEqual(new.writes, 0)
    }

    func testForgottenCredentialsStayGoneAfterRelaunch() {
        let d = makeDefaults()
        let old = MemoryStore(["clientSecret": "s", "refreshToken": "r"]), new = MemoryStore()
        _ = CredentialMigration.migrate(from: old, to: new, defaults: d)
        XCTAssertEqual(new.items.count, 2)
        for key in CredentialMigration.keys { _ = new.delete(key) }   // Forget
        let reads = old.reads
        let used = CredentialMigration.migrate(from: old, to: new, defaults: d)  // next launch
        XCTAssertTrue((used as? PreloadedStore)?.wraps(new) == true)
        XCTAssertEqual(new.items, [:], "Forget must not be undone by the migration")
        XCTAssertEqual(old.reads, reads, "the old items aren't read again")
    }

    func testFailedCopyIsRetriedNextLaunch() {
        let d = makeDefaults()
        let old = MemoryStore(["clientSecret": "s"]), new = MemoryStore()
        new.failWrites = true
        _ = CredentialMigration.migrate(from: old, to: new, defaults: d)
        new.failWrites = false
        XCTAssertTrue((CredentialMigration.migrate(from: old, to: new, defaults: d) as? PreloadedStore)?.wraps(new) == true)
        XCTAssertEqual(new.items["clientSecret"], "s")
    }

    /// A failed copy keeps the old items readable without ever deleting them, and Forget clears
    /// EasyVolume's own items, including ones that were there before the migration.
    func testForgetAfterAFailedCopyClearsEasyVolumeAndKeepsTheOldApp() {
        let d = makeDefaults()
        // EasyVolume has no secret of its own (that would keep every old item out), but an own access token.
        let old = MemoryStore(["clientSecret": "old", "accessToken": "a", "refreshToken": "r"]), new = MemoryStore(["accessToken": "mine"])
        new.failKeys = ["refreshToken"]
        let used = CredentialMigration.migrate(from: old, to: new, defaults: d)
        XCTAssertEqual(used.get("accessToken"), "mine", "EasyVolume's own item wins")
        XCTAssertEqual(used.get("clientSecret"), "old", "the old secret was copied")
        XCTAssertEqual(used.get("refreshToken"), "r", "the old item is still readable")
        for key in CredentialMigration.keys { used.delete(key) }   // Forget
        XCTAssertEqual(new.items, [:], "Forget leaves nothing in EasyVolume")
        XCTAssertEqual(old.items, ["clientSecret": "old", "accessToken": "a", "refreshToken": "r"], "the old app's items are never deleted")
        for key in CredentialMigration.keys { XCTAssertNil(used.get(key), "\(key) is forgotten for this launch") }
        new.failKeys = []
        let next = CredentialMigration.migrate(from: old, to: new, defaults: d)  // next launch
        for key in CredentialMigration.keys { XCTAssertNil(next.get(key), "\(key) stays forgotten") }
        XCTAssertEqual(new.items, [:])
    }

    /// The previous EasyVolume build kept its Client ID in EasyVolume's preferences but its secret and
    /// tokens under the old Keychain service, which Volume Mixer used too. A Client ID there that
    /// differs from Volume Mixer's is that build's, and so are the old items: they are copied.
    func testPreviousEasyVolumeBuildsCredentialsAreCopied() {
        let d = makeDefaults()
        d.set("easyvolume", forKey: "discordClientID")
        let old = MemoryStore(["clientSecret": "s", "accessToken": "a", "refreshToken": "r"]), new = MemoryStore()
        let used = CredentialMigration.migrate(from: old, to: new, defaults: d, while: { true })
        XCTAssertEqual(new.items, old.items, "the working setup survives the upgrade")
        for key in CredentialMigration.keys { XCTAssertEqual(used?.get(key), old.items[key], key) }
    }

    /// With all of EasyVolume's own items present the old ones are never read (no access prompt).
    func testCompleteOwnSetupNeverReadsTheOldItems() {
        let new = MemoryStore(["clientSecret": "s", "accessToken": "a", "refreshToken": "r"])
        let used = CredentialMigration.migrate(from: ForbiddenStore(), to: new, defaults: makeDefaults())
        XCTAssertEqual(used.get("refreshToken"), "r")
    }

    /// A copy that failed halfway resumes next launch: the copied secret is the old app's own, not a
    /// different setup of EasyVolume's, so the rest of the old items still come over.
    func testPartlyCopiedItemsAreCompletedNextLaunch() {
        let d = makeDefaults()
        let old = MemoryStore(["clientSecret": "s", "accessToken": "a", "refreshToken": "r"]), new = MemoryStore()
        new.failKeys = ["refreshToken"]
        _ = CredentialMigration.migrate(from: old, to: new, defaults: d)
        XCTAssertEqual(new.items, ["clientSecret": "s", "accessToken": "a"])
        new.failKeys = []                                          // quit; next launch the Keychain works
        let next = CredentialMigration.migrate(from: old, to: new, defaults: d)
        XCTAssertEqual(next.get("refreshToken"), "r")
        XCTAssertEqual(new.items, ["clientSecret": "s", "accessToken": "a", "refreshToken": "r"])
    }

    /// Items deleted after a failed copy (new credentials saved, say) stay hidden on later launches,
    /// so a copy that works next time doesn't bring the old tokens back.
    func testDeletedOldItemsStayHiddenAfterARelaunch() {
        let d = makeDefaults()
        let old = MemoryStore(["clientSecret": "old", "accessToken": "a", "refreshToken": "r"]), new = MemoryStore()
        new.failKeys = ["refreshToken"]
        let used = CredentialMigration.migrate(from: old, to: new, defaults: d)
        XCTAssertTrue(used.set("mine", for: "clientSecret"))   // saveCredentials
        used.delete("accessToken")
        used.delete("refreshToken")
        new.failKeys = []                                          // quit; next launch the Keychain works
        let next = CredentialMigration.migrate(from: old, to: new, defaults: d)
        XCTAssertNil(next.get("accessToken"))
        XCTAssertNil(next.get("refreshToken"))
        XCTAssertEqual(new.items, ["clientSecret": "mine"])
    }

    /// Denying the Keychain prompt for an old item isn't "no item": the next launch asks again.
    func testDeniedOldItemIsCopiedOnALaterLaunch() {
        let d = makeDefaults()
        let old = MemoryStore(["clientSecret": "old"]), new = MemoryStore()
        old.deniedKeys = ["clientSecret"]
        _ = CredentialMigration.migrate(from: old, to: new, defaults: d)
        XCTAssertFalse(d.bool(forKey: CredentialMigration.doneKey), "not marked done after a denied read")
        old.deniedKeys = []
        let next = CredentialMigration.migrate(from: old, to: new, defaults: d)
        XCTAssertEqual(next.get("clientSecret"), "old")
        XCTAssertEqual(new.items, ["clientSecret": "old"])
    }

    /// An EasyVolume item that can't be read (denied, locked) is not missing: it is never overwritten.
    func testUnreadableNewItemIsNotOverwritten() {
        let d = makeDefaults()
        let old = MemoryStore(["clientSecret": "older"]), new = MemoryStore(["clientSecret": "newer"])
        new.deniedKeys = ["clientSecret"]
        _ = CredentialMigration.migrate(from: old, to: new, defaults: d)
        XCTAssertEqual(new.items, ["clientSecret": "newer"])
        XCTAssertEqual(new.writes, 0)
        XCTAssertFalse(d.bool(forKey: CredentialMigration.doneKey))
    }

    /// After a denied or failed copy the old item is not read again later (on the main thread,
    /// where its access prompt would block the UI); only values the migration already read are used.
    func testFallbackNeverReadsTheOldItemAgain() {
        let d = makeDefaults()
        let old = MemoryStore(["clientSecret": "s", "accessToken": "a"]), new = MemoryStore()
        old.deniedKeys = ["clientSecret"]
        new.failKeys = ["accessToken"]
        let store = CredentialMigration.migrate(from: old, to: new, defaults: d)
        let reads = old.reads
        XCTAssertNil(store.get("clientSecret"), "denied: not asked again this launch")
        XCTAssertEqual(store.get("accessToken"), "a", "read once, kept from the migration")
        XCTAssertEqual(old.reads, reads, "no further reads of the old items")
    }

    /// A current item the background migration could not read is not read again on the main thread.
    func testUnreadableNewItemIsNotReadAgain() {
        let d = makeDefaults()
        let old = MemoryStore(["clientSecret": "older"]), new = MemoryStore(["clientSecret": "newer"])
        new.deniedKeys = ["clientSecret"]
        let store = CredentialMigration.migrate(from: old, to: new, defaults: d)
        let reads = new.reads
        XCTAssertNil(store.get("clientSecret"))
        XCTAssertEqual(new.reads, reads, "no second read of the unreadable item")
        XCTAssertTrue(store.set("typed again", for: "clientSecret"))
        new.deniedKeys = []
        XCTAssertEqual(store.get("clientSecret"), "typed again", "a value saved since is read normally")
    }

    /// Deleting an unreadable item that stays (the delete failed too) does not make it readable again.
    func testUnreadableItemStaysUnreadAfterADelete() {
        let d = makeDefaults()
        let old = MemoryStore(["clientSecret": "older"]), new = MemoryStore(["clientSecret": "newer"])
        new.deniedKeys = ["clientSecret"]
        let store = CredentialMigration.migrate(from: old, to: new, defaults: d)
        new.failWrites = true
        XCTAssertFalse(store.set("typed", for: "clientSecret"))
        new.items["clientSecret"] = "newer"      // the delete failed: the item is still there
        store.delete("clientSecret")
        new.items["clientSecret"] = "newer"
        let reads = new.reads
        XCTAssertNil(store.get("clientSecret"))
        XCTAssertEqual(new.reads, reads, "still not read on the main thread")
    }

    /// After the migration is done the items are still read in the background, never first on the main thread.
    func testItemsAreReadBeforeTheControllerAfterMigration() {
        let d = makeDefaults()
        d.set(true, forKey: CredentialMigration.doneKey)
        let new = MemoryStore(["clientSecret": "s"])
        let store = CredentialMigration.migrate(from: ForbiddenStore(), to: new, defaults: d)
        let reads = new.reads
        XCTAssertEqual(store.get("clientSecret"), "s")
        XCTAssertNil(store.get("refreshToken"))
        XCTAssertEqual(new.reads, reads, "answered from the background read")
        XCTAssertTrue(store.set("t", for: "refreshToken"))
        XCTAssertEqual(store.get("refreshToken"), "t")
        store.delete("clientSecret")
        XCTAssertNil(store.get("clientSecret"))
    }

    func testFailedCopyKeepsUsingTheOldItems() {
        let old = MemoryStore(["clientSecret": "s"]), new = MemoryStore()
        new.failWrites = true
        XCTAssertEqual(CredentialMigration.migrate(from: old, to: new).get("clientSecret"), "s")
    }
}

final class LoginItemNoteTests: XCTestCase {
    func testShownForUpgraderEvenWhenAlreadyMigrated() {
        let d = makeDefaults()
        d.set(true, forKey: "EasyKit.migrated")
        XCTAssertTrue(LoginItemNote.isShown(defaults: d, legacyPrefs: { ["appSettings": Data()] }))
    }

    func testHiddenAfterDismissal() {
        let d = makeDefaults()
        LoginItemNote.dismiss(defaults: d)
        XCTAssertFalse(LoginItemNote.isShown(defaults: d, legacyPrefs: { ["appSettings": Data()] }))
    }

    func testNeverForAFreshInstall() {
        XCTAssertFalse(LoginItemNote.isShown(defaults: makeDefaults(), legacyPrefs: { nil }))
        XCTAssertFalse(LoginItemNote.isShown(defaults: makeDefaults(), legacyPrefs: { [:] }))
    }

    /// The note path only reads preferences; it has no way to reach SMAppService.
    func testNotePathNeverRegistersALoginItem() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/VolumeMixer/LoginItemNote.swift"), encoding: .utf8)
        XCTAssertFalse(source.contains("SMAppService"))
        let app = try String(contentsOf: root.appendingPathComponent("Sources/VolumeMixer/App.swift"), encoding: .utf8)
        XCTAssertFalse(app.contains("SMAppService"), "launch and migration never change Launch at login")
        XCTAssertFalse(app.contains("loginItem:"), "no login item transfer in the migration call")
    }
}

final class TokenErrorTests: XCTestCase {
    func testDiscordsOwnMessageIsShown() {
        XCTAssertEqual(DiscordController.tokenErrorDetail(json: ["error_description": "Invalid secret"], status: 401), "Invalid secret")
        XCTAssertEqual(DiscordController.tokenErrorDetail(json: ["error": "invalid_client"], status: 401), "invalid_client")
    }

    /// An empty 502 has no Discord text; the fallback must come from the strings files, not be English.
    func testEmptyErrorResponseUsesALocalizedFallback() throws {
        XCTAssertEqual(DiscordController.tokenErrorDetail(json: [:], status: 502),
                       String(localized: "HTTP status \("502")"))
        let de = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/de.lproj/Localizable.strings"), encoding: .utf8)
        XCTAssertTrue(de.contains(#""HTTP status %@" ="#), "the fallback needs a German entry")
    }
}

/// A store whose reads wait for `gate` (the first read only), like a Keychain access prompt.
final class GatedStore: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private let items: [String: String], gate: DispatchSemaphore
    private var _reads = 0
    init(_ items: [String: String], gate: DispatchSemaphore) { self.items = items; self.gate = gate }
    var reads: Int { lock.withLock { _reads } }
    func get(_ key: String) -> String? {
        let first = lock.withLock { _reads += 1; return _reads == 1 }
        if first { gate.wait() }
        return items[key]
    }
    func set(_ value: String, for key: String) -> Bool { false }
    func delete(_ key: String) -> Bool { true }
}

/// A store whose first read after `arm()` returns its value and then waits on `gate`.
final class SlowFirstReadStore: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: String], armed = false, _reads = 0
    private let gate: DispatchSemaphore
    let firstReadDone = DispatchSemaphore(value: 0)
    init(_ items: [String: String], gate: DispatchSemaphore) { self.items = items; self.gate = gate }
    func arm() { lock.withLock { armed = true } }
    var reads: Int { lock.withLock { _reads } }
    func get(_ key: String) -> String? {
        let (value, first) = lock.withLock { () -> (String?, Bool) in
            defer { armed = false }
            _reads += 1
            return (items[key], armed)
        }
        if first { firstReadDone.signal(); gate.wait() }
        return value
    }
    func set(_ value: String, for key: String) -> Bool { lock.withLock { items[key] = value }; return true }
    func delete(_ key: String) -> Bool { lock.withLock { items[key] = nil }; return true }
}

/// Waits for a semaphore on another thread, so a test never blocks its async context.
func waitInBackground(_ semaphore: DispatchSemaphore) async {
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        DispatchQueue.global().async { semaphore.wait(); done.resume() }
    }
}

final class TokenCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    var count: Int { lock.withLock { _count } }
    func add() { lock.withLock { _count += 1 } }
}

final class TokenGate: @unchecked Sendable {
    let release = DispatchSemaphore(value: 0)
    let started = DispatchSemaphore(value: 0)
}

@MainActor
final class TokenAfterShutdownTests: XCTestCase {
    /// Switching Discord off (or Forget) while a token request is out must not write tokens afterwards.
    func testTokensArrivingAfterShutdownAreDropped() async throws {
        let d = makeDefaults()
        d.set("123", forKey: "discordClientID")
        d.set(false, forKey: "discordAutoConnect")
        let store = MemoryStore(["clientSecret": "s"]), gate = TokenGate()
        let controller = DiscordController(mixer: Harness(.granted, processes: [:]).mixer, defaults: d, store: store) { request in
            gate.started.signal()
            await waitInBackground(gate.release)
            let body = Data(#"{"access_token":"a","refresh_token":"r"}"#.utf8)
            return (body, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let request = Task { try await controller.exchangeForTesting(["grant_type": "authorization_code", "code": "c"]) }
        await waitInBackground(gate.started)
        controller.shutdown()
        gate.release.signal()
        _ = try? await request.value
        XCTAssertNil(store.items["accessToken"], "no token written after shutdown")
        XCTAssertNil(store.items["refreshToken"])
        controller.shutdown()
    }

    /// A token the Keychain refuses to save fails the authorization, and the old token is not served
    /// from memory instead.
    func testUnsavedTokenFailsTheAuthorization() async throws {
        let d = makeDefaults()
        d.set("123", forKey: "discordClientID")
        d.set(false, forKey: "discordAutoConnect")
        let store = MemoryStore(["clientSecret": "s", "accessToken": "olda", "refreshToken": "oldr"])
        store.failKeys = ["refreshToken"]
        let controller = DiscordController(mixer: Harness(.granted, processes: [:]).mixer, defaults: d, store: store) { request in
            let body = Data(#"{"access_token":"a","refresh_token":"r"}"#.utf8)
            return (body, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        do {
            _ = try await controller.exchangeForTesting(["grant_type": "refresh_token", "refresh_token": "oldr"])
            XCTFail("a token that wasn't saved must not count as success")
        } catch {}
        XCTAssertNil(store.items["refreshToken"], "the replaced refresh token is not kept")
        XCTAssertNil(store.items["accessToken"])
        controller.shutdown()
    }

    /// A refused access token keeps the new refresh token Discord just issued: the old one is no longer
    /// valid, so dropping the new one too would force a fresh authorization.
    func testUnsavedAccessTokenKeepsTheNewRefreshToken() async throws {
        let d = makeDefaults()
        d.set("123", forKey: "discordClientID")
        d.set(false, forKey: "discordAutoConnect")
        let store = MemoryStore(["clientSecret": "s", "accessToken": "olda", "refreshToken": "oldr"])
        store.failKeys = ["accessToken"]
        let controller = DiscordController(mixer: Harness(.granted, processes: [:]).mixer, defaults: d, store: store) { request in
            let body = Data(#"{"access_token":"a","refresh_token":"r"}"#.utf8)
            return (body, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        do {
            _ = try await controller.exchangeForTesting(["grant_type": "refresh_token", "refresh_token": "oldr"])
            XCTFail("a token that wasn't saved must not count as success")
        } catch {}
        XCTAssertEqual(store.items["refreshToken"], "r", "the new refresh token stays")
        XCTAssertNil(store.items["accessToken"], "the stale access token goes")
        controller.shutdown()
    }

    /// The same on the reconnect path: a failed refresh never deletes the new refresh token it saved.
    func testFailedRefreshKeepsTheNewRefreshToken() async throws {
        let d = makeDefaults()
        d.set("123", forKey: "discordClientID")
        d.set(false, forKey: "discordAutoConnect")
        let store = MemoryStore(["clientSecret": "s", "accessToken": "olda", "refreshToken": "oldr"])
        store.failKeys = ["accessToken"]
        let controller = DiscordController(mixer: Harness(.granted, processes: [:]).mixer, defaults: d, store: store) { request in
            let body = Data(#"{"access_token":"a","refresh_token":"r"}"#.utf8)
            return (body, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        do {
            _ = try await controller.refreshForTesting()
            XCTFail("a token that wasn't saved must not count as success")
        } catch {}
        XCTAssertEqual(store.items["refreshToken"], "r", "the new refresh token stays")
        controller.shutdown()
    }

    private func refreshController(_ store: CredentialStore, _ transport: @escaping DiscordController.Transport) -> DiscordController {
        let d = makeDefaults()
        d.set("123", forKey: "discordClientID")
        d.set(false, forKey: "discordAutoConnect")
        return DiscordController(mixer: Harness(.granted, processes: [:]).mixer, defaults: d, store: store, transport: transport)
    }

    private static func reply(_ status: Int, _ json: String) -> DiscordController.Transport {
        { request in (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!) }
    }

    /// Only Discord refusing the refresh token drops it. A refresh that issued no new refresh token (or
    /// the same one) and then couldn't save the access token keeps the still-valid one.
    func testRefreshKeepsItsTokenWhenOnlyTheSaveFailed() async {
        for json in [#"{"access_token":"a"}"#, #"{"access_token":"a","refresh_token":"oldr"}"#] {
            let store = MemoryStore(["clientSecret": "s", "refreshToken": "oldr"])
            store.failKeys = ["accessToken"]
            let controller = refreshController(store, Self.reply(200, json))
            do { _ = try await controller.refreshForTesting(); XCTFail("unsaved") } catch {}
            XCTAssertEqual(store.items["refreshToken"], "oldr", json)
            controller.shutdown()
        }
    }

    /// Being offline (or Discord's server failing) says nothing about the refresh token, so it stays.
    func testRefreshKeepsItsTokenWhenOffline() async {
        let store = MemoryStore(["clientSecret": "s", "refreshToken": "oldr"])
        let offline = refreshController(store) { _ in throw URLError(.notConnectedToInternet) }
        do { _ = try await offline.refreshForTesting(); XCTFail("offline") } catch {}
        XCTAssertEqual(store.items["refreshToken"], "oldr")
        offline.shutdown()
        let down = refreshController(store, Self.reply(502, ""))
        do { _ = try await down.refreshForTesting(); XCTFail("502") } catch {}
        XCTAssertEqual(store.items["refreshToken"], "oldr")
        down.shutdown()
    }

    /// A refresh token Discord rejects goes, so the next connect asks for a fresh authorization.
    func testRejectedRefreshTokenIsDropped() async {
        let store = MemoryStore(["clientSecret": "s", "refreshToken": "oldr"])
        let controller = refreshController(store, Self.reply(400, #"{"error":"invalid_grant"}"#))
        do { _ = try await controller.refreshForTesting(); XCTFail("rejected") } catch {}
        XCTAssertNil(store.items["refreshToken"])
        controller.shutdown()
    }

    /// A refresh that worked but couldn't be saved shows the Keychain error instead of starting a new
    /// Discord authorization that would hide it.
    func testReconnectShowsAKeychainSaveError() async {
        let store = MemoryStore(["clientSecret": "s", "refreshToken": "oldr"])
        store.failKeys = ["accessToken"]
        let controller = refreshController(store, Self.reply(200, #"{"access_token":"a","refresh_token":"r"}"#))
        controller.reconnectForTesting()
        await controller.authenticateForTesting()
        guard case .failed(let message) = controller.state else { return XCTFail("\(controller.state)") }
        XCTAssertTrue(message.contains("Keychain"), message)
        controller.shutdown()
    }

    /// Tokens deleted in Keychain Access while EasyVolume runs are not used by the next (automatic)
    /// connection: the items read at launch are read again, in the background, before authenticating.
    func testReconnectDoesNotUseTokensDeletedMeanwhile() async {
        let keychain = MemoryStore(["clientSecret": "s", "accessToken": "a", "refreshToken": "r"])
        let preloaded = PreloadedStore(keychain, keys: ["clientSecret", "accessToken", "refreshToken"], while: { true })!
        let requests = TokenCalls()
        let d = makeDefaults()
        d.set("123", forKey: "discordClientID")
        d.set(false, forKey: "discordAutoConnect")
        let controller = DiscordController(mixer: Harness(.granted, processes: [:]).mixer, defaults: d, store: preloaded,
                                           transport: { request in
            requests.add()
            return (Data(#"{"access_token":"a2","refresh_token":"r2"}"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        keychain.items["accessToken"] = nil                // deleted by hand in Keychain Access
        keychain.items["refreshToken"] = nil
        controller.reconnectForTesting()
        await controller.authenticateForTesting()
        XCTAssertEqual(requests.count, 0, "no refresh with a deleted token")
        XCTAssertNil(keychain.items["accessToken"], "nothing written back")
        XCTAssertNil(keychain.items["refreshToken"])
        XCTAssertNil(preloaded.get("accessToken"))
        controller.shutdown()
    }

    /// An automatic reconnect that finds both tokens deleted stops quietly instead of asking Discord
    /// for a new authorization; Connect would ask.
    func testQuietReconnectWithDeletedTokensDoesNotAskDiscord() async {
        let keychain = MemoryStore(["clientSecret": "s", "accessToken": "a", "refreshToken": "r"])
        let preloaded = PreloadedStore(keychain, keys: CredentialMigration.keys, while: { true })!
        let controller = refreshController(preloaded, Self.reply(200, "{}"))
        keychain.items["accessToken"] = nil
        keychain.items["refreshToken"] = nil
        controller.reconnectForTesting(quietly: true)
        await controller.authenticateForTesting()
        XCTAssertEqual(controller.state, .disconnected)
        XCTAssertFalse(controller.isConnectionOpen)
        controller.shutdown()
    }

    /// A read that fails on reload (the Keychain locked) keeps the earlier answer, so a working
    /// setup isn't lost until the next launch.
    @MainActor func testFailedReloadKeepsTheEarlierRead() async {
        let keychain = MemoryStore(["clientSecret": "s"])
        let preloaded = PreloadedStore(keychain, keys: ["clientSecret"], while: { true })!
        keychain.deniedKeys = ["clientSecret"]
        await preloaded.reload(["clientSecret"], while: { true })
        XCTAssertEqual(preloaded.get("clientSecret"), "s")
    }

    /// A reload that read the items before a newer reload doesn't overwrite the newer answer when it
    /// finishes last.
    @MainActor func testOlderReloadDoesNotOverwriteANewerOne() async {
        let gate = DispatchSemaphore(value: 0)
        let keychain = SlowFirstReadStore(["clientSecret": "old"], gate: gate)
        let preloaded = PreloadedStore(keychain, keys: ["clientSecret"], while: { true })!
        keychain.arm()
        let older = Task { @MainActor in await preloaded.reload(["clientSecret"], while: { true }) }
        await waitInBackground(keychain.firstReadDone)        // the older reload has read "old"
        _ = keychain.set("new", for: "clientSecret")               // saved elsewhere meanwhile
        await preloaded.reload(["clientSecret"], while: { true })
        XCTAssertEqual(preloaded.get("clientSecret"), "new")
        gate.signal()
        await older.value
        XCTAssertEqual(preloaded.get("clientSecret"), "new", "the older read is dropped")
    }

    /// An automatic reconnect whose refresh token Discord rejects stops instead of asking Discord
    /// for a new authorization nobody clicked Connect for.
    func testQuietReconnectWithARejectedTokenDoesNotAskDiscord() async {
        let keychain = MemoryStore(["clientSecret": "s", "refreshToken": "r"])
        let controller = refreshController(keychain, Self.reply(400, #"{"error":"invalid_grant"}"#))
        controller.reconnectForTesting(quietly: true)
        await controller.authenticateForTesting()
        XCTAssertEqual(controller.state, .disconnected)
        XCTAssertNil(keychain.items["refreshToken"], "the rejected token is dropped")
        controller.shutdown()
    }

    /// Dropping the connection while a reload waits on a Keychain read (an access prompt) stops it
    /// there: no further item is read.
    @MainActor func testDroppedReloadReadsNoFurtherItem() async {
        let gate = DispatchSemaphore(value: 0)
        let keychain = SlowFirstReadStore(["clientSecret": "s", "accessToken": "a", "refreshToken": "r"], gate: gate)
        let preloaded = PreloadedStore(keychain, keys: CredentialMigration.keys, while: { true })!
        keychain.arm()
        let wanted = WantedFlag()
        wanted.set(true)
        let reload = Task { @MainActor in await preloaded.reload(CredentialMigration.keys, while: { wanted.value }) }
        await waitInBackground(keychain.firstReadDone)
        let before = keychain.reads
        wanted.set(false)                                      // Discord switched off meanwhile
        gate.signal()
        await reload.value
        XCTAssertEqual(keychain.reads, before, "no read after the drop")
    }

    /// After a failed migration copy, an old item deleted in Keychain Access since launch isn't
    /// used from memory on the next connection.
    @MainActor func testFallbackReloadDropsADeletedOldItem() async {
        let legacy = MemoryStore(["refreshToken": "old"])
        let fallback = FallbackStore(current: MemoryStore(), legacyValues: ["refreshToken": "old"], defaults: nil,
                                     legacy: legacy)
        XCTAssertEqual(fallback.get("refreshToken"), "old")
        legacy.items["refreshToken"] = nil
        await fallback.reload(CredentialMigration.keys, while: { true })
        XCTAssertNil(fallback.get("refreshToken"))
    }

    /// A Foundation error shows its localized text, not its debug description.
    func testNetworkErrorShowsItsLocalizedText() {
        let controller = refreshController(MemoryStore(["clientSecret": "s"]), Self.reply(200, "{}"))
        controller.reconnectForTesting()
        let error = URLError(.notConnectedToInternet)
        controller.authenticationFailedForTesting(error, session: controller.sessionForTesting)
        XCTAssertEqual(controller.state, .failed(error.localizedDescription))
        controller.shutdown()
    }

    /// A READY whose authentication hasn't started yet when the socket is replaced never starts it
    /// on the replacement (that socket's own READY does).
    func testReadyBeforeAReconnectDoesNotAuthenticateTheNewSocket() async {
        let d = makeDefaults()
        d.set("123", forKey: "discordClientID")
        d.set(false, forKey: "discordAutoConnect")
        let controller = DiscordController(mixer: Harness(.granted, processes: [:]).mixer, defaults: d,
                                           store: MemoryStore(["clientSecret": "s"]))
        controller.reconnectForTesting()
        controller.ipcForTesting?.onEvent?("READY", [:])
        controller.reconnectForTesting()                  // before the authentication task runs
        let before = controller.state
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(controller.state, before, "no authorization started on the new socket")
        controller.shutdown()
    }

    /// Events from a socket that was replaced (a late READY or voice update) don't act on the new one.
    func testEventsFromAReplacedSocketAreIgnored() async {
        let d = makeDefaults()
        d.set("123", forKey: "discordClientID")
        d.set(false, forKey: "discordAutoConnect")
        let controller = DiscordController(mixer: Harness(.granted, processes: [:]).mixer, defaults: d,
                                           store: MemoryStore(["clientSecret": "s"]))
        controller.reconnectForTesting()
        let old = controller.ipcForTesting
        controller.reconnectForTesting()
        old?.onEvent?("VOICE_STATE_CREATE", ["user": ["id": "9", "username": "late"]])
        XCTAssertTrue(controller.users.isEmpty, "a voice update from the old socket")
        controller.ipcForTesting?.onEvent?("VOICE_STATE_CREATE", ["user": ["id": "9", "username": "now"]])
        XCTAssertEqual(controller.users.map(\.name), ["now"], "the current socket's events still count")
        controller.shutdown()
    }

    /// Switching Discord off cancels a token request in flight instead of letting it run on.
    func testShutdownCancelsATokenRequestInFlight() async throws {
        let d = makeDefaults()
        d.set("123", forKey: "discordClientID")
        d.set(false, forKey: "discordAutoConnect")
        let started = TokenCalls(), cancelled = TokenCalls()
        let controller = DiscordController(mixer: Harness(.granted, processes: [:]).mixer, defaults: d,
                                           store: MemoryStore(["clientSecret": "s"])) { request in
            started.add()
            do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { cancelled.add(); throw error }
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let request = Task { try await controller.exchangeForTesting(["grant_type": "authorization_code", "code": "c"]) }
        for _ in 0..<200 where started.count == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        controller.shutdown()
        for _ in 0..<100 where cancelled.count == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(cancelled.count, 1, "the request is cancelled")
        request.cancel()
        _ = try? await request.value
    }

    /// A connection that was dropped (for example while AUTHENTICATE was pending) starts no new token request.
    func testRefreshForADroppedConnectionSendsNothing() async throws {
        let d = makeDefaults()
        d.set("123", forKey: "discordClientID")
        d.set(false, forKey: "discordAutoConnect")
        let store = MemoryStore(["clientSecret": "s", "refreshToken": "saved"]), calls = TokenCalls()
        let controller = DiscordController(mixer: Harness(.granted, processes: [:]).mixer, defaults: d, store: store) { request in
            calls.add()
            let body = Data(#"{"access_token":"a","refresh_token":"r"}"#.utf8)
            return (body, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let session = controller.sessionForTesting
        controller.shutdown()
        let reads = store.reads
        _ = try? await controller.refreshForTesting(session: session)
        XCTAssertEqual(store.reads, reads, "not even the Keychain is read for a dropped connection")
        XCTAssertEqual(calls.count, 0, "no request for a dropped connection")
        XCTAssertEqual(store.items["refreshToken"], "saved")
        XCTAssertNil(store.items["accessToken"])
    }

    /// A stale connection's failure leaves the state of the current one alone.
    func testFailureOfADroppedConnectionChangesNothing() {
        let d = makeDefaults()
        d.set("123", forKey: "discordClientID")
        d.set(false, forKey: "discordAutoConnect")
        let controller = DiscordController(mixer: Harness(.granted, processes: [:]).mixer, defaults: d,
                                           store: MemoryStore(["clientSecret": "s"]))
        let session = controller.sessionForTesting
        controller.shutdown()
        let before = controller.state
        controller.authenticationFailedForTesting(DiscordIPC.RPCError(message: "closed"), session: session)
        XCTAssertEqual(controller.state, before)
    }

    /// A channel reply for a connection that was replaced by a new one changes nothing; the new
    /// connection's own reply still applies.
    func testChannelReplyForAReplacedConnectionIsIgnored() async {
        let d = makeDefaults()
        d.set("123", forKey: "discordClientID")
        d.set(false, forKey: "discordAutoConnect")
        let h = Harness(.granted, processes: [DiscordController.discordBundleID: true])
        let controller = DiscordController(mixer: h.mixer, defaults: d, store: MemoryStore(["clientSecret": "s"]))
        controller.reconnectForTesting()
        let old = controller.sessionForTesting
        controller.reconnectForTesting()                 // reconnected before the old reply arrives
        XCTAssertTrue(controller.isConnectionOpen)
        controller.selectedChannelForTesting(["id": "c1", "name": "Old"], session: old)
        await h.drain()
        XCTAssertNil(controller.channelName)
        XCTAssertNil(h.mixer.tapKind(for: DiscordController.discordBundleID))
        controller.selectedChannelForTesting(["id": "c2", "name": "New"], session: controller.sessionForTesting)
        await h.drain()
        XCTAssertEqual(controller.channelName, "New")
        XCTAssertNotNil(h.mixer.tapKind(for: DiscordController.discordBundleID))
        controller.shutdown()
    }

    /// A channel reply that arrives after Discord was switched off does not start monitoring again.
    func testChannelReplyAfterShutdownMonitorsNothing() async {
        let d = makeDefaults()
        d.set("123", forKey: "discordClientID")
        d.set(false, forKey: "discordAutoConnect")
        let h = Harness(.granted, processes: [DiscordController.discordBundleID: true])
        let controller = DiscordController(mixer: h.mixer, defaults: d, store: MemoryStore(["clientSecret": "s"]))
        let session = controller.sessionForTesting
        controller.shutdown()
        controller.selectedChannelForTesting(["id": "c1", "name": "General"], session: session)
        await h.drain()
        XCTAssertNil(h.mixer.tapKind(for: DiscordController.discordBundleID))
        XCTAssertNil(controller.channelName)
    }

    /// New credentials whose secret cannot be saved never pair the new Client ID with the old secret.
    func testFailedSecretSaveKeepsTheOldPair() {
        let d = makeDefaults()
        let old = MemoryStore(["clientSecret": "old"]), new = MemoryStore()
        new.failWrites = true
        let store = CredentialMigration.migrate(from: old, to: new, defaults: d)
        d.set("111", forKey: "discordClientID")
        d.set(false, forKey: "discordAutoConnect")
        let controller = DiscordController(mixer: Harness(.granted, processes: [:]).mixer, defaults: d, store: store)
        XCTAssertTrue(controller.isConfigured)
        XCTAssertFalse(controller.saveCredentials(clientID: "222", secret: "new"), "a refused save is not a success")
        XCTAssertEqual(controller.clientID, "111", "the old secret is not used with the new ID")
        XCTAssertEqual(store.get("clientSecret"), "old", "a refused secret leaves the working setup alone")
        XCTAssertTrue(controller.isConfigured)
        guard case .failed = controller.state else { return XCTFail("the failure is shown, not \(controller.state)") }
    }

    /// Forget that the Keychain refuses leaves the setup as it is and says so, instead of looking
    /// forgotten while the secret stays behind (and pairs with the next Client ID).
    func testFailedForgetKeepsTheSetupAndSaysSo() {
        let d = makeDefaults()
        let keychain = MemoryStore(["clientSecret": "s", "refreshToken": "t"])
        let store = CredentialMigration.migrate(from: MemoryStore(), to: keychain, defaults: d)
        d.set("123", forKey: "discordClientID")
        d.set(false, forKey: "discordAutoConnect")
        let controller = DiscordController(mixer: Harness(.granted, processes: [:]).mixer, defaults: d, store: store)
        keychain.failDeletes = true
        controller.forgetCredentials()
        XCTAssertEqual(controller.clientID, "123", "the setup is not shown as forgotten")
        XCTAssertTrue(controller.isConfigured)
        guard case .failed = controller.state else { return XCTFail("the failure is shown, not \(controller.state)") }
        keychain.failDeletes = false
        controller.forgetCredentials()
        XCTAssertEqual(keychain.items, [:])
        XCTAssertEqual(controller.clientID, "")
        XCTAssertEqual(controller.state, .notConfigured)
    }

    /// When only some items can be deleted, whatever is left stays reachable through Forget: the
    /// A refused save never takes the refresh token from the old setup it keeps.
    func testRefusedAccessTokenDeleteKeepsTheRefreshToken() {
        let d = makeDefaults()
        let keychain = MemoryStore(["clientSecret": "s", "accessToken": "a", "refreshToken": "t"])
        let store = CredentialMigration.migrate(from: MemoryStore(), to: keychain, defaults: d)
        d.set("123", forKey: "discordClientID")
        d.set(false, forKey: "discordAutoConnect")
        let controller = DiscordController(mixer: Harness(.granted, processes: [:]).mixer, defaults: d, store: store)
        keychain.failDeleteKeys = ["accessToken"]
        XCTAssertFalse(controller.saveCredentials(clientID: "456", secret: "new"))
        XCTAssertEqual(keychain.items["refreshToken"], "t", "the old setup can still refresh")
        XCTAssertEqual(controller.clientID, "123")
    }

    /// tokens go first and the secret last, so the setup counts as configured while anything remains.
    func testPartlyFailedForgetKeepsForgetAvailable() {
        let d = makeDefaults()
        let keychain = MemoryStore(["clientSecret": "s", "accessToken": "a", "refreshToken": "t"])
        let store = CredentialMigration.migrate(from: MemoryStore(), to: keychain, defaults: d)
        d.set("123", forKey: "discordClientID")
        d.set(false, forKey: "discordAutoConnect")
        let controller = DiscordController(mixer: Harness(.granted, processes: [:]).mixer, defaults: d, store: store)
        keychain.failDeleteKeys = ["refreshToken"]
        controller.forgetCredentials()
        XCTAssertEqual(keychain.items["clientSecret"], "s", "the secret stays while a token is left")
        XCTAssertTrue(controller.isConfigured, "Forget stays available")
        keychain.failDeleteKeys = ["clientSecret"]
        controller.forgetCredentials()
        XCTAssertEqual(keychain.items, ["clientSecret": "s"])
        XCTAssertTrue(controller.isConfigured, "Forget stays available")
        guard case .failed = controller.state else { return XCTFail("the failure is shown, not \(controller.state)") }
        keychain.failDeleteKeys = []
        controller.forgetCredentials()
        XCTAssertEqual(keychain.items, [:])
        XCTAssertEqual(controller.state, .notConfigured)
    }

    /// A new secret the Keychain refuses, with the old one undeletable too, keeps the old Client ID
    /// with its own secret and says so, instead of pairing the new ID with the old secret.
    func testRefusedSaveKeepsTheOldPair() {
        let d = makeDefaults()
        let keychain = MemoryStore(["clientSecret": "old"])
        let store = CredentialMigration.migrate(from: MemoryStore(), to: keychain, defaults: d)
        d.set("111", forKey: "discordClientID")
        d.set(false, forKey: "discordAutoConnect")
        let controller = DiscordController(mixer: Harness(.granted, processes: [:]).mixer, defaults: d, store: store)
        keychain.failWrites = true
        keychain.failDeletes = true
        XCTAssertFalse(controller.saveCredentials(clientID: "222", secret: "new"))
        XCTAssertEqual(controller.clientID, "111", "the old secret stays with the old Client ID")
        guard case .failed = controller.state else { return XCTFail("the failure is shown, not \(controller.state)") }
    }

    /// New credentials never start with the previous setup's tokens: if they can't be deleted, the
    /// save is refused and the old setup stays as it was.
    func testUndeletableOldTokensRefuseTheSave() {
        let d = makeDefaults()
        let keychain = MemoryStore(["clientSecret": "old", "accessToken": "a", "refreshToken": "t"])
        let store = CredentialMigration.migrate(from: MemoryStore(), to: keychain, defaults: d)
        d.set("111", forKey: "discordClientID")
        d.set(false, forKey: "discordAutoConnect")
        let controller = DiscordController(mixer: Harness(.granted, processes: [:]).mixer, defaults: d, store: store)
        keychain.failDeleteKeys = ["accessToken"]
        XCTAssertFalse(controller.saveCredentials(clientID: "222", secret: "new"))
        XCTAssertEqual(controller.clientID, "111")
        XCTAssertEqual(keychain.items["clientSecret"], "old", "the old secret stays with the old tokens")
        guard case .failed = controller.state else { return XCTFail("the failure is shown, not \(controller.state)") }
        keychain.failDeleteKeys = []
        XCTAssertTrue(controller.saveCredentials(clientID: "222", secret: "new"))
        XCTAssertEqual(keychain.items, ["clientSecret": "new"])
    }

    /// A refresh that fails after Discord was switched off keeps the saved token for next time.
    func testRefreshFailingAfterShutdownKeepsTheSavedToken() async throws {
        let d = makeDefaults()
        d.set("123", forKey: "discordClientID")
        d.set(false, forKey: "discordAutoConnect")
        let store = MemoryStore(["clientSecret": "s", "refreshToken": "saved"]), gate = TokenGate()
        let controller = DiscordController(mixer: Harness(.granted, processes: [:]).mixer, defaults: d, store: store) { _ in
            gate.started.signal()
            await waitInBackground(gate.release)
            throw URLError(.networkConnectionLost)
        }
        let request = Task { try await controller.refreshForTesting() }
        await waitInBackground(gate.started)
        controller.shutdown()
        gate.release.signal()
        _ = try? await request.value
        XCTAssertEqual(store.items["refreshToken"], "saved")
    }
}

@MainActor
final class CredentialSaveTests: XCTestCase {
    private func controller(_ keychain: MemoryStore, _ d: UserDefaults,
                            transport: DiscordController.Transport? = nil) -> DiscordController {
        d.set("111", forKey: "discordClientID")
        d.set(false, forKey: "discordAutoConnect")
        let mixer = Harness(.granted, processes: [:]).mixer
        guard let transport else { return DiscordController(mixer: mixer, defaults: d, store: keychain) }
        return DiscordController(mixer: mixer, defaults: d, store: keychain, transport: transport)
    }

    private func gatedTransport(_ gate: TokenGate) -> DiscordController.Transport {
        { request in
            gate.started.signal()
            await waitInBackground(gate.release)
            let body = Data(#"{"access_token":"a","refresh_token":"r"}"#.utf8)
            return (body, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    /// A new Client ID with the secret field left empty never runs with the previous application's secret.
    func testNewClientIDNeedsItsOwnSecret() {
        let keychain = MemoryStore(["clientSecret": "old", "refreshToken": "t"])
        let c = controller(keychain, makeDefaults())
        XCTAssertFalse(c.saveCredentials(clientID: "222", secret: ""))
        XCTAssertEqual(c.clientID, "111")
        XCTAssertEqual(keychain.items, ["clientSecret": "old", "refreshToken": "t"], "the working setup is untouched")
        guard case .failed = c.state else { return XCTFail("the reason is shown, not \(c.state)") }
        XCTAssertTrue(c.saveCredentials(clientID: "111", secret: ""), "the same ID may keep its saved secret")
    }

    /// A Client ID of only spaces is no Client ID: the working setup and its tokens stay.
    func testBlankClientIDKeepsTheWorkingSetup() {
        let keychain = MemoryStore(["clientSecret": "old", "accessToken": "a", "refreshToken": "t"])
        let c = controller(keychain, makeDefaults())
        XCTAssertFalse(c.saveCredentials(clientID: "   ", secret: "new"))
        XCTAssertEqual(c.clientID, "111")
        XCTAssertEqual(keychain.items, ["clientSecret": "old", "accessToken": "a", "refreshToken": "t"])
        guard case .failed = c.state else { return XCTFail("the reason is shown, not \(c.state)") }
    }

    /// A secret the Keychain refuses (while deletes still work) leaves the working setup as it was.
    func testRefusedSecretKeepsTheWorkingSetup() {
        let keychain = MemoryStore(["clientSecret": "old", "accessToken": "a", "refreshToken": "t"])
        keychain.failKeys = ["clientSecret"]
        let c = controller(keychain, makeDefaults())
        XCTAssertFalse(c.saveCredentials(clientID: "222", secret: "new"))
        XCTAssertEqual(c.clientID, "111")
        XCTAssertEqual(keychain.items, ["clientSecret": "old", "accessToken": "a", "refreshToken": "t"])
    }

    /// Old tokens that can't be deleted after the new secret was saved: the old secret goes back.
    func testUndeletableTokensRestoreTheOldSecret() {
        let keychain = MemoryStore(["clientSecret": "old", "accessToken": "a", "refreshToken": "t"])
        keychain.failDeleteKeys = ["refreshToken"]
        let c = controller(keychain, makeDefaults())
        XCTAssertFalse(c.saveCredentials(clientID: "222", secret: "new"))
        XCTAssertEqual(c.clientID, "111")
        XCTAssertEqual(keychain.items["clientSecret"], "old")
        XCTAssertEqual(keychain.items["refreshToken"], "t")
        XCTAssertEqual(keychain.items["accessToken"], "a", "the old setup keeps its access token too")
    }

    /// Old tokens that can't be deleted, with a Keychain that would refuse to put the old secret
    /// back: the working secret is never replaced in the first place.
    func testUndeletableTokensNeverCostTheWorkingSecret() {
        let keychain = MemoryStore(["clientSecret": "old", "accessToken": "a", "refreshToken": "t"])
        keychain.failDeleteKeys = ["refreshToken"]
        keychain.writesLeft = ["clientSecret": 1]
        let c = controller(keychain, makeDefaults())
        XCTAssertFalse(c.saveCredentials(clientID: "222", secret: "new"))
        XCTAssertEqual(c.clientID, "111")
        XCTAssertEqual(keychain.items["clientSecret"], "old", "the old setup keeps its secret")
        XCTAssertEqual(keychain.items["refreshToken"], "t")
    }

    /// Tokens that can't be put back after a refused secret: the old setup keeps its secret, and the
    /// message says Discord needs authorizing again instead of claiming nothing changed.
    func testLostTokensAskForANewAuthorization() {
        let keychain = MemoryStore(["clientSecret": "old", "accessToken": "a", "refreshToken": "t"])
        keychain.failKeys = ["clientSecret", "refreshToken"]
        let c = controller(keychain, makeDefaults())
        XCTAssertFalse(c.saveCredentials(clientID: "222", secret: "new"))
        XCTAssertEqual(c.clientID, "111")
        XCTAssertEqual(keychain.items["clientSecret"], "old")
        let reauthorize = String(localized: "Couldn't save the Discord credentials to the Keychain. The previous ones are still in use: click Connect to authorize Discord again.")
        XCTAssertEqual(c.state, .failed(reauthorize))
    }

    /// Saving new credentials stops the previous setup's authorization, even when the save fails.
    func testSaveStopsTheAuthorizationInFlight() async throws {
        let keychain = MemoryStore(["clientSecret": "old"]), gate = TokenGate()
        let c = controller(keychain, makeDefaults(), transport: gatedTransport(gate))
        let request = Task { try await c.exchangeForTesting(["grant_type": "authorization_code", "code": "c"]) }
        await waitInBackground(gate.started)
        keychain.failKeys = ["clientSecret"]
        XCTAssertFalse(c.saveCredentials(clientID: "222", secret: "new"))
        keychain.failKeys = []
        gate.release.signal()
        _ = try? await request.value
        XCTAssertNil(keychain.items["accessToken"], "the old exchange writes nothing")
        XCTAssertNil(keychain.items["refreshToken"])
        c.shutdown()
    }

    /// Discord closing the socket (quit) while a token request is out: its reply writes nothing.
    func testClosedConnectionDropsItsTokenReply() async throws {
        let keychain = MemoryStore(["clientSecret": "s"]), gate = TokenGate()
        let c = controller(keychain, makeDefaults(), transport: gatedTransport(gate))
        let request = Task { try await c.exchangeForTesting(["grant_type": "authorization_code", "code": "c"]) }
        await waitInBackground(gate.started)
        c.connectionClosedForTesting("closed")
        gate.release.signal()
        _ = try? await request.value
        XCTAssertNil(keychain.items["accessToken"])
        XCTAssertNil(keychain.items["refreshToken"])
        guard case .failed = c.state else { return XCTFail("the close is shown, not \(c.state)") }
        c.shutdown()
    }

    /// An unreadable secret with tokens left still offers Forget.
    func testForgetIsOfferedWithAnUnreadableSecret() {
        let keychain = MemoryStore(["clientSecret": "s", "refreshToken": "t"])
        keychain.deniedKeys = ["clientSecret"]
        let c = controller(keychain, makeDefaults())
        XCTAssertFalse(c.isConfigured)
        XCTAssertTrue(c.hasStoredCredentials)
        c.forgetCredentials()
        XCTAssertEqual(keychain.items, [:])
        XCTAssertFalse(c.hasStoredCredentials)
    }

    /// Reset preferences (no Client ID) with Keychain items it refuses to read: Forget is still offered.
    func testForgetIsOfferedForUnreadableItemsWithoutAClientID() {
        let keychain = MemoryStore(["clientSecret": "s", "accessToken": "a", "refreshToken": "t"])
        keychain.deniedKeys = ["clientSecret", "accessToken", "refreshToken"]
        let d = makeDefaults()
        let c = DiscordController(mixer: Harness(.granted, processes: [:]).mixer, defaults: d, store: keychain)
        XCTAssertEqual(c.clientID, "")
        XCTAssertTrue(c.hasStoredCredentials, "items it can't read still exist")
    }

    /// Discord's own error text (in English) comes inside the app's localized sentence.
    func testDiscordErrorTextIsWrappedInTheAppsLanguage() {
        let message = DiscordIPC.errorMessage(["message": "Invalid scope"])
        XCTAssertEqual(message, String(localized: "Discord returned an error: \("Invalid scope")"))
        XCTAssertEqual(DiscordIPC.errorMessage([:]), String(localized: "Discord returned an error."))
    }
}

/// KeychainStore.set against fake Security calls: a refused write never loses the item it would replace.
final class KeychainStoreTests: XCTestCase {
    final class FakeKeychain: @unchecked Sendable {
        var items: [String: Data] = [:]
        var refuseWrites = false
        func account(_ query: CFDictionary) -> String { (query as NSDictionary)[kSecAttrAccount as String] as! String }
        var calls: KeychainCalls {
            var calls = KeychainCalls.system
            calls.add = { query, _ in
                guard !self.refuseWrites else { return errSecAuthFailed }
                let account = self.account(query)
                guard self.items[account] == nil else { return errSecDuplicateItem }
                self.items[account] = (query as NSDictionary)[kSecValueData as String] as? Data
                return errSecSuccess
            }
            calls.update = { query, attributes in
                let account = self.account(query)
                guard self.items[account] != nil else { return errSecItemNotFound }
                guard !self.refuseWrites else { return errSecAuthFailed }
                self.items[account] = (attributes as NSDictionary)[kSecValueData as String] as? Data
                return errSecSuccess
            }
            calls.delete = { query in
                self.items.removeValue(forKey: self.account(query)) == nil ? errSecItemNotFound : errSecSuccess
            }
            return calls
        }
    }

    func testRefusedWriteKeepsTheOldItem() {
        let fake = FakeKeychain()
        let store = KeychainStore(service: "test", calls: fake.calls)
        XCTAssertTrue(store.set("old", for: "clientSecret"))
        XCTAssertTrue(store.set("newer", for: "clientSecret"), "an existing item is replaced")
        XCTAssertEqual(fake.items["clientSecret"], Data("newer".utf8))
        fake.refuseWrites = true
        XCTAssertFalse(store.set("new", for: "clientSecret"))
        XCTAssertEqual(fake.items["clientSecret"], Data("newer".utf8), "the refused write leaves the old item")
    }
}
