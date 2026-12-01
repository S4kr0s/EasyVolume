import XCTest
@testable import EasyVolume

/// No tap may exist without the Audio Capture permission: before the prompt is answered a tap
/// blocks the main thread, and a muting tap without permission could silence the app.
@MainActor
final class PermissionGateTests: XCTestCase {
    let app = "com.example.player"
    let boosted = ["com.example.player": AppSettings(volume: 1.5)]

    func testGrantedCreatesProcessingTapOnTheMainThread() {
        let h = Harness(.granted, saved: boosted)
        XCTAssertEqual(h.mixer.tapKind(for: app), "processing")
        XCTAssertEqual(h.log.madeOnMainThread, [true])
        XCTAssertEqual(h.mixer.banner, .none)
        XCTAssertEqual(h.permission.requests, 0)
    }

    func testDefaultSettingsNeverTapOrAsk() {
        let h = Harness(.notDetermined)
        XCTAssertNil(h.mixer.tapKind(for: app))
        XCTAssertEqual(h.permission.requests, 0)
        XCTAssertEqual(h.mixer.banner, .none)
    }

    func testRestoredSettingsRequestAtLaunchWithoutAnyTap() {
        let h = Harness(.notDetermined, saved: boosted)
        XCTAssertEqual(h.permission.requests, 1, "restored settings ask at launch")
        XCTAssertNil(h.mixer.tapKind(for: app), "no tap while the prompt is open")
        XCTAssertTrue(h.log.made.isEmpty)
        XCTAssertEqual(h.mixer.banner, .requesting)
        h.mixer.refresh()
        XCTAssertEqual(h.permission.requests, 1, "asked once, not on every poll")
    }

    /// Discord's meter (joining a voice channel) never shows the system prompt by itself: only a
    /// volume change does, and the meter starts once that grant arrives.
    func testMeterAloneDoesNotRequestThePermission() {
        let h = Harness(.notDetermined)
        h.mixer.setMonitored(true, for: app)
        XCTAssertEqual(h.permission.requests, 0, "no prompt without a volume change")
        XCTAssertNil(h.mixer.tapKind(for: app))
        h.mixer.update(app) { $0.volume = 0.5 }
        XCTAssertEqual(h.permission.requests, 1, "the first change asks")
    }

    func testFirstChangeRequestsAndKeepsTheChange() {
        let h = Harness(.notDetermined)
        XCTAssertEqual(h.permission.requests, 0)
        h.mixer.update(app) { $0.volume = 0.5 }
        XCTAssertEqual(h.permission.requests, 1, "the first non-default change asks")
        XCTAssertEqual(h.mixer.settings(for: app).volume, 0.5, "the change is kept")
        XCTAssertNil(h.mixer.tapKind(for: app))
        h.permission.answer = .granted
        h.permission.finishPrompt()
        XCTAssertEqual(h.mixer.tapKind(for: app), "processing", "granting starts the tap without relaunch")
        XCTAssertEqual(h.mixer.banner, .none)
    }

    func testDeniedMeansNoTapAndABanner() {
        let h = Harness(.notDetermined, saved: boosted)
        h.permission.answer = .denied
        h.permission.finishPrompt()
        XCTAssertNil(h.mixer.tapKind(for: app), "apps keep playing unmuted")
        XCTAssertEqual(h.mixer.banner, .denied)
        XCTAssertTrue(h.log.made.isEmpty)
    }

    func testDismissedPromptOffersAskAgain() {
        let h = Harness(.notDetermined, saved: boosted)
        h.permission.answer = nil
        h.permission.finishPrompt()
        XCTAssertEqual(h.mixer.banner, .askAgain)
        XCTAssertNil(h.mixer.tapKind(for: app))
        h.mixer.refresh()
        XCTAssertEqual(h.permission.requests, 1, "no automatic re-prompt after a dismissal")
        h.mixer.requestPermission()
        XCTAssertEqual(h.permission.requests, 2)
        h.permission.answer = .granted
        h.permission.finishPrompt()
        XCTAssertEqual(h.mixer.tapKind(for: app), "processing")
    }

    func testLaterGrantInSystemSettingsIsPickedUpByThePoll() {
        let h = Harness(.denied, saved: boosted)
        XCTAssertNil(h.mixer.tapKind(for: app))
        h.permission.current = .granted
        h.advance(1)
        h.mixer.pollPermission()
        XCTAssertNil(h.mixer.tapKind(for: app), "not re-read before the interval")
        h.advance(MixerModel.permissionIntervalHidden)
        h.mixer.pollPermission()
        XCTAssertEqual(h.mixer.tapKind(for: app), "processing")
    }

    func testRevocationWithThePanelClosedTearsTapsDown() {
        let h = Harness(.granted, saved: boosted)
        XCTAssertEqual(h.mixer.tapKind(for: app), "processing")
        h.permission.current = .denied
        h.advance(MixerModel.permissionIntervalHidden)
        h.mixer.pollPermission()
        XCTAssertNil(h.mixer.tapKind(for: app), "revoked: the muting tap is gone, so audio plays")
        XCTAssertEqual(h.mixer.banner, .denied)
    }

    func testRevocationIsSeenFasterWithThePanelOpen() {
        let h = Harness(.granted, saved: boosted)
        h.mixer.setMetering(true)
        defer { h.mixer.setMetering(false) }
        h.permission.current = .notDetermined
        h.advance(MixerModel.permissionIntervalShown)
        h.mixer.pollPermission()
        XCTAssertNil(h.mixer.tapKind(for: app))
    }

