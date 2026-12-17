import XCTest
@testable import EasyVolume

@MainActor
final class MixerEfficiencyTests: XCTestCase {
    private final class CountingDefaults: UserDefaults {
        var writes = 0

        override func set(_ value: Any?, forKey key: String) {
            if key == "appSettings" { writes += 1 }
            super.set(value, forKey: key)
        }

        func saved() throws -> [String: AppSettings] {
            try JSONDecoder().decode([String: AppSettings].self, from: XCTUnwrap(data(forKey: "appSettings")))
        }
    }

    private func makeMixer(_ defaults: UserDefaults) -> MixerModel {
        MixerModel(environment: MixerEnvironment(
            defaults: defaults, permission: FakePermission(.granted), listProcesses: { [] },
            makeTap: { objects, _, params, _, monitor in FakeTap(objects, params, monitorOnly: monitor) },
            now: Date.init, observeSystem: false))
    }

    func testSliderBurstDebouncesAndSkipsIdenticalAndRevertedChanges() async throws {
        let suite = "EasyVolumeTests.\(UUID())"
        let defaults = try XCTUnwrap(CountingDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let mixer = makeMixer(defaults)
        for tick in 1...1000 {
            mixer.update("app") { $0.volume = Double(tick) / 1000 }
            mixer.update("music") { $0.limiterThresholdDB = -Double(tick % 39) }
        }
        XCTAssertEqual(defaults.writes, 0)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(defaults.writes, 1)
        XCTAssertEqual(try defaults.saved(), mixer.settings)
        print("Slider burst: 2000 updates, \(defaults.writes) appSettings write")
        let reloaded = makeMixer(defaults)
        reloaded.update("music") { $0.limiterThresholdDB = -25 }
        reloaded.update("app") { $0.volume = 0.1 }
        reloaded.reset("app")
        reloaded.flushSettings()
        XCTAssertEqual(defaults.writes, 1)
    }

    func testFlushCloseAndShutdownPersistOnlyDirtySettings() async throws {
        let suite = "EasyVolumeTests.\(UUID())"
        let defaults = try XCTUnwrap(CountingDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let mixer = makeMixer(defaults)
        mixer.update("a") { $0.volume = 1.5 }
        mixer.flushSettings()
        mixer.flushSettings()
        XCTAssertEqual(defaults.writes, 1)
        mixer.setMetering(true)
        mixer.update("a") { $0.limiterEnabled = true }
        mixer.setMetering(false)
        XCTAssertEqual(defaults.writes, 2)
        XCTAssertEqual(try defaults.saved(), mixer.settings)
        mixer.reset("a")
        mixer.shutdown()
        XCTAssertEqual(defaults.writes, 3)
        XCTAssertEqual(try defaults.saved(), [:])
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(defaults.writes, 3)
    }

    func testPanelAndRevocationPolling() throws {
        let h = Harness(.granted)
        XCTAssertNil(h.mixer.pollInterval)
        h.mixer.setMetering(true)
        XCTAssertEqual(h.mixer.pollInterval, 1)
        h.mixer.update("com.example.player") { $0.volume = 0.4 }
        let p = try XCTUnwrap(h.mixer.testTapParameters(for: "com.example.player"))
        XCTAssertTrue(p.meteringEnabled.load(ordering: .relaxed))
        h.mixer.setMetering(false)
        XCTAssertFalse(p.meteringEnabled.load(ordering: .relaxed))
        XCTAssertEqual(h.mixer.pollInterval, MixerModel.permissionIntervalHidden)
        h.processes = [:]
        h.mixer.refresh()
        XCTAssertNil(h.mixer.pollInterval)
        h.mixer.shutdown()
    }

    func testReturningToUnityReleasesTheTapOnlyAfterTheDrag() {
        let h = Harness(.granted)
        let id = "com.example.player"
        h.mixer.setMetering(true)
        h.mixer.update(id) { $0.volume = 0.5 }
        h.mixer.reset(id)
        XCTAssertEqual(h.mixer.tapKind(for: id), "processing")
        h.mixer.setMetering(false)
        XCTAssertNil(h.mixer.tapKind(for: id))
        XCTAssertNil(h.mixer.pollInterval)
    }

    func testUnknownPermissionProbeStillDetectsHiddenAudio() async throws {
        let id = "com.example.player"
        let h = Harness(.unknown, saved: [id: AppSettings(volume: 0.4)])
        h.mixer.tryAnyway()
        XCTAssertEqual(h.mixer.pollInterval, 1)
        await h.drain()
        let p = try XCTUnwrap(h.mixer.testTapParameters(for: id))
        XCTAssertTrue(p.detectSignal.load(ordering: .relaxed))
        XCTAssertFalse(p.meteringEnabled.load(ordering: .relaxed))
        XCTAssertEqual(h.mixer.pollInterval, 1)
    }

    func testIdentityRecyclingAndEviction() {
        let first = AudioProcess(object: 1, pid: 999_999, isRunningOutput: true, bundleID: "example.first")
        let other = AudioProcess(object: 1, pid: first.pid, isRunningOutput: false, bundleID: "example.other")
        weak var owner: AppIdentity.Owner?
        owner = AppIdentity.resolve(first)
        XCTAssertTrue(owner === AppIdentity.resolve(first))
        XCTAssertEqual(AppIdentity.resolve(other).id, other.bundleID)
        AppIdentity.prune([other])
        XCTAssertNil(owner)
    }

    func testDiscordMonitorTracksPanelAndFeatureLifecycle() throws {
        let id = DiscordController.discordBundleID
        let h = Harness(.granted, processes: [id: true])
        let feature = DiscordFeature(defaults: h.defaults) { _ in
            DiscordController(mixer: h.mixer, defaults: h.defaults, store: MemoryStore())
        }
        feature.setEnabled(true)
        let controller = try XCTUnwrap(feature.controller)
        controller.reconnectForTesting()
        controller.selectedChannelForTesting(["id": "c1"], session: controller.sessionForTesting)
        XCTAssertNil(h.mixer.tapKind(for: id))
        feature.setPanelShown(true)
        XCTAssertEqual(h.mixer.tapKind(for: id), "monitor")
        feature.setPanelShown(false)
        XCTAssertNil(h.mixer.tapKind(for: id))
        feature.setEnabled(false)
        XCTAssertFalse(controller.hasReconnectTimer)
    }
}
