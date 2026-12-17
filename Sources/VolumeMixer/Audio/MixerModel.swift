import AppKit
import CoreAudio
import Foundation
import Observation
import Synchronization

struct AppSettings: Codable, Equatable {
    /// 0...2 (0% to 200%).
    var volume: Double = 1
    var limiterEnabled = false
    /// Limiter ceiling in dBFS.
    var limiterThresholdDB: Double = -12

    var isDefault: Bool { self == AppSettings() }
}

struct AudioApp: Identifiable, Equatable {
    let owner: AppIdentity.Owner
    var id: String { owner.id }
    var name: String { owner.name }
    var processObjects: [AudioObjectID]
    var isPlaying: Bool

    static func == (a: AudioApp, b: AudioApp) -> Bool {
        a.owner === b.owner && a.processObjects == b.processObjects && a.isPlaying == b.isPlaying
    }
}

@Observable final class Meter {
    var peak: Float = 0
    var reduction: Float = 1
}

/// A tap as the model sees it (a real `AppTap`, or a fake in tests).
protocol MixerTap: AnyObject {
    var processObjects: [AudioObjectID] { get }
    var monitorOnly: Bool { get }
    var params: TapParameters { get }
}

/// One audio-producing process, as read from Core Audio.
struct AudioProcess: Sendable {
    let object: AudioObjectID
    let pid: pid_t
    let isRunningOutput: Bool
    let bundleID: String
}

/// A tap that couldn't be created: a short sentence for the row, the technical detail for the tooltip.
struct TapFailure: Equatable {
    let message: String
    let detail: String
}

/// What the panel should say about the Audio Capture permission.
enum PermissionBanner: Equatable {
    case none, requesting, askAgain, denied
    /// The status can't be read; `probing` while "Try anyway" is testing a non-muting tap.
    case unknown(probing: Bool)
}

/// Everything the model touches outside itself, so tests can replace it.
struct MixerEnvironment {
    typealias TapFactory = @Sendable (_ processes: [AudioObjectID], _ device: AudioObjectID, _ params: TapParameters,
                                      _ name: String, _ monitorOnly: Bool) throws -> MixerTap
    var defaults: UserDefaults
    var permission: AudioCapturePermissionProvider
    var listProcesses: @MainActor () -> [AudioProcess]
    var makeTap: TapFactory
    var now: @MainActor () -> Date
    /// System listeners and polling (off in tests, which drive `refresh()` themselves).
    var observeSystem: Bool
    /// Where taps are created while the permission is unknown (a prompt there blocks that thread).
    var tapQueue: DispatchQueue = .global(qos: .userInitiated)

    @MainActor static func live() -> MixerEnvironment {
        MixerEnvironment(
            defaults: .standard,
            permission: TCCAudioCapturePermission(),
            listProcesses: {
                AudioObjectID.processObjects().map { object in
                    AudioProcess(object: object,
                                 pid: object.read(kAudioProcessPropertyPID, default: -1),
                                 isRunningOutput: object.read(kAudioProcessPropertyIsRunningOutput, default: UInt32(0)) != 0,
                                 bundleID: object.readString(kAudioProcessPropertyBundleID) ?? "")
                }
            },
            makeTap: { processes, device, params, name, monitorOnly in
                try AppTap(processObjects: processes, outputDevice: device, params: params, name: name, monitorOnly: monitorOnly)
            },
            now: { Date() },
            observeSystem: true)
    }
}

/// Transfers ownership to the main actor after background creation.
private enum TapResult: @unchecked Sendable {
    case permissionChanged
    case finished(Result<MixerTap, Error>)
}

private final class TapRequest: Sendable {
    let processes: [AudioObjectID]
    let monitorOnly: Bool
    // A queued upgrade stands in for the playing probe when detecting pauses.
    let replacesHeardTap: Bool
    let cancelled = Atomic<Bool>(false)

    init(_ processes: [AudioObjectID], monitorOnly: Bool, replacesHeardTap: Bool) {
        self.processes = processes
        self.monitorOnly = monitorOnly
        self.replacesHeardTap = replacesHeardTap
    }
}