    func testRevocationWithoutTapsIsSeenWithThePanelOpen() {
        let h = Harness(.granted)
        h.mixer.setMetering(true)
        defer { h.mixer.setMetering(false) }
        h.permission.current = .notDetermined
        h.advance(MixerModel.permissionIntervalShown)
        h.mixer.pollPermission()
        XCTAssertEqual(h.mixer.permission, .notDetermined)
    }

    /// A grant revoked (or reset) since the last check never leads to a tap made on the main thread,
    /// where a new prompt would block.
    func testChangeAfterAnUnnoticedRevocationMakesNoTapOnTheMainThread() {
        let h = Harness(.granted)
        h.permission.current = .notDetermined
        h.mixer.update(app) { $0.volume = 1.5 }
        XCTAssertEqual(h.log.madeOnMainThread, [], "no tap with a stale grant")
        XCTAssertEqual(h.permission.requests, 1, "it asks instead")
    }

    func testMonitoredAppAlsoWaitsForPermission() {
        let h = Harness(.notDetermined, processes: [app: true, "com.example.other": true])
        h.mixer.setMonitored(true, for: app)
        XCTAssertNil(h.mixer.tapKind(for: app))
        h.mixer.update("com.example.other") { $0.volume = 0.5 }   // a change elsewhere asks
        XCTAssertEqual(h.permission.requests, 1)
        XCTAssertNil(h.mixer.tapKind(for: app))
        h.permission.answer = .granted
        h.permission.finishPrompt()
        XCTAssertEqual(h.mixer.tapKind(for: app), "monitor")
    }

    // MARK: Status can't be read

    func testUnknownStatusCreatesNothingUntilTryAnyway() {
        let h = Harness(.unknown, saved: boosted)
        XCTAssertNil(h.mixer.tapKind(for: app))
        XCTAssertEqual(h.mixer.banner, .unknown(probing: false))
        XCTAssertEqual(h.permission.requests, 0)
    }

    func testUnknownWithSilenceStaysNonMuting() async {
        let h = Harness(.unknown, saved: boosted)
        h.mixer.tryAnyway()
        await h.drain()
        XCTAssertEqual(h.mixer.tapKind(for: app), "monitor", "the probe never mutes")
        XCTAssertEqual(h.log.made.map(\.monitorOnly), [true])
        XCTAssertEqual(h.log.madeOnMainThread, [false], "created off the main thread, a prompt can't freeze the UI")
        for _ in 0..<5 { h.advance(1); h.mixer.pollPermission() }
        XCTAssertEqual(h.mixer.tapKind(for: app), "monitor", "no audio arrived: still not muting")
        XCTAssertEqual(h.mixer.banner, .unknown(probing: true))
    }

    func testOlderBackgroundTapNeverReplacesANewerRequest() async {
        let h = Harness(.unknown, saved: boosted)
        let first = h.log.hold(0), second = h.log.hold(1)
        h.mixer.tryAnyway()                    // request 0, for the current output
        try? await Task.sleep(nanoseconds: 50_000_000)
        h.mixer.testOutputDeviceChanged()      // request 1, for the new output
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(h.log.made.count, 2)
        first.signal()                         // the old request finishes first
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(h.mixer.testTap(for: app), "the tap for the previous output is dropped")
        XCTAssertEqual(h.mixer.tapKind(for: app), "pending")
        second.signal()
        await h.drain()
        XCTAssertEqual((h.mixer.testTap(for: app) as? FakeTap)?.serial, 1, "the newest request's tap is installed")
    }

    func testBackgroundTapForAnAppThatQuitIsDropped() async {
        let h = Harness(.unknown, saved: boosted)
        let gate = h.log.hold(0)
        h.mixer.tryAnyway()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(h.mixer.tapKind(for: app), "pending")
        h.processes = [:]                      // the app quits while its tap is being created
        h.mixer.refresh()
        gate.signal()
        await h.drain()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertNil(h.mixer.testTap(for: app), "no tap for processes that are gone")
        XCTAssertNil(h.mixer.tapKind(for: app))
        XCTAssertEqual(h.mixer.banner, .unknown(probing: false), "no check left in progress")
    }

    /// A probe tap failing after the grant arrived must not block the processing tap the grant allows.
    func testLateProbeFailureAfterAGrantDoesNotBlockMixing() async {
        let h = Harness(.unknown, saved: boosted)
        let gate = h.log.hold(0)
        h.mixer.tryAnyway()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(h.mixer.tapKind(for: app), "pending")
        h.permission.current = .granted
        h.mixer.checkPermission()
        h.log.fails = true                     // the probe still being created fails after the grant
        gate.signal()
        await h.drain()
        try? await Task.sleep(nanoseconds: 50_000_000)
        h.log.fails = false
        h.mixer.checkPermission()
        XCTAssertEqual(h.mixer.tapKind(for: app), "processing")
    }

    /// While every tapped app is paused nothing proves capture still works, so a newly adjusted app
    /// gets a non-muting probe, not a muting tap on the old inference.
    func testPausedTapDoesNotAuthorizeANewMutingTap() async {
        let other = "com.example.other"
        let h = Harness(.unknown, processes: [app: true, other: true], saved: boosted)
        h.mixer.tryAnyway()
        await h.drain()
        h.mixer.testTapParameters(for: app)?.reportInputSignal()
        h.advance(1)
        h.mixer.pollPermission()
        await h.drain()
        XCTAssertEqual(h.mixer.banner, .none, "capture inferred")
        h.processes[app] = false               // the only tapped app pauses
        h.mixer.refresh()
        h.mixer.update(other) { $0.volume = 1.5 }
        await h.drain()
        XCTAssertNotEqual(h.mixer.tapKind(for: other), "processing", "no muting tap on an unproved inference")
        XCTAssertEqual(h.mixer.banner, .unknown(probing: true))
    }

