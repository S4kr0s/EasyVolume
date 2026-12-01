import CoreAudio
import Foundation
import os
@testable import EasyVolume

/// A defaults suite that is removed again after the test.
func makeDefaults(_ name: String = #function) -> UserDefaults {
    let suite = "EasyVolumeTests.\(name).\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    return defaults
}

@MainActor
final class FakePermission: AudioCapturePermissionProvider {
    var current: AudioCaptureStatus { didSet { let now = current; mirror.withLock { $0 = now } } }
    /// `current` for the tap queue's thread.
    private nonisolated let mirror: OSAllocatedUnfairLock<AudioCaptureStatus>
    var requests = 0
    /// What the status becomes once the prompt is answered (nil = stays as it is: dismissed).
    var answer: AudioCaptureStatus?
    var pending: (@MainActor () -> Void)?

    init(_ status: AudioCaptureStatus) {
        mirror = OSAllocatedUnfairLock(initialState: status)
        current = status
    }
    func status() -> AudioCaptureStatus { current }
    nonisolated func backgroundStatus() -> @Sendable () -> AudioCaptureStatus {
        let mirror = mirror
        return { mirror.withLock { $0 } }
    }
    func request(_ completion: @escaping @MainActor () -> Void) {
        requests += 1
        pending = completion
    }
    /// Simulates the user answering (or dismissing) the prompt.
    func finishPrompt() {
        if let answer { current = answer }
        let done = pending
        pending = nil
        done?()
    }
}

final class FakeTap: MixerTap {
    let serial: Int
    let processObjects: [AudioObjectID]
    let monitorOnly: Bool
    let params: TapParameters
    init(_ processObjects: [AudioObjectID], _ params: TapParameters, monitorOnly: Bool, serial: Int = 0) {
        self.serial = serial
        self.processObjects = processObjects
        self.params = params
        self.monitorOnly = monitorOnly
    }
}

final class TapLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _made: [(String, Bool)] = []
    private var _threads: [Bool] = []
    var made: [(name: String, monitorOnly: Bool)] { lock.withLock { _made.map { ($0.0, $0.1) } } }
    var madeOnMainThread: [Bool] { lock.withLock { _threads } }
    /// Tap creations wait here when a test holds them (by call number, from 0).
    private var _gates: [Int: DispatchSemaphore] = [:]
    func hold(_ call: Int) -> DispatchSemaphore {
        lock.withLock {
            let gate = DispatchSemaphore(value: 0)
            _gates[call] = gate
            return gate
        }
    }

    /// While true, tap creation throws (say, the output device went away).
    private var _fails = false
    var fails: Bool { get { lock.withLock { _fails } } set { lock.withLock { _fails = newValue } } }

    @discardableResult
    func record(_ name: String, _ monitorOnly: Bool) -> Int {
        let (call, gate) = lock.withLock {
            _made.append((name, monitorOnly))
            _threads.append(Thread.isMainThread)
            return (_made.count - 1, _gates[_made.count - 1])
        }
        gate?.wait()
        return call
    }
}

/// A mixer wired to fakes: one audio process per entry in `processes` (bundle ID → playing).
/// AppIdentity caches owners by PID for the whole process, so every harness gets its own PIDs.
@MainActor private var nextPIDBase: pid_t = 900_000

@MainActor
final class Harness {
    private let pidBase: pid_t = {
        nextPIDBase += 100
        return nextPIDBase
    }()
    let permission: FakePermission
    let log = TapLog()
    /// Background tap creation; tests suspend it to act before a queued request starts.
    let tapQueue = DispatchQueue(label: "EasyVolumeTests.taps", attributes: .concurrent)
    let defaults: UserDefaults
    var processes: [String: Bool]
    var clock = Date(timeIntervalSince1970: 1_000_000)
    lazy var mixer: MixerModel = {
        let log = self.log
        let env = MixerEnvironment(
            defaults: defaults,
            permission: permission,
            listProcesses: { [unowned self] in
                self.processes.keys.sorted().enumerated().map { index, id in
                    // A PID that doesn't exist, so AppIdentity falls back to the bundle ID.
                    AudioProcess(object: AudioObjectID(9000 + index), pid: self.pidBase + pid_t(index),
                                 isRunningOutput: self.processes[id] ?? false, bundleID: id)
                }
            },
            makeTap: { processes, _, params, name, monitorOnly in
                let call = log.record(name, monitorOnly)
                if log.fails { throw NSError(domain: "FakeTap", code: 1) }
                return FakeTap(processes, params, monitorOnly: monitorOnly, serial: call)
            },
            now: { [unowned self] in self.clock },
            observeSystem: false,
            tapQueue: tapQueue)
        return MixerModel(environment: env)
    }()

    init(_ status: AudioCaptureStatus, processes: [String: Bool] = ["com.example.player": true],
         saved: [String: AppSettings] = [:]) {
        permission = FakePermission(status)
        self.processes = processes
        defaults = makeDefaults("Harness")
        if !saved.isEmpty {
            defaults.set(try! JSONEncoder().encode(saved), forKey: "appSettings")
        }
        _ = mixer  // launch now, like the app does
    }

    func advance(_ seconds: TimeInterval) { clock.addTimeInterval(seconds) }

    /// Lets background tap creation (unknown status) finish.
    func drain() async {
        for _ in 0..<50 {
            try? await Task.sleep(nanoseconds: 10_000_000)
            if !mixer.hasPendingTaps { return }
        }
    }
}