@MainActor
@Observable
final class MixerModel {
    private(set) var apps: [AudioApp] = []
    private(set) var settings: [String: AppSettings] = [:]
    private(set) var errors: [String: TapFailure] = [:]
    private(set) var meters: [String: Meter] = [:]
    private(set) var permission: AudioCaptureStatus = .notDetermined
    private(set) var requestInFlight = false
    /// The prompt was requested at least once this launch (later requests need "Ask again").
    private(set) var requestAttempted = false
    /// Unknown status only: "Try anyway" is running non-muting taps to see whether audio arrives.
    private(set) var probing = false
    /// Unknown status only: a non-muting tap delivered audio, so capture works.
    private(set) var inferredGrant = false

    /// Apps whose level should be measured even at default settings (Discord, for the per-person display).
    private var monitored: Set<String> = []

    @ObservationIgnored private let env: MixerEnvironment
    @ObservationIgnored private var taps: [String: MixerTap] = [:]
    /// Taps being created in the background, by app, with the request's token: a completion only
    /// installs its tap while it is still the latest request (an output change starts a new one).
    @ObservationIgnored private var pendingTaps: [String: TapRequest] = [:] {
        willSet { for (id, request) in pendingTaps where newValue[id] !== request { request.cancelled.store(true, ordering: .relaxed) } }
    }
    @ObservationIgnored private var params: [String: TapParameters] = [:]
    @ObservationIgnored private var failedProcesses: [String: [AudioObjectID]] = [:]
    @ObservationIgnored private var silentSince: [String: Date] = [:]
    /// Apps whose installed tap heard audio while playing at the last poll that checked it.
    @ObservationIgnored private var heardTaps: Set<String> = []
    /// Since when no tapped app has been playing while capture is only inferred.
    @ObservationIgnored private var pausedSince: Date?
    @ObservationIgnored private var outputDevice = AudioObjectID.defaultOutputDevice()
    @ObservationIgnored private var listeners: [PropertyListener] = []
    @ObservationIgnored private var pollTimer: Timer?
    @ObservationIgnored private var meterTimer: Timer?
    @ObservationIgnored private var debugTimer: Timer?
    @ObservationIgnored private var saveTimer: Timer?
    @ObservationIgnored private var persisted: [String: AppSettings] = [:]
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private var lastPermissionCheck = Date.distantPast
    @ObservationIgnored private let defaultsKey = "appSettings"

    /// Re-check the permission this often while the panel is shown, and otherwise.
    static let permissionIntervalShown: TimeInterval = 2
    static let permissionIntervalHidden: TimeInterval = 5
    /// Unknown status: a processing tap that gets only silence this long while its app plays means capture stopped.
    static let silenceLimit: TimeInterval = 2
    /// How long every tapped app may stay paused before an inferred grant has to be proved again.
    /// Longer than a usual pause, so resuming playback rarely sees the probe.
    static let pauseLimit: TimeInterval = 30

    init(environment: MixerEnvironment? = nil) {
        env = environment ?? .live()
        if let data = env.defaults.data(forKey: defaultsKey),
           let saved = try? JSONDecoder().decode([String: AppSettings].self, from: data) {
            settings = saved
            persisted = saved
        }
        permission = env.permission.status()
        lastPermissionCheck = env.now()
        if env.observeSystem {
            listeners = [
                PropertyListener(object: .system, selector: kAudioHardwarePropertyProcessObjectList) { [weak self] in
                    MainActor.assumeIsolated { self?.refresh() }
                },
                PropertyListener(object: .system, selector: kAudioHardwarePropertyDefaultOutputDevice) { [weak self] in
                    MainActor.assumeIsolated { self?.outputDeviceChanged() }
                },
            ]
        }
        refresh()
        if env.observeSystem { startDebugLogging() }
    }