    /// The same for an app whose monitor tap gave the inference: adjusting it while paused re-proves first.
    func testPausedMonitorDoesNotBecomeAMutingTap() async {
        let h = Harness(.unknown, processes: [app: true])
        h.mixer.setMonitored(true, for: app)
        h.mixer.tryAnyway()
        await h.drain()
        h.mixer.testTapParameters(for: app)?.reportInputSignal()
        h.advance(1)
        h.mixer.pollPermission()
        await h.drain()
        XCTAssertEqual(h.mixer.banner, .none, "capture inferred")
        h.processes[app] = false
        h.mixer.refresh()
        h.mixer.update(app) { $0.volume = 1.5 }
        await h.drain()
        XCTAssertNotEqual(h.mixer.tapKind(for: app), "processing")
        XCTAssertEqual(h.mixer.banner, .unknown(probing: true))
    }

    /// A background tap request that has not started when the app stops wanting it creates nothing.
    func testQueuedTapCancelledBeforeItStartsIsNeverCreated() async {
        let h = Harness(.unknown, processes: [app: true])
        h.mixer.setMonitored(true, for: app)
        h.tapQueue.suspend()
        h.mixer.tryAnyway()
        XCTAssertEqual(h.mixer.tapKind(for: app), "pending")
        h.mixer.setMonitored(false, for: app)  // Discord switched off before the request runs
        h.tapQueue.resume()
        await h.drain()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(h.log.made.isEmpty, "no capture tap made after opt-out")
        XCTAssertNil(h.mixer.tapKind(for: app))
    }

    /// A background tap request for an app that quits before the request runs creates nothing.
    func testQueuedTapForAnAppThatQuitIsNeverCreated() async {
        let h = Harness(.unknown, processes: [app: true])
        h.mixer.setMonitored(true, for: app)
        h.tapQueue.suspend()
        h.mixer.tryAnyway()
        XCTAssertEqual(h.mixer.tapKind(for: app), "pending")
        h.processes[app] = nil                 // the app quits before the request runs
        h.mixer.refresh()
        h.tapQueue.resume()
        await h.drain()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(h.log.made.isEmpty, "no capture tap made for an app that quit")
    }

    /// A paused app whose processes change gets its muting tap back only after capture is proved again.
    func testPausedMutingTapIsNotRebuiltOnAnUnprovedInference() async {
        let h = Harness(.unknown, saved: boosted)
        h.mixer.tryAnyway()
        await h.drain()
        h.mixer.testTapParameters(for: app)?.reportInputSignal()
        h.advance(1)
        h.mixer.pollPermission()
        await h.drain()
        XCTAssertEqual(h.mixer.tapKind(for: app), "processing")
        h.processes[app] = false               // the app pauses …
        h.mixer.refresh()
        h.processes["com.example.aaa"] = false // … and its process objects change (another process sorts first)
        h.mixer.refresh()
        await h.drain()
        XCTAssertNotEqual(h.mixer.tapKind(for: app), "processing", "no muting tap rebuilt on an unproved inference")
        XCTAssertEqual(h.mixer.banner, .unknown(probing: true))
    }

    /// Audio the muting tap heard before a pause proves nothing about the probe that replaces it.
    func testReplacementProbeDoesNotInheritTheOldTapsAudio() async {
        let h = Harness(.unknown, saved: boosted)
        h.mixer.tryAnyway()
        await h.drain()
        h.mixer.testTapParameters(for: app)?.reportInputSignal()
        h.advance(1)
        h.mixer.pollPermission()
        await h.drain()
        XCTAssertEqual(h.mixer.tapKind(for: app), "processing")
        h.mixer.testTapParameters(for: app)?.reportInputSignal()   // heard, then paused before the next poll
        h.processes[app] = false
        h.mixer.refresh()
        h.advance(1)
        h.mixer.pollPermission()                                    // starts the pause clock
        h.advance(MixerModel.pauseLimit + 1)
        h.mixer.pollPermission()                                    // capture must be proved again
        await h.drain()
        XCTAssertNotEqual(h.mixer.tapKind(for: app), "processing")
        h.processes[app] = true                                     // resumes after a revocation: the probe hears nothing
        h.mixer.refresh()
        h.advance(1)
        h.mixer.pollPermission()
        await h.drain()
        XCTAssertNotEqual(h.mixer.tapKind(for: app), "processing", "no muting tap on the old tap's audio")
        XCTAssertEqual(h.mixer.banner, .unknown(probing: true))
    }

    /// A muting tap queued on an inferred grant that has to be proved again before it starts is never made.
    func testQueuedMutingTapIsDroppedWhenTheGrantMustBeProvedAgain() async {
        let h = Harness(.unknown, saved: boosted)
        h.mixer.tryAnyway()
        await h.drain()
        XCTAssertEqual(h.mixer.tapKind(for: app), "monitor")
        h.mixer.testTapParameters(for: app)?.reportInputSignal()
        h.tapQueue.suspend()                                  // the muting tap is queued, not yet made
        h.advance(1)
        h.mixer.pollPermission()
        XCTAssertEqual(h.mixer.tapKind(for: app), "pending")
        h.processes[app] = false
        h.mixer.refresh()
        h.advance(1)
        h.mixer.pollPermission()
        h.advance(MixerModel.pauseLimit + 1)
        h.mixer.pollPermission()                              // capture must be proved again
        h.tapQueue.resume()
        await h.drain()
        try? await Task.sleep(nanoseconds: 50_000_000)
        await h.drain()
        XCTAssertFalse(h.log.made.contains { !$0.monitorOnly }, "no muting tap made: \(h.log.made)")
        XCTAssertNotEqual(h.mixer.tapKind(for: app), "processing")
    }

