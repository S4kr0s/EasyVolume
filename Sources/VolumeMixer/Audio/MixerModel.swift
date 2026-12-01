import AppKit
import CoreAudio
import Foundation
import Observation

struct AppSettings: Codable, Equatable {
    /// 0...2 (0% to 200%).
    var volume: Double = 1
    var limiterEnabled = false
    /// Limiter ceiling in dBFS.
    var limiterThresholdDB: Double = -12

    var isDefault: Bool { self == AppSettings() }
}

struct AudioApp: Identifiable, Equatable {
    let id: String              // bundle ID of the owning app (or of the process if unknown)
    let name: String
    let icon: NSImage?
    var processObjects: [AudioObjectID]
    var isPlaying: Bool

    static func == (a: AudioApp, b: AudioApp) -> Bool {
        a.id == b.id && a.name == b.name && a.processObjects == b.processObjects && a.isPlaying == b.isPlaying
    }
}

struct Meter: Equatable {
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
    case none
    /// The system prompt is showing.
    case requesting
    /// The prompt was dismissed without a choice.
    case askAgain
    case denied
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
    /// Core Audio listeners and the 1 s poll (off in tests, which drive `refresh()` themselves).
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

/// Moves a freshly made tap from the background queue back to the main actor.
private final class TapBox: @unchecked Sendable {
    let result: Result<MixerTap, Error>?
    /// The permission changed after the request was queued, so no tap was made.
    let permissionChanged: Bool
    init(_ result: Result<MixerTap, Error>?, permissionChanged: Bool = false) {
        self.result = result
        self.permissionChanged = permissionChanged
    }
}

/// A tap being created in the background. Cancelled before it starts (the app no longer wants
/// one, Discord switched off), it never creates a tap at all.
private final class TapRequest: @unchecked Sendable {
    /// The processes it taps; a request whose app's processes changed before it ran is cancelled.
    let processes: [AudioObjectID]
    /// A measuring-only tap; a request of the wrong kind by the time it runs is not used.
    let monitorOnly: Bool
    /// It replaces a tap that was hearing its playing app (a probe upgrading to a muting tap), so
    /// until it runs it stands in for that tap when pauses are detected.
    let replacesHeardTap: Bool
    init(_ processes: [AudioObjectID], monitorOnly: Bool, replacesHeardTap: Bool = false) {
        self.processes = processes; self.monitorOnly = monitorOnly; self.replacesHeardTap = replacesHeardTap
    }
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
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
        willSet { for (id, request) in pendingTaps where newValue[id] !== request { request.cancel() } }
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
            // "Is playing" has no system-wide notification, so poll it cheaply.
            pollTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.refresh()
                    self.pollPermission()
                }
            }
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
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let apps = self.allGroups.values.map { "\($0.id)\($0.isPlaying ? "*" : "")" }.sorted()
                print("apps:", apps.joined(separator: " "), "permission:", self.permission, "banner:", self.banner)
                for (id, p) in self.params where self.taps[id] != nil {
                    let m = p.takeMeters()
                    print(String(format: "tap %@ gain=%.2f peak=%.4f reduction=%.3f", id, p.gain, m.peak, m.reduction))
                }
                if !self.errors.isEmpty { print("errors:", self.errors.mapValues(\.detail)) }
                fflush(stdout)
            }
        }
    }

    // MARK: Settings

    func settings(for id: String) -> AppSettings { settings[id] ?? AppSettings() }

    func update(_ id: String, _ change: (inout AppSettings) -> Void) {
        var s = settings(for: id)
        change(&s)
        settings[id] = s.isDefault ? nil : s
        failedProcesses[id] = nil
        save()
        applyParameters(id)
        reconcileTap(id)
    }

    func reset(_ id: String) {
        update(id) { $0 = AppSettings() }
    }

    func setMonitored(_ on: Bool, for id: String) {
        guard monitored.contains(id) != on else { return }
        if on { monitored.insert(id) } else { monitored.remove(id) }
        if on { failedProcesses[id] = nil }   // switched on again: a failed tap is tried once more
        reconcileTap(id)
    }

    private func save() {
        if let data = try? JSONEncoder().encode(settings) {
            env.defaults.set(data, forKey: defaultsKey)
        }
    }

    // MARK: Meters

    private var panelShown = false

    func setMetering(_ on: Bool) {
        panelShown = on
        meterTimer?.invalidate()
        meterTimer = nil
        guard on else { meters = [:]; return }
        checkPermission()
        meterTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 20, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateMeters() }
        }
    }

    private func updateMeters() {
        var next: [String: Meter] = [:]
        for (id, p) in params where taps[id] != nil {
            let m = p.takeMeters()
            let previous = meters[id] ?? Meter()
            // Fast rise, slow fall, like a normal VU meter.
            next[id] = Meter(peak: max(m.peak, previous.peak * 0.8),
                             reduction: min(m.reduction, previous.reduction + (1 - previous.reduction) * 0.2))
        }
        if next != meters { meters = next }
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
        probing = true
        failedProcesses.removeAll()   // a retry tries the apps whose earlier tap failed, too
        for id in allGroups.keys { reconcileTap(id) }
    }

    /// "Try anyway" needs an app to test with: one adjusted or shown in Discord.
    var canTryAnyway: Bool { wantsTaps }

    /// Called from the 1 s poll: re-reads the permission every 2 s with the panel shown, every 5 s
    /// otherwise, but only while it matters (the panel is shown, taps exist, or something waits for a grant).
    func pollPermission() {
        guard panelShown || !taps.isEmpty || !pendingTaps.isEmpty || (permission != .granted && wantsTaps) else { return }
        let interval = panelShown ? Self.permissionIntervalShown : Self.permissionIntervalHidden
        if permission == .unknown || env.now().timeIntervalSince(lastPermissionCheck) >= interval {
            checkPermission()
        }
    }

    /// Re-reads the permission and acts on a change: a revocation tears every tap down at once
    /// (so no app stays muted), a grant (re)creates them.
    func checkPermission() {
        lastPermissionCheck = env.now()
        let status = env.permission.status()
        if status != permission {
            let wasAllowed = processingAllowed || monitorAllowed
            permission = status
            if status != .unknown { probing = false; inferredGrant = false }
            if wasAllowed && !(processingAllowed || monitorAllowed) { removeAllTaps() }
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
        if !inferredGrant {
            guard probing else { return }
            // Audio from before a pause proves nothing about now: capture may have been revoked since.
            guard taps.keys.contains(where: { allGroups[$0]?.isPlaying == true }) else { dropAudioFromBeforeThePause(); return }
            // Only a playing app's probe proves anything now; a paused app's unread audio is from before.
            var heard = false
            for (id, tap) in taps where tap.params.takeInputSignal() && allGroups[id]?.isPlaying == true { heard = true; heardTaps.insert(id) }
            if heard {
                inferredGrant = true
                pausedSince = nil
                failedProcesses.removeAll()
            }
            return
        }
        // With every tapped app paused nothing can show a revocation. After a while the grant is
        // proved again: the taps go back to non-muting probes until audio arrives.
        if !anyTapPlaying {
            if pausedSince == nil { pauseSeen(at: now) }
            let since = pausedSince ?? now
            if now.timeIntervalSince(since) >= Self.pauseLimit { proveGrantAgain() }
            return
        }
        // pausedSince stays set until a tap is heard again: capture may have been revoked during the
        // pause, and an app that resumed proves nothing before its tap hears audio.
        // Capture worked; if every playing app's processing tap now hears only silence, it stopped
        // working. One app playing digital silence while another is heard is not a revocation.
        var silent: [String] = [], anyHeard = false
        // Monitor-only taps count too: without capture they hear silence just the same.
        for (id, tap) in taps {
            // A paused app's unread audio is from before its pause and shows nothing about now.
            let heard = tap.params.takeInputSignal() && allGroups[id]?.isPlaying == true
            anyHeard = anyHeard || heard
            if heard { heardTaps.insert(id) } else { heardTaps.remove(id) }
            if allGroups[id]?.isPlaying == true, !heard { silent.append(id) } else { silentSince[id] = nil }
        }
        if anyHeard { silentSince.removeAll(); pausedSince = nil; return }
        for id in silent {
            let since = silentSince[id] ?? now
            silentSince[id] = since
            if now.timeIntervalSince(since) >= Self.silenceLimit {
                inferredGrant = false
                removeAllTaps()
                return
            }
        }
    }

    /// Whether an app is tapped and playing right now, so a revocation would show: an installed tap
    /// for the app's current processes (not one its replaced helper left), or a queued muting
    /// request that replaced such a tap after it heard audio (the app's probe just upgraded). A
    /// request for an app that had no tap or a silent one, or a queued meter, doesn't count.
    private var anyTapPlaying: Bool {
        taps.contains { id, tap in
            guard let app = allGroups[id], app.isPlaying else { return false }
            return tap.processObjects == app.processObjects
        }
            || pendingTaps.contains { !$0.value.monitorOnly && $0.value.replacesHeardTap && allGroups[$0.key]?.isPlaying == true }
    }

    /// Audio heard before every tapped app paused, still unread, proves nothing after they resume.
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

    /// "Try anyway" with no tap left (every tap failed, or the apps quit): back to the Try anyway
    /// banner instead of waiting forever.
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

    private func removeAllTaps() {
        taps.removeAll()
        heardTaps.removeAll()
        pendingTaps.removeAll()
        silentSince.removeAll()
    }

    // MARK: Discovery

    func refresh() {
        let ownPID = getpid()
        var groups: [String: AudioApp] = [:]
        var order: [String] = []

        for process in env.listProcesses() {
            guard process.pid > 0, process.pid != ownPID else { continue }
            let owner = AppIdentity.resolve(pid: process.pid, processBundleID: process.bundleID)

            if var app = groups[owner.id] {
                app.processObjects.append(process.object)
                app.isPlaying = app.isPlaying || process.isRunningOutput
                groups[owner.id] = app
            } else {
                groups[owner.id] = AudioApp(id: owner.id, name: owner.name, icon: owner.icon,
                                            processObjects: [process.object], isPlaying: process.isRunningOutput)
                order.append(owner.id)
            }
        }

        // Taps for apps that no longer have any audio processes are useless now.
        for id in taps.keys where groups[id] == nil {
            taps[id] = nil
        }
        // A request for an app that quit, or whose processes changed, before it ran never starts.
        for (id, request) in pendingTaps where groups[id]?.processObjects != request.processes {
            pendingTaps[id] = nil
        }

        let visible = order.compactMap { groups[$0] }
            .filter { $0.isPlaying || taps[$0.id] != nil || settings[$0.id] != nil }
            .sorted { ($0.isPlaying ? 0 : 1, $0.name.lowercased()) < ($1.isPlaying ? 0 : 1, $1.name.lowercased()) }

        allGroups = groups
        // Every tapped app paused, seen between two polls too: until a tap is heard again an
        // inferred grant authorizes no new muting tap (see reconcileTap).
        let tapped = Set(taps.keys).union(pendingTaps.keys)
        if permission == .unknown, !tapped.isEmpty {
            if inferredGrant, pausedSince == nil, !anyTapPlaying {
                pauseSeen(at: env.now(), reconcile: false)   // every app is reconciled below
            } else if !inferredGrant, !tapped.contains(where: { groups[$0]?.isPlaying == true }) {
                dropAudioFromBeforeThePause()   // a probe must hear audio after the pause
            }
        }
        // A probe whose app paused must hear audio after it resumes, even while another app plays.
        if permission == .unknown, !inferredGrant {
            for (id, p) in params where groups[id]?.isPlaying != true { _ = p.takeInputSignal() }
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

    private func parameters(for id: String) -> TapParameters {
        if let p = params[id] { return p }
        let p = TapParameters()
        params[id] = p
        return p
    }

    private func applyParameters(_ id: String) {
        let s = settings(for: id)
        let p = parameters(for: id)
        p.gain = Float(s.volume)
        p.limiterEnabled = s.limiterEnabled
        p.threshold = Float(pow(10, s.limiterThresholdDB / 20))
    }

    /// Creates, rebuilds or keeps the tap for an app. Apps at default settings are left
    /// completely untouched (no tap, no added latency). Once tapped, an app stays tapped
    /// until its processes change, so dragging a slider through 100% never glitches.
    /// Monitored apps at default settings get a measuring-only tap that leaves their audio alone.
    /// No tap exists without the Audio Capture permission: creating one before the prompt is
    /// answered would block, and a muting tap without permission could silence the app.
    private func reconcileTap(_ id: String) {
        guard let app = allGroups[id] else { return }
        let needsTap = settings[id] != nil || monitored.contains(id)
        // A new muting tap on an inferred grant needs a tapped app that is playing right now; with
        // every tapped app paused a revocation would go unseen, so capture is proved again first.
        // That includes rebuilding a muting tap whose processes changed, and the time after a pause
        // until a tap is heard again.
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
            let upgrade = tap.monitorOnly && wantProcessing
            // Only a lost permission turns a processing tap back into a monitor; an app returning to
            // default settings keeps its tap, so a drag through 100% never rebuilds it.
            let downgrade = !tap.monitorOnly && !processingAllowed
            let unneeded = tap.monitorOnly && !wantMonitor && !wantProcessing
            if !stale && !upgrade && !downgrade && !unneeded { return }
            // Only a tap that heard its app proves capture; a meter that never delivered audio doesn't.
            replacesHeardTap = !stale && app.isPlaying && heardTaps.contains(id)
            heardTaps.remove(id)
            taps[id] = nil
        }
        // Only a volume change asks: a meter alone (Discord, on joining a voice channel) never shows the prompt.
        if settings[id] != nil && permission == .notDetermined && !requestAttempted { requestPermission() }
        guard wantProcessing || wantMonitor else {
            forgetInferredGrantIfIdle()
            if pendingTaps[id] != nil {
                pendingTaps[id] = nil   // not wanted any more: a request that has not started never starts
                endFailedProbe()
            }
            return
        }
        // A queued request of the other kind (muting where only a meter is wanted now) never starts.
        if let pending = pendingTaps[id], pending.monitorOnly == wantProcessing { pendingTaps[id] = nil }
        guard failedProcesses[id] != app.processObjects, pendingTaps[id] == nil else { forgetInferredGrantIfIdle(); return }

        // Every tap gets its own parameters, so audio an older tap still delivers (one being torn
        // down, or a discarded request's) never counts as this tap hearing anything.
        params[id] = TapParameters()
        applyParameters(id)
        let processes = app.processObjects, device = outputDevice, p = parameters(for: id)
        let name = app.name, monitorOnly = !wantProcessing, makeTap = env.makeTap
        // A probe must hear audio itself: a flag the previous tap set (and nobody read) proves nothing.
        if monitorOnly, permission == .unknown, !inferredGrant { _ = p.takeInputSignal() }
        if permission == .granted {
            // The grant may have been revoked or reset since the last poll; a tap made on the main
            // thread then would block on a new prompt.
            guard env.permission.status() == .granted else { checkPermission(); return }
            install(Result { try makeTap(processes, device, p, name, monitorOnly) }, for: id, processes: processes)
        } else {
            // A muting tap on an unknown status relies on the inferred grant; a denial preflight
            // already reports ends it now, not at the next poll.
            if !monitorOnly { guard env.permission.status() == permission else { checkPermission(); return } }
            // Unknown status: macOS might still show a prompt, which blocks the creating thread.
            let request = TapRequest(processes, monitorOnly: monitorOnly, replacesHeardTap: replacesHeardTap)
            pendingTaps[id] = request
            let readStatus = env.permission.backgroundStatus(), queuedWith = permission
            env.tapQueue.async {
                // A tap relies on the status it was queued with; a denial (or a reset) reported since
                // stops it here, not only at the next poll. A probe too: it never taps after a denial.
                let changed = !request.isCancelled && readStatus() != queuedWith
                let box = request.isCancelled || changed ? TapBox(nil, permissionChanged: changed)
                    : TapBox(Result { try makeTap(processes, device, p, name, monitorOnly) })
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if box.permissionChanged {
                            if self.pendingTaps[id] === request { self.pendingTaps[id] = nil }
                            self.checkPermission()
                            return
                        }
                        // An older request's tap (for example for the previous output device) is dropped.
                        guard self.pendingTaps[id] === request, let result = box.result else { return }
                        self.pendingTaps[id] = nil
                        // The app quit or its processes changed meanwhile: this tap is for processes that are gone.
                        guard self.allGroups[id]?.processObjects == processes, self.stillWants(request, for: id) else {
                            self.reconcileTap(id)
                            self.endFailedProbe()   // the only app tried may be gone
                            return
                        }
                        self.install(result, for: id, processes: processes)
                        self.reconcileTap(id)
                        self.endFailedProbe()
                    }
                }
            }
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
        removeAllTaps()
        pollTimer?.invalidate()
        meterTimer?.invalidate()
    }
}

/// Maps an audio-producing process (often a helper like "Discord Helper (Renderer)" or
/// "com.apple.WebKit.GPU") to the user-facing app that owns it.
enum AppIdentity {
    struct Owner { let id: String; let name: String; let icon: NSImage? }

    private typealias ResponsibleFn = @convention(c) (pid_t) -> pid_t
    private static let responsiblePID: ResponsibleFn? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(sym, to: ResponsibleFn.self)
    }()

    @MainActor private static var cache: [pid_t: Owner] = [:]

    @MainActor
    static func resolve(pid: pid_t, processBundleID: String) -> Owner {
        if let cached = cache[pid] { return cached }
        let owner = lookup(pid: pid, processBundleID: processBundleID)
        cache[pid] = owner
        return owner
    }

    @MainActor
    private static func lookup(pid: pid_t, processBundleID: String) -> Owner {
        func owner(_ app: NSRunningApplication) -> Owner? {
            guard let id = app.bundleIdentifier else { return nil }
            return Owner(id: id, name: app.localizedName ?? id, icon: app.icon)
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
        return Owner(id: id, name: name, icon: app?.icon)
    }
}