    /// VM_DEBUG=1 logs discovered apps and tap levels every second;
    /// VM_DEBUG_GAIN="<app id>=<gain>" forces a volume, VM_DEBUG_MONITOR="<app id>" a measuring-only tap.
    private func startDebugLogging() {
        let env = ProcessInfo.processInfo.environment
        guard env["VM_DEBUG"] == "1" else { return }
        if let spec = env["VM_DEBUG_GAIN"], let eq = spec.lastIndex(of: "="), let gain = Double(spec[spec.index(after: eq)...]) {
            update(String(spec[..<eq])) { $0.volume = gain }
        }
        if let id = env["VM_DEBUG_MONITOR"] { setMonitored(true, for: id) }
        for p in params.values { p.meteringEnabled.store(true, ordering: .relaxed) }
        debugTimer = repeating(every: 1) { mixer in
            let apps = mixer.allGroups.values.map { "\($0.id)\($0.isPlaying ? "*" : "")" }.sorted()
            print("apps:", apps.joined(separator: " "), "permission:", mixer.permission, "banner:", mixer.banner)
            for (id, tap) in mixer.taps {
                let m = tap.params.takeMeters()
                print(String(format: "tap %@ gain=%.2f peak=%.4f reduction=%.3f", id, tap.params.gain, m.peak, m.reduction))
            }
            if !mixer.errors.isEmpty { print("errors:", mixer.errors.mapValues(\.detail)) }
            fflush(stdout)
        }
    }