    /// A tapped app that resumes after a pause proves nothing until its tap hears audio again: capture
    /// may have been revoked during the pause, so a new muting tap waits for proof.
    func testResumedTapDoesNotAuthorizeANewMutingTapBeforeItIsHeard() async {
        let other = "com.example.other"
        let h = Harness(.unknown, processes: [app: true, other: true], saved: boosted)
        h.mixer.tryAnyway()
        await h.drain()
        h.mixer.testTapParameters(for: app)?.reportInputSignal()
        h.advance(1)
        h.mixer.pollPermission()
        await h.drain()
        XCTAssertEqual(h.mixer.banner, .none, "capture inferred")
        h.processes[app] = false               // pause; capture is revoked meanwhile
        h.mixer.refresh()
        h.advance(3)
        h.mixer.pollPermission()
        h.processes[app] = true                // resume: playing, but its tap hears nothing
        h.mixer.refresh()
        h.mixer.update(other) { $0.volume = 1.5 }
        await h.drain()
        XCTAssertNotEqual(h.mixer.tapKind(for: other), "processing", "no muting tap before the resumed tap is heard")
    }

    /// The same when the pause falls between two permission polls.
    func testPauseBetweenPollsDoesNotAuthorizeANewMutingTap() async {
        let other = "com.example.other"
        let h = Harness(.unknown, processes: [app: true, other: true], saved: boosted)
        h.mixer.tryAnyway()
        await h.drain()
        h.mixer.testTapParameters(for: app)?.reportInputSignal()
        h.advance(1)
        h.mixer.pollPermission()
        await h.drain()
        XCTAssertEqual(h.mixer.banner, .none, "capture inferred")
        h.processes[app] = false               // pause and resume with no poll in between
        h.mixer.refresh()
        h.advance(1)
        h.processes[app] = true
        h.mixer.refresh()
        h.mixer.update(other) { $0.volume = 1.5 }
        await h.drain()
        XCTAssertNotEqual(h.mixer.tapKind(for: other), "processing", "no muting tap before the resumed tap is heard")
    }

    /// Audio from before the pause, still unread when it resumes, proves nothing about capture now.
    func testAudioFromBeforeThePauseDoesNotEndIt() async {
        let other = "com.example.other"
        let h = Harness(.unknown, processes: [app: true, other: true], saved: boosted)
        h.mixer.tryAnyway()
        await h.drain()
        h.mixer.testTapParameters(for: app)?.reportInputSignal()
        h.advance(1)
        h.mixer.pollPermission()
        await h.drain()
        XCTAssertEqual(h.mixer.banner, .none, "capture inferred")
        h.mixer.testTapParameters(for: app)?.reportInputSignal()   // heard just before the pause, not yet read
        h.processes[app] = false
        h.mixer.refresh()
        h.advance(1)
        h.processes[app] = true                                    // resumes; capture was revoked meanwhile
        h.mixer.refresh()
        h.advance(1)
        h.mixer.pollPermission()
        h.mixer.update(other) { $0.volume = 1.5 }
        await h.drain()
        XCTAssertNotEqual(h.mixer.tapKind(for: other), "processing", "no muting tap on audio from before the pause")
    }

    /// A new output device rebuilds the taps; an inferred grant is proved again on the new device
    /// instead of falling back to "Try anyway".
    func testOutputChangeProvesAnInferredGrantAgain() async {
        let h = Harness(.unknown, saved: boosted)
        h.mixer.tryAnyway()
        await h.drain()
        h.mixer.testTapParameters(for: app)?.reportInputSignal()
        h.advance(1)
        h.mixer.pollPermission()
        await h.drain()
        XCTAssertEqual(h.mixer.tapKind(for: app), "processing")
        h.mixer.testOutputDeviceChanged()
        await h.drain()
        XCTAssertEqual(h.mixer.banner, .unknown(probing: true), "still checking, no Try anyway needed")
        XCTAssertEqual(h.mixer.tapKind(for: app), "monitor")
        h.mixer.testTapParameters(for: app)?.reportInputSignal()
        h.advance(1)
        h.mixer.pollPermission()
        await h.drain()
        XCTAssertEqual(h.mixer.tapKind(for: app), "processing", "settings apply again on the new output")
    }

    /// A queued request whose processes changed (a helper replaced) never runs with the old list.
    func testQueuedTapForReplacedProcessesIsNeverCreated() async {
        let h = Harness(.unknown, saved: boosted)
        h.tapQueue.suspend()
        h.mixer.tryAnyway()
        XCTAssertEqual(h.mixer.tapKind(for: app), "pending")
        h.processes["com.aaa.first"] = false   // sorts first: the app's process object changes
        h.mixer.refresh()
        h.tapQueue.resume()
        await h.drain()
        try? await Task.sleep(nanoseconds: 50_000_000)
        await h.drain()
        XCTAssertEqual(h.log.made.count, 1, "only the request for the current processes ran: \(h.log.made)")
        XCTAssertEqual(h.mixer.tapKind(for: app), "monitor")
    }

    func testUnknownWithAudioUpgradesThenRevocationTearsDown() async {
        let h = Harness(.unknown, saved: boosted)
        h.mixer.tryAnyway()
        await h.drain()
        // Audio arrives through the non-muting tap: capture works.
        h.mixer.testTapParameters(for: app)?.reportInputSignal()
        h.advance(1)
        h.mixer.pollPermission()
        await h.drain()
        XCTAssertEqual(h.mixer.tapKind(for: app), "processing")
        XCTAssertEqual(h.mixer.banner, .none)
        // Permission revoked with the panel closed: the app keeps playing but the tap hears silence.
        for _ in 0..<Int(MixerModel.silenceLimit) + 1 { h.advance(1); h.mixer.pollPermission() }
        XCTAssertNotEqual(h.mixer.tapKind(for: app), "processing", "the muting tap is gone")
        XCTAssertEqual(h.mixer.banner, .unknown(probing: true))
    }

    /// One adjusted app playing digital silence doesn't tear down the others while they are heard.
    func testOneSilentAppIsNotARevocationWhileAnotherIsHeard() async {
        let quiet = "com.example.quiet"
        let h = Harness(.unknown, processes: [app: true, quiet: true],
                        saved: [app: AppSettings(volume: 1.5), quiet: AppSettings(volume: 1.5)])
        h.mixer.tryAnyway()
        await h.drain()
        h.mixer.testTapParameters(for: app)?.reportInputSignal()
        h.advance(1)
        h.mixer.pollPermission()
        await h.drain()
        XCTAssertEqual(h.mixer.tapKind(for: app), "processing")
        XCTAssertEqual(h.mixer.tapKind(for: quiet), "processing")
        for _ in 0..<Int(MixerModel.silenceLimit) + 2 {
            h.mixer.testTapParameters(for: app)?.reportInputSignal()
            h.advance(1)
            h.mixer.pollPermission()
        }
        XCTAssertEqual(h.mixer.tapKind(for: app), "processing", "the audible app keeps its processing")
        XCTAssertEqual(h.mixer.tapKind(for: quiet), "processing")
    }

    /// A Discord monitor tap that heard audio, then only silence: capture was lost, so the next
    /// adjustment must not make a muting tap on the stale inferred grant.
    func testLostCaptureIsNoticedWithOnlyAMonitorTap() async {
        let h = Harness(.unknown)
        h.mixer.setMonitored(true, for: app)
        h.mixer.tryAnyway()
        await h.drain()
        h.mixer.testTapParameters(for: app)?.reportInputSignal()
        h.advance(1)
        h.mixer.pollPermission()
        await h.drain()
        XCTAssertEqual(h.mixer.tapKind(for: app), "monitor")
        for _ in 0..<Int(MixerModel.silenceLimit) + 2 {
            h.advance(1)
            h.mixer.pollPermission()
            await h.drain()
        }
        h.mixer.update(app) { $0.volume = 1.5 }
        await h.drain()
        XCTAssertNotEqual(h.mixer.tapKind(for: app), "processing", "no muting tap without proof of capture")
    }

    /// "Try anyway" whose tap fails ends the check: the Try anyway banner comes back and retries.
    func testFailedProbeOffersTryAnywayAgain() async {
        let h = Harness(.unknown, saved: [app: AppSettings(volume: 1.5)])
        h.log.fails = true
        h.mixer.tryAnyway()
        await h.drain()
        XCTAssertEqual(h.mixer.banner, .unknown(probing: false), "back to Try anyway")
        h.log.fails = false
        h.mixer.tryAnyway()
        await h.drain()
        XCTAssertEqual(h.mixer.tapKind(for: app), "monitor", "the retry makes the tap")
    }

    /// With the last tap gone nothing can notice a revocation, so the inferred grant ends with it.
    func testInferredGrantEndsWithTheLastTap() async {
        let other = "com.example.other"
        let h = Harness(.unknown, processes: [app: true, other: true])
        h.mixer.setMonitored(true, for: app)
        h.mixer.tryAnyway()
        await h.drain()
        h.mixer.testTapParameters(for: app)?.reportInputSignal()
        h.advance(1)
        h.mixer.pollPermission()
        await h.drain()
        XCTAssertEqual(h.mixer.banner, .none, "capture inferred")
        h.mixer.setMonitored(false, for: app)
        XCTAssertNil(h.mixer.tapKind(for: app))
        h.mixer.update(other) { $0.volume = 1.5 }
        await h.drain()
        XCTAssertNotEqual(h.mixer.tapKind(for: other), "processing", "no muting tap on a stale inference")
        XCTAssertEqual(h.mixer.banner, .unknown(probing: false))
    }

    /// Dragging a slider through 100% keeps the processing tap instead of rebuilding it.
    func testDragThroughDefaultKeepsTheTap() {
        let h = Harness(.granted)
        h.mixer.update(app) { $0.volume = 0.9 }
        XCTAssertEqual(h.mixer.tapKind(for: app), "processing")
        h.mixer.update(app) { $0.volume = 1.0 }
        h.mixer.update(app) { $0.volume = 1.1 }
        XCTAssertEqual(h.mixer.tapKind(for: app), "processing")
        XCTAssertEqual(h.log.made.count, 1, "one tap for the whole drag")
    }

    /// Nothing to test with (no app adjusted or shown in Discord): Try anyway is off and starts nothing.
    func testTryAnywayNeedsAnAppToTest() {
        let h = Harness(.unknown)
        XCTAssertFalse(h.mixer.canTryAnyway)
        h.mixer.tryAnyway()
        XCTAssertEqual(h.mixer.banner, .unknown(probing: false), "no endless Checking")
        h.mixer.update(app) { $0.volume = 1.5 }
        XCTAssertTrue(h.mixer.canTryAnyway)
    }

    /// With every tapped app paused for long, a revocation can't be seen, so the inferred grant must be
    /// proved again: adjusting another app then makes no muting tap.
    func testLongPauseEndsTheInferredGrant() async {
        let other = "com.example.other"
        let h = Harness(.unknown, processes: [app: true, other: true], saved: boosted)
        h.mixer.tryAnyway()
        await h.drain()
        h.mixer.testTapParameters(for: app)?.reportInputSignal()
        h.advance(1); h.mixer.pollPermission()
        await h.drain()
        XCTAssertEqual(h.mixer.tapKind(for: app), "processing")
        h.processes[app] = false
        h.mixer.refresh()
        for _ in 0..<Int(MixerModel.pauseLimit) + 2 { h.advance(1); h.mixer.pollPermission() }
        await h.drain()
        h.mixer.update(other) { $0.volume = 1.5 }
        await h.drain()
        XCTAssertNotEqual(h.mixer.tapKind(for: other), "processing", "no muting tap without fresh proof")
        XCTAssertNotEqual(h.mixer.tapKind(for: app), "processing")
    }