    private func repeating(every seconds: TimeInterval, _ action: @escaping @MainActor (MixerModel) -> Void) -> Timer {
        Timer.scheduledTimer(withTimeInterval: seconds, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, !self.stopped else { timer.invalidate(); return }
                action(self)
            }
        }
    }

    // MARK: Settings

    func settings(for id: String) -> AppSettings { settings[id] ?? AppSettings() }

    func update(_ id: String, _ change: (inout AppSettings) -> Void) {
        var s = settings(for: id)
        change(&s)
        let next = s.isDefault ? nil : s
        if settings[id] != next {
            settings[id] = next
            scheduleSave()
        } else if failedProcesses[id] == nil { return }
        failedProcesses[id] = nil
        applyParameters(id)
        reconcileTap(id)
        updatePolling()
    }

    func reset(_ id: String) {
        update(id) { $0 = AppSettings() }
    }

    func setMonitored(_ on: Bool, for id: String) {
        guard monitored.contains(id) != on else { return }
        if on { monitored.insert(id) } else { monitored.remove(id) }
        if on { failedProcesses[id] = nil }   // switched on again: a failed tap is tried once more
        reconcileTap(id)
        updatePolling()
    }

    private func scheduleSave() {
        let deadline = Date(timeIntervalSinceNow: 0.3)
        if let saveTimer {
            saveTimer.fireDate = deadline
        } else {
            saveTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.flushSettings() }
            }
        }
    }

    func flushSettings() {
        saveTimer?.invalidate()
        saveTimer = nil
        guard settings != persisted, let data = try? JSONEncoder().encode(settings) else { return }
        env.defaults.set(data, forKey: defaultsKey)
        persisted = settings
    }

    // MARK: Meters

    private var panelShown = false

    func setMetering(_ on: Bool) {
        panelShown = on
        for p in params.values {
            _ = p.takeMeters()
            p.meteringEnabled.store(on || debugTimer != nil, ordering: .relaxed)
        }
        meterTimer?.invalidate()
        meterTimer = nil
        if !on {
            // The drag is over. Return apps left at 100% to their direct path.
            for id in taps.keys where settings[id] == nil && !monitored.contains(id) {
                discardTap(id)
            }
            forgetInferredGrantIfIdle()
            endFailedProbe()
            meters.removeAll()
            flushSettings()
            updatePolling()
            return
        }
        refresh()
        checkPermission()
        meterTimer = repeating(every: 1.0 / 20) { $0.updateMeters() }
    }

    private func updateMeters() {
        for id in meters.keys where taps[id] == nil { meters[id] = nil }
        for (id, tap) in taps {
            let m = tap.params.takeMeters()
            let meter = meters[id] ?? Meter()
            if meters[id] == nil { meters[id] = meter }
            // Each row observes only its own level. Stop publishing inaudible tails.
            let peak = max(m.peak, meter.peak * 0.8)
            let reduction = min(m.reduction, meter.reduction + (1 - meter.reduction) * 0.2)
            meter.peak = peak < 0.00001 ? 0 : peak
            meter.reduction = reduction > 0.99999 ? 1 : reduction
        }
    }

    // Only the panel and unknown-permission probes need live playback state.
    // Hidden processing taps still need revocation checks, without process scans.
    var pollInterval: TimeInterval? {
        if stopped { return nil }
        if panelShown || !pendingTaps.isEmpty || (permission == .unknown && !taps.isEmpty) { return 1 }
        return !taps.isEmpty || (permission != .granted && wantsTaps) ? Self.permissionIntervalHidden : nil
    }

    private func updatePolling() {
        guard env.observeSystem else { return }
        let interval = pollInterval
        guard pollTimer?.timeInterval != interval else { return }
        pollTimer?.invalidate()
        pollTimer = interval.map { seconds in
            repeating(every: seconds) { mixer in
                if seconds == 1 { mixer.refresh() }
                mixer.pollPermission()
            }
        }
    }

    // MARK: Permission

    var banner: PermissionBanner {
        switch permission {
        case .granted:
            return .none
        case .denied:
            return .denied
        case .notDetermined:
            if requestInFlight { return .requesting }
            return requestAttempted ? .askAgain : .none
        case .unknown:
            return inferredGrant ? .none : .unknown(probing: probing)
        }
    }

    private var processingAllowed: Bool {
        permission == .granted || (permission == .unknown && inferredGrant)
    }

    private var monitorAllowed: Bool {
        processingAllowed || (permission == .unknown && probing)
    }

    /// Some present app needs a tap (non-default settings, or monitored).
    private var wantsTaps: Bool {
        allGroups.keys.contains { settings[$0] != nil || monitored.contains($0) }
    }

    /// Shows the system prompt ("Ask again" after a dismissal). Never blocks.
    func requestPermission() {
        guard permission == .notDetermined, !requestInFlight else { return }
        requestInFlight = true
        requestAttempted = true
        env.permission.request { [weak self] in
            guard let self else { return }
            self.requestInFlight = false
            self.checkPermission()
        }
    }

    /// Unknown status: try a non-muting tap; only audio actually arriving counts as permission.
    func tryAnyway() {
        guard permission == .unknown, !inferredGrant, canTryAnyway else { return }
        defer { updatePolling() }
        probing = true
        failedProcesses.removeAll()   // a retry tries the apps whose earlier tap failed, too
        for id in allGroups.keys { reconcileTap(id) }
    }

    /// "Try anyway" needs an app to test with: one adjusted or shown in Discord.
    var canTryAnyway: Bool { wantsTaps }

    func pollPermission() {
        guard pollInterval != nil else { return }
        let interval = panelShown ? Self.permissionIntervalShown : Self.permissionIntervalHidden
        if permission == .unknown || env.now().timeIntervalSince(lastPermissionCheck) >= interval {
            checkPermission(onlyChanges: true)
        }
    }

    /// Re-reads the permission and acts on a change: a revocation tears every tap down at once
    /// (so no app stays muted), a grant (re)creates them.
    func checkPermission(onlyChanges: Bool = false) {
        guard !stopped else { return }
        defer { updatePolling() }
        lastPermissionCheck = env.now()
        let status = env.permission.status()
        if onlyChanges && status == permission && status != .unknown { return }
        if status != permission {
            let wasAllowed = monitorAllowed
            permission = status
            for p in params.values { p.detectSignal.store(status == .unknown, ordering: .relaxed) }
            if status != .unknown { probing = false; inferredGrant = false }
            if wasAllowed && !monitorAllowed { removeAllTaps() }
            if status == .granted {
                // Probes still being created belong to the unknown status: their late results (a
                // failure would block the tap) are dropped, and the taps are made again, processing.
                pendingTaps.removeAll()
                failedProcesses.removeAll()
            }
        }
        if permission == .unknown { checkInferredGrant() }
        for id in allGroups.keys { reconcileTap(id) }
    }

    private func checkInferredGrant() {
        let now = env.now()
        guard probing || inferredGrant else { return }
        if !anyTapPlaying {
            if !inferredGrant { dropAudioFromBeforeThePause(); return }
            if pausedSince == nil { pauseSeen(at: now) }
            if let pausedSince, now.timeIntervalSince(pausedSince) >= Self.pauseLimit { proveGrantAgain() }
            return
        }

        // Consume even paused taps' stale audio. One audible playing app proves
        // capture for all, including other apps playing digital silence.
        heardTaps.removeAll(keepingCapacity: true)
        for (id, tap) in taps where tap.params.takeInputSignal() && allGroups[id]?.isPlaying == true {
            heardTaps.insert(id)
        }
        if !heardTaps.isEmpty {
            if !inferredGrant { failedProcesses.removeAll() }
            inferredGrant = true
            silentSince.removeAll()
            pausedSince = nil
            return
        }
        guard inferredGrant else { return }
        for id in taps.keys {
            guard allGroups[id]?.isPlaying == true else { silentSince[id] = nil; continue }
            let since = silentSince[id] ?? now
            silentSince[id] = since
            if now.timeIntervalSince(since) >= Self.silenceLimit {
                inferredGrant = false
                removeAllTaps()
                return
            }
        }
    }

    /// Only current processes and upgrades of heard probes can prove capture.
    private var anyTapPlaying: Bool {
        taps.contains { id, tap in
            guard let app = allGroups[id], app.isPlaying else { return false }
            return tap.processObjects == app.processObjects
        } || pendingTaps.contains { !$0.value.monitorOnly && $0.value.replacesHeardTap && allGroups[$0.key]?.isPlaying == true }
    }

    private func dropAudioFromBeforeThePause() {
        // Queued probes too: their parameters can hear audio before the result is installed.
        for p in params.values { _ = p.takeInputSignal() }
    }

    /// Every tapped app paused on an inferred grant: muting requests still queued never start, and
    /// the apps that wanted them get probes instead (see reconcileTap).
    private func pauseSeen(at now: Date, reconcile: Bool = true) {
        pausedSince = now
        heardTaps.removeAll()
        dropAudioFromBeforeThePause()
        let muting = pendingTaps.filter { !$0.value.monitorOnly }.map(\.key)
        for id in muting { pendingTaps[id] = nil }
        if reconcile { for id in muting { reconcileTap(id) } }
    }

    /// The taps go back to non-muting probes until audio arrives again.
    private func proveGrantAgain() {
        inferredGrant = false
        // Muting taps queued on the old inference never start; the callers reconcile, making probes.
        pendingTaps.removeAll()
        probing = true
        pausedSince = nil
        silentSince.removeAll()
    }

    /// Return to “Try anyway” if every probe failed or quit.
    private func endFailedProbe() {
        guard probing, !inferredGrant, taps.isEmpty, pendingTaps.isEmpty else { return }
        probing = false
    }

    /// An inferred grant holds only while a tap keeps proving capture works. With no tap left there is
    /// no way to notice a revocation, so the next tap starts over with a non-muting probe.
    private func forgetInferredGrantIfIdle() {
        guard permission == .unknown, inferredGrant, taps.isEmpty, pendingTaps.isEmpty else { return }
        inferredGrant = false
        probing = false
        silentSince.removeAll()
        pausedSince = nil
    }

    private func discardTap(_ id: String) {
        taps[id] = nil
        params[id] = nil
        heardTaps.remove(id)
        silentSince[id] = nil
        failedProcesses[id] = nil
        errors[id] = nil
    }

    private func removeAllTaps() {
        taps.removeAll()
        heardTaps.removeAll()
        pendingTaps.removeAll()
        silentSince.removeAll()
    }

    // MARK: Discovery

    func refresh() {
        guard !stopped else { return }
        defer { updatePolling() }
        let ownPID = getpid()
        var groups: [String: AudioApp] = [:]
        let processes = env.listProcesses()
        AppIdentity.prune(processes)
        for process in processes {
            guard process.pid > 0, process.pid != ownPID else { continue }
            let owner = AppIdentity.resolve(process)

            if var app = groups[owner.id] {
                app.processObjects.append(process.object)
                app.isPlaying = app.isPlaying || process.isRunningOutput
                groups[owner.id] = app
            } else {
                groups[owner.id] = AudioApp(owner: owner,
                                            processObjects: [process.object], isPlaying: process.isRunningOutput)
            }
        }

        // A request for an app that quit, or whose processes changed, before it ran never starts.
        for (id, request) in pendingTaps where groups[id]?.processObjects != request.processes {
            pendingTaps[id] = nil
        }

        for id in params.keys where groups[id] == nil {
            discardTap(id)
        }

        let visible = groups.values
            .filter { $0.isPlaying || taps[$0.id] != nil || settings[$0.id] != nil }
            .sorted { ($0.isPlaying ? 0 : 1, $0.name.lowercased(), $0.id) < ($1.isPlaying ? 0 : 1, $1.name.lowercased(), $1.id) }

        allGroups = groups
        // A pause between polls also invalidates old audio, even for queued probes.
        if permission == .unknown {
            if inferredGrant, pausedSince == nil, !anyTapPlaying, !taps.isEmpty || !pendingTaps.isEmpty {
                pauseSeen(at: env.now(), reconcile: false)
            } else if !inferredGrant {
                for (id, p) in params where groups[id]?.isPlaying != true { _ = p.takeInputSignal() }
            }
        }
        if visible != apps { apps = visible }
        // Reconciled before an idle grant is forgotten: an app whose queued tap was just dropped
        // (a helper replaced) gets a probe that proves the grant again, not no tap at all.
        for id in groups.keys { reconcileTap(id) }
        forgetInferredGrantIfIdle()
        endFailedProbe()   // a probe whose apps all quit has nothing left to check
    }

    @ObservationIgnored private var allGroups: [String: AudioApp] = [:]

    private func outputDeviceChanged() {
        outputDevice = AudioObjectID.defaultOutputDevice()
        // An inferred grant is proved again on the new device rather than lost with the taps.
        if permission == .unknown, inferredGrant { proveGrantAgain() }
        // Aggregates are bound to the old device; rebuild them all on the new one.
        removeAllTaps()
        failedProcesses.removeAll()
        refresh()
    }

    // MARK: Taps

    private func applyParameters(_ id: String) {
        guard let p = params[id] else { return }
        let s = settings(for: id)
        p.gain = Float(s.volume)
        p.limiterEnabled = s.limiterEnabled
        p.threshold = Float(pow(10, s.limiterThresholdDB / 20))
    }

    /// Keep a processing tap through a slider crossing 100%. Never mute before capture works.
    private func reconcileTap(_ id: String) {
        guard let app = allGroups[id] else { return }
        let needsTap = settings[id] != nil || monitored.contains(id)
        // An unrelated app must not discard the grant while a replaced helper is reconciled.
        guard needsTap || taps[id] != nil || pendingTaps[id] != nil else { return }
        // A pause could hide revocation. Prove capture again before muting a new process.
        let keepsMutingTap = taps[id].map { !$0.monitorOnly && $0.processObjects == app.processObjects } ?? false
        if settings[id] != nil, !keepsMutingTap, pendingTaps[id]?.monitorOnly != false, permission == .unknown, inferredGrant,
           pausedSince != nil || !anyTapPlaying {
            proveGrantAgain()
            for other in allGroups.keys where other != id { reconcileTap(other) }
        }
        let wantProcessing = settings[id] != nil && processingAllowed
        let wantMonitor = !wantProcessing && needsTap && monitorAllowed
        var replacesHeardTap = false
        if let tap = taps[id] {
            let stale = tap.processObjects != app.processObjects
            if !stale && (tap.monitorOnly ? wantMonitor : processingAllowed) { return }
            // Only a tap that heard its app proves capture; a meter that never delivered audio doesn't.
            replacesHeardTap = !stale && app.isPlaying && heardTaps.contains(id)
            heardTaps.remove(id)
            taps[id] = nil
        }
        // Only a volume change asks: a meter alone (Discord, on joining a voice channel) never shows the prompt.
        if settings[id] != nil && permission == .notDetermined && !requestAttempted { requestPermission() }
        guard wantProcessing || wantMonitor else {
            pendingTaps[id] = nil
            forgetInferredGrantIfIdle()
            endFailedProbe()
            return
        }
        // A queued request of the other kind (muting where only a meter is wanted now) never starts.
        if let pending = pendingTaps[id], pending.monitorOnly == wantProcessing { pendingTaps[id] = nil }
        guard failedProcesses[id] != app.processObjects, pendingTaps[id] == nil else { forgetInferredGrantIfIdle(); return }

        // Every tap gets its own parameters, so audio an older tap still delivers (one being torn
        // down, or a discarded request's) never counts as this tap hearing anything.
        let p = TapParameters()
        p.meteringEnabled.store(panelShown || debugTimer != nil, ordering: .relaxed)
        p.detectSignal.store(permission == .unknown, ordering: .relaxed)
        params[id] = p
        applyParameters(id)
        let processes = app.processObjects, device = outputDevice
        let name = app.name, monitorOnly = !wantProcessing, makeTap = env.makeTap
        // A stale grant could block the main thread on a new permission prompt.
        if permission == .granted || !monitorOnly {
            guard env.permission.status() == permission else { checkPermission(); return }
        }
        let create = { Result { try makeTap(processes, device, p, name, monitorOnly) } }
        if permission == .granted {
            install(create(), for: id, processes: processes)
            return
        }

        // Unknown permission may prompt. Recheck on the worker just before creation.
        let request = TapRequest(processes, monitorOnly: monitorOnly, replacesHeardTap: replacesHeardTap)
        pendingTaps[id] = request
        let readStatus = env.permission.backgroundStatus(), queuedWith = permission
        env.tapQueue.async { [weak self] in
            guard !request.cancelled.load(ordering: .relaxed) else { return }
            let changed = readStatus() != queuedWith
            guard !request.cancelled.load(ordering: .relaxed) else { return }
            let result: TapResult = changed ? .permissionChanged : .finished(create())
            DispatchQueue.main.async { [weak self] in self?.finish(request, for: id, result: result) }
        }
    }

    private func finish(_ request: TapRequest, for id: String, result: TapResult) {
        guard !stopped, pendingTaps[id] === request else { return }
        pendingTaps[id] = nil
        switch result {
        case .permissionChanged:
            checkPermission()
        case .finished(let tap):
            if allGroups[id]?.processObjects == request.processes, stillWants(request, for: id) {
                install(tap, for: id, processes: request.processes)
            }
            reconcileTap(id)
            endFailedProbe()
            updatePolling()
        }
    }

    /// The tooltip under a failed row: the status code, in the app's language (the English step name
    /// goes to the log only).
    nonisolated static func failureDetail(_ error: Error) -> String {
        let code = (error as? CoreAudioError)?.status ?? OSStatus(truncatingIfNeeded: (error as NSError).code)
        return String(localized: "Core Audio error \(String(code))")
    }

    /// Whether a finished request is still the tap the app needs: not a muting tap where capture must
    /// be proved again first, and not a probe (or its failure) where a processing tap is wanted now.
    private func stillWants(_ request: TapRequest, for id: String) -> Bool {
        let wantProcessing = settings[id] != nil && processingAllowed && !(permission == .unknown && pausedSince != nil)
        return request.monitorOnly != wantProcessing
    }

    private func install(_ result: Result<MixerTap, Error>, for id: String, processes: [AudioObjectID]) {
        switch result {
        case .success(let tap):
            taps[id] = tap
            heardTaps.remove(id)
            errors[id] = nil
            failedProcesses[id] = nil
        case .failure(let error):
            let appName = allGroups[id]?.name ?? id
            let device = outputDevice.readString(kAudioObjectPropertyName) ?? String(localized: "the current output")
            errors[id] = TapFailure(message: String(localized: "Couldn't adjust \(appName) on \(device)."),
                                    detail: Self.failureDetail(error))
            failedProcesses[id] = processes
            NSLog("EasyVolume: \(error)")
        }
    }

    var hasPendingTaps: Bool { !pendingTaps.isEmpty }
    func testTapParameters(for id: String) -> TapParameters? { taps[id]?.params }
    /// For tests: the parameters a queued tap request will be made with.
    func testPendingParameters(for id: String) -> TapParameters? { pendingTaps[id] != nil ? params[id] : nil }

    /// For tests: the kind of tap an app currently has.
    func tapKind(for id: String) -> String? {
        guard let tap = taps[id] else { return pendingTaps[id] != nil ? "pending" : nil }
        return tap.monitorOnly ? "monitor" : "processing"
    }

    func testTap(for id: String) -> MixerTap? { taps[id] }
    func testOutputDeviceChanged() { outputDeviceChanged() }

    func shutdown() {
        stopped = true
        flushSettings()
        listeners.removeAll()
        removeAllTaps()
        params.removeAll()
        pollTimer?.invalidate()
        meterTimer?.invalidate()
        debugTimer?.invalidate()
    }
}