    func testUnknownSilenceWhileTheAppIsPausedIsNotARevocation() async {
        let h = Harness(.unknown, saved: boosted)
        h.mixer.tryAnyway()
        await h.drain()
        h.mixer.testTapParameters(for: app)?.reportInputSignal()
        h.advance(1); h.mixer.pollPermission()
        await h.drain()
        h.processes[app] = false
        h.mixer.refresh()
        for _ in 0..<5 { h.advance(1); h.mixer.pollPermission() }
        XCTAssertEqual(h.mixer.tapKind(for: app), "processing")
    }

    /// Capture inferred, a muting tap queued: if every tapped app pauses before it starts, it never starts.
    func testQueuedMutingTapIsDroppedWhenEveryTappedAppPauses() async {
        let h = Harness(.unknown, saved: boosted)
        h.mixer.tryAnyway()
        await h.drain()
        h.mixer.testTapParameters(for: app)?.reportInputSignal()
        h.tapQueue.suspend()                                  // the muting tap is queued, not yet made
        h.advance(1)
        h.mixer.pollPermission()
        XCTAssertEqual(h.mixer.tapKind(for: app), "pending")
        h.processes[app] = false                              // paused; capture may be revoked now
        h.mixer.refresh()
        h.tapQueue.resume()
        await h.drain()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(h.log.made.contains { !$0.monitorOnly }, "no muting tap made: \(h.log.made)")
    }

    /// A probe that heard audio before a pause proves nothing once the app resumes: the grant may be
    /// gone by then, and the probe has to hear audio again.
    func testProbeAudioFromBeforeAPauseIsNoProof() async {
        let h = Harness(.unknown, saved: boosted)
        h.mixer.tryAnyway()
        await h.drain()
        h.mixer.testTapParameters(for: app)?.reportInputSignal()
        h.processes[app] = false
        h.mixer.refresh()
        h.processes[app] = true
        h.mixer.refresh()
        h.advance(1)
        h.mixer.pollPermission()
        XCTAssertEqual(h.mixer.banner, .unknown(probing: true), "not inferred from audio before the pause")
        XCTAssertEqual(h.mixer.tapKind(for: app), "monitor")
    }

    /// Audio the previous tap still delivers after an output change never counts as its replacement
    /// hearing anything.
    func testOldTapsAudioIsNoProofForItsReplacement() async {
        let h = Harness(.unknown, saved: boosted)
        h.mixer.tryAnyway()
        await h.drain()
        let old = h.mixer.testTapParameters(for: app)
        h.mixer.testOutputDeviceChanged()
        await h.drain()
        old?.reportInputSignal()                              // the old tap's last callback
        h.advance(1)
        h.mixer.pollPermission()
        XCTAssertEqual(h.mixer.banner, .unknown(probing: true), "the replacement heard nothing itself")
    }

    /// A meter-only request still queued doesn't skip proving the grant again: adjusting that app while
    /// every tapped app is paused makes no muting tap.
    func testQueuedMeterDoesNotSkipProvingTheGrantAgain() async {
        let other = "com.example.other"
        let h = Harness(.unknown, processes: [app: true, other: true], saved: boosted)
        h.mixer.tryAnyway()
        await h.drain()
        h.mixer.testTapParameters(for: app)?.reportInputSignal()
        h.advance(1)
        h.mixer.pollPermission()
        await h.drain()
        XCTAssertEqual(h.mixer.tapKind(for: app), "processing")
        let muting = h.log.made.filter { !$0.monitorOnly }.count
        h.tapQueue.suspend()
        h.mixer.setMonitored(true, for: other)                // a meter is queued
        XCTAssertEqual(h.mixer.tapKind(for: other), "pending")
        h.processes[app] = false                              // every app pauses; capture may be revoked now
        h.processes[other] = false
        h.mixer.refresh()
        h.mixer.update(other) { $0.volume = 1.5 }
        h.tapQueue.resume()
        await h.drain()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(h.log.made.filter { !$0.monitorOnly }.count, muting, "no muting tap made: \(h.log.made)")
    }

    /// Infers the grant from the app's probe; the app then has a muting tap.
    private func inferred(_ h: Harness) async {
        h.mixer.tryAnyway()
        await h.drain()
        h.mixer.testTapParameters(for: app)?.reportInputSignal()
        h.advance(1)
        h.mixer.pollPermission()
        await h.drain()
        XCTAssertEqual(h.mixer.tapKind(for: app), "processing")
    }

    private func settle(_ h: Harness) async {
        await h.drain()
        try? await Task.sleep(nanoseconds: 50_000_000)
        await h.drain()
    }

    /// A meter queued for a playing app doesn't hide that the only installed tap paused: after the
    /// pause, adjusting that app makes no muting tap before capture is proved again.
    func testQueuedMeterDoesNotHideAPause() async {
        let other = "com.example.other"
        let h = Harness(.unknown, processes: [app: true, other: true], saved: boosted)
        await inferred(h)
        let muting = h.log.made.filter { !$0.monitorOnly }.count
        h.tapQueue.suspend()
        h.mixer.setMonitored(true, for: other)                // a meter is queued
        h.processes[app] = false                              // the only tapped app pauses
        h.mixer.refresh()
        h.processes[app] = true                               // and resumes, heard by nothing yet
        h.mixer.refresh()
        h.mixer.update(other) { $0.volume = 1.5 }
        h.tapQueue.resume()
        await settle(h)
        XCTAssertEqual(h.log.made.filter { !$0.monitorOnly }.count, muting, "no muting tap made: \(h.log.made)")
    }

    /// A tap for processes the app no longer has (its helper was replaced) is no proof of capture: the
    /// replacement gets a probe, not a muting tap.
    func testObsoleteTapIsNoProof() async {
        let h = Harness(.unknown, saved: boosted)
        await inferred(h)
        let muting = h.log.made.filter { !$0.monitorOnly }.count
        h.processes["com.aaa.first"] = false                  // sorts first: the app's process object changes
        h.mixer.refresh()
        await settle(h)
        XCTAssertEqual(h.log.made.filter { !$0.monitorOnly }.count, muting, "no muting tap made: \(h.log.made)")
        XCTAssertEqual(h.mixer.tapKind(for: app), "monitor")
    }

    /// A denial preflight already reports stops a muting tap on an inferred grant, before the next poll.
    func testDenialIsSeenBeforeAMutingTapIsQueued() async {
        let other = "com.example.other"
        let h = Harness(.unknown, processes: [app: true, other: true], saved: boosted)
        await inferred(h)
        let muting = h.log.made.filter { !$0.monitorOnly }.count
        h.permission.current = .denied
        h.mixer.update(other) { $0.volume = 1.5 }
        await settle(h)
        XCTAssertEqual(h.log.made.filter { !$0.monitorOnly }.count, muting, "no muting tap made: \(h.log.made)")
        XCTAssertEqual(h.mixer.banner, .denied)
    }

    /// A muting request still queued when preflight starts reporting a denial never calls the factory.
    func testDenialBeforeAQueuedMutingTapRunsStopsIt() async {
        let other = "com.example.other"
        let h = Harness(.unknown, processes: [app: true, other: true], saved: boosted)
        await inferred(h)
        let muting = h.log.made.filter { !$0.monitorOnly }.count
        h.tapQueue.suspend()
        h.mixer.update(other) { $0.volume = 1.5 }
        XCTAssertEqual(h.mixer.tapKind(for: other), "pending")
        h.permission.current = .denied                    // before the worker runs and before the next poll
        h.tapQueue.resume()
        await settle(h)
        XCTAssertEqual(h.log.made.filter { !$0.monitorOnly }.count, muting, "no muting tap made: \(h.log.made)")
    }

    /// A muting request queued for an app that had no tap has heard nothing: it never hides the pause
    /// of the only tapped app, so it doesn't start on the stale inference after that pause.
    func testQueuedMutingTapForAnUntappedAppDoesNotHideAPause() async {
        let other = "com.example.other"
        let h = Harness(.unknown, processes: [app: true, other: true], saved: boosted)
        await inferred(h)
        let muting = h.log.made.filter { !$0.monitorOnly }.count
        h.tapQueue.suspend()
        h.mixer.update(other) { $0.volume = 1.5 }
        XCTAssertEqual(h.mixer.tapKind(for: other), "pending")
        h.processes[app] = false                          // the only tapped app pauses
        h.mixer.refresh()
        h.tapQueue.resume()                               // capture revoked meanwhile; preflight still unknown
        await settle(h)
        XCTAssertEqual(h.log.made.filter { !$0.monitorOnly }.count, muting, "no muting tap made: \(h.log.made)")
    }

    /// A meter that reports playback but never heard audio is no proof of capture: replacing it with
    /// a muting tap doesn't hide that the only heard tap paused.
    func testQueuedMutingTapForAnUnheardMeterDoesNotHideAPause() async {
        let other = "com.example.other"
        let h = Harness(.unknown, processes: [app: true, other: true], saved: boosted)
        await inferred(h)
        h.mixer.setMonitored(true, for: other)
        await settle(h)
        XCTAssertEqual(h.mixer.tapKind(for: other), "monitor")
        let muting = h.log.made.filter { !$0.monitorOnly }.count
        h.tapQueue.suspend()
        h.mixer.update(other) { $0.volume = 1.5 }         // its meter has delivered no audio
        XCTAssertEqual(h.mixer.tapKind(for: other), "pending")
        h.processes[app] = false                          // the only heard tap pauses
        h.mixer.refresh()
        h.tapQueue.resume()                               // capture revoked meanwhile; preflight still unknown
        await settle(h)
        XCTAssertEqual(h.log.made.filter { !$0.monitorOnly }.count, muting, "no muting tap made: \(h.log.made)")
    }

    /// A probe queued while the status is unknown is not made once preflight reports a denial.
    func testDenialBeforeAQueuedProbeRunsStopsIt() async {
        let h = Harness(.unknown, processes: [app: true], saved: boosted)
        h.tapQueue.suspend()
        h.mixer.tryAnyway()
        XCTAssertEqual(h.mixer.tapKind(for: app), "pending")
        h.permission.current = .denied                    // before the worker runs and before the next poll
        h.tapQueue.resume()
        await settle(h)
        XCTAssertEqual(h.log.made.count, 0, "no probe made: \(h.log.made)")
        XCTAssertEqual(h.mixer.permission, .denied)
    }

    /// With two probes, audio one of them heard before its app paused is no proof while only the
    /// other app plays: that one has to hear audio itself.
    func testPausedProbesOldAudioIsNoProofForAnotherApp() async {
        let other = "com.example.other"
        let h = Harness(.unknown, processes: [app: true, other: true], saved: boosted)
        h.mixer.update(other) { $0.volume = 1.5 }
        h.mixer.tryAnyway()
        await h.drain()
        XCTAssertEqual(h.mixer.tapKind(for: other), "monitor")
        h.mixer.testTapParameters(for: app)?.reportInputSignal()
        h.processes[app] = false                              // paused before the next poll
        h.mixer.refresh()
        h.advance(1)
        h.mixer.pollPermission()
        XCTAssertEqual(h.mixer.banner, .unknown(probing: true), "the playing app's probe heard nothing")
        h.processes[app] = true                               // resumed: still nothing heard since
        h.mixer.refresh()
        h.advance(1)
        h.mixer.pollPermission()
        XCTAssertEqual(h.mixer.banner, .unknown(probing: true), "audio from before the pause is no proof")
    }