/// Maps an audio-producing process (often a helper like "Discord Helper (Renderer)" or
/// "com.apple.WebKit.GPU") to the user-facing app that owns it.
enum AppIdentity {
    final class Owner {
        let id: String
        let name: String
        let pid: pid_t

        init(id: String, name: String, pid: pid_t) {
            self.id = id
            self.name = name
            self.pid = pid
        }

        @MainActor lazy var icon: NSImage? = {
            guard let source = NSRunningApplication(processIdentifier: pid)?.icon,
                  let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 40,
                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                  let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = context
            source.draw(in: NSRect(x: 0, y: 0, width: 40, height: 40))
            let icon = NSImage(size: NSSize(width: 20, height: 20))
            icon.addRepresentation(bitmap)
            return icon
        }()
    }

    private typealias ResponsibleFn = @convention(c) (pid_t) -> pid_t
    private static let responsiblePID: ResponsibleFn? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(sym, to: ResponsibleFn.self)
    }()

    private struct Key: Hashable {
        let pid: pid_t
        let bundle: String
        let object: AudioObjectID
        init(_ process: AudioProcess) {
            pid = process.pid
            bundle = process.bundleID
            object = process.object
        }
    }

    @MainActor private static var cache: [Key: Owner] = [:]

    @MainActor static func prune(_ processes: [AudioProcess]) {
        let live = Set(processes.lazy.map(Key.init))
        for key in cache.keys where !live.contains(key) { cache[key] = nil }
    }

    @MainActor static func resolve(_ process: AudioProcess) -> Owner {
        let key = Key(process)
        if let cached = cache[key] { return cached }
        let owner = lookup(pid: key.pid, processBundleID: key.bundle)
        cache[key] = owner
        return owner
    }

    @MainActor
    private static func lookup(pid: pid_t, processBundleID: String) -> Owner {
        func owner(_ app: NSRunningApplication) -> Owner? {
            guard let id = app.bundleIdentifier else { return nil }
            return Owner(id: id, name: app.localizedName ?? id, pid: app.processIdentifier)
        }

        // 1. The process that macOS holds responsible (e.g. Safari for its WebKit GPU process).
        if let responsible = responsiblePID?(pid), responsible > 0,
           let app = NSRunningApplication(processIdentifier: responsible),
           app.activationPolicy == .regular, let o = owner(app) {
            return o
        }
        // 2. The process itself, if it is a regular app.
        if let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular, let o = owner(app) {
            return o
        }
        // 3. A running app whose bundle ID prefixes the helper's (com.hnc.Discord.helper -> com.hnc.Discord).
        if !processBundleID.isEmpty {
            let match = NSWorkspace.shared.runningApplications
                .filter { app in
                    guard let id = app.bundleIdentifier else { return false }
                    return processBundleID.hasPrefix(id + ".") && app.activationPolicy == .regular
                }
                .max { ($0.bundleIdentifier?.count ?? 0) < ($1.bundleIdentifier?.count ?? 0) }
            if let match, let o = owner(match) { return o }
        }
        // 4. Fall back to whatever we know about the process.
        let app = NSRunningApplication(processIdentifier: pid)
        let id = processBundleID.isEmpty ? "pid.\(pid)" : processBundleID
        let name = app?.localizedName ?? processBundleID.split(separator: ".").last.map(String.init) ?? "PID \(pid)"
        return Owner(id: id, name: name, pid: pid)
    }
}