    /// A queued muting request dropped because the app's helper was replaced leaves no saved volume
    /// unapplied: capture is proved again with a probe for the new processes.
    func testReplacedHelperProvesTheGrantAgain() async {
        let h = Harness(.unknown, saved: boosted)
        h.mixer.tryAnyway()
        await h.drain()
        h.mixer.testTapParameters(for: app)?.reportInputSignal()
        h.tapQueue.suspend()
        h.advance(1)
        h.mixer.pollPermission()
        XCTAssertEqual(h.mixer.tapKind(for: app), "pending")  // the muting tap is queued
        h.processes["com.aaa.first"] = false                  // sorts first: the app's process object changes
        h.mixer.refresh()
        h.tapQueue.resume()
        await h.drain()
        try? await Task.sleep(nanoseconds: 50_000_000)
        await h.drain()
        XCTAssertEqual(h.mixer.banner, .unknown(probing: true), "still checking, not back to Try anyway")
        XCTAssertEqual(h.mixer.tapKind(for: app), "monitor")
    }

    /// Audio a queued probe heard before its app paused is no proof once the app resumes.
    func testQueuedProbesAudioFromBeforeAPauseIsNoProof() async {
        let h = Harness(.unknown, saved: boosted)
        h.tapQueue.suspend()
        h.mixer.tryAnyway()
        XCTAssertEqual(h.mixer.tapKind(for: app), "pending")
        h.mixer.testPendingParameters(for: app)?.reportInputSignal()
        h.processes[app] = false
        h.mixer.refresh()
        h.processes[app] = true
        h.mixer.refresh()
        h.tapQueue.resume()
        await h.drain()
        try? await Task.sleep(nanoseconds: 50_000_000)
        await h.drain()
        h.advance(1)
        h.mixer.pollPermission()
        XCTAssertEqual(h.mixer.banner, .unknown(probing: true), "not inferred from audio before the pause")
    }

    /// A meter whose tap failed is tried again when it is switched off and on.
    func testMeterSwitchedOnAgainRetriesAFailedTap() async {
        let h = Harness(.granted)
        h.log.fails = true
        h.mixer.setMonitored(true, for: app)
        XCTAssertNil(h.mixer.tapKind(for: app))
        h.mixer.setMonitored(false, for: app)
        h.log.fails = false
        h.mixer.setMonitored(true, for: app)
        XCTAssertEqual(h.mixer.tapKind(for: app), "monitor")
    }

    /// A queued muting request for an app that is back at default settings (only its meter is still
    /// wanted) never starts: a meter-only tap is made instead.
    func testQueuedMutingRequestIsDroppedWhenOnlyAMeterIsWanted() async {
        let other = "com.example.other"
        let h = Harness(.unknown, processes: [app: true, other: true], saved: boosted)
        h.mixer.tryAnyway()
        await h.drain()
        h.mixer.testTapParameters(for: app)?.reportInputSignal()
        h.advance(1)
        h.mixer.pollPermission()
        await h.drain()
        XCTAssertEqual(h.mixer.tapKind(for: app), "processing")
        h.mixer.setMonitored(true, for: other)
        await h.drain()
        XCTAssertEqual(h.mixer.tapKind(for: other), "monitor")
        let muting = h.log.made.filter { !$0.monitorOnly }.count
        h.tapQueue.suspend()
        h.mixer.update(other) { $0.volume = 1.5 }             // a muting tap is queued
        XCTAssertEqual(h.mixer.tapKind(for: other), "pending")
        h.mixer.reset(other)                                  // back to 100% before it starts
        h.tapQueue.resume()
        await h.drain()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(h.log.made.filter { !$0.monitorOnly }.count, muting, "no muting tap made: \(h.log.made)")
        XCTAssertEqual(h.mixer.tapKind(for: other), "monitor")
    }

    /// A probe failing after another app's probe proved capture does not keep its app from mixing.
    func testLateProbeFailureAfterAnInferredGrantDoesNotBlockMixing() async {
        let other = "com.example.other"
        let h = Harness(.unknown, processes: [app: true, other: true], saved: boosted)
        let gate = h.log.hold(0)
        h.mixer.tryAnyway()                                   // app's probe, held
        try? await Task.sleep(nanoseconds: 50_000_000)
        h.mixer.update(other) { $0.volume = 1.5 }             // other's probe
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(h.mixer.tapKind(for: other), "monitor")
        h.mixer.testTapParameters(for: other)?.reportInputSignal()
        h.advance(1)
        h.mixer.pollPermission()
        XCTAssertEqual(h.mixer.banner, .none, "capture inferred")
        try? await Task.sleep(nanoseconds: 100_000_000)
        h.log.fails = true                                    // the held probe fails late
        gate.signal()
        try? await Task.sleep(nanoseconds: 100_000_000)
        h.log.fails = false
        await h.drain()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(h.mixer.tapKind(for: app), "processing")
    }

    /// The tooltip of a failed row is in the app's language, without Core Audio's English step names.
    func testFailureTooltipHasNoEnglishStepName() {
        let detail = MixerModel.failureDetail(CoreAudioError(status: -1, what: "Reading output device UID"))
        XCTAssertFalse(detail.contains("Reading"), detail)
        XCTAssertTrue(detail.contains("-1"), detail)
    }
}
