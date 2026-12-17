import AppKit
import CoreAudio
import Foundation
import Observation
import Synchronization

struct AppSettings: Codable, Equatable {
    var volume: Double = 1, limiterEnabled = false, limiterThresholdDB: Double = -12
    var isDefault: Bool { self == AppSettings() }
}

struct AudioApp: Identifiable, Equatable {
    let owner: AppIdentity.Owner
    var id: String { owner.id }; var name: String { owner.name }
    var processObjects: [AudioObjectID]; var isPlaying: Bool
    static func == (a: AudioApp, b: AudioApp) -> Bool { a.id == b.id && a.name == b.name && a.processObjects == b.processObjects && a.isPlaying == b.isPlaying }
}

@Observable final class Meter { var peak: Float = 0; var reduction: Float = 1 }
protocol MixerTap: AnyObject { var processObjects: [AudioObjectID] { get }; var monitorOnly: Bool { get }; var params: TapParameters { get } }
struct AudioProcess: Sendable { let object: AudioObjectID; let pid: pid_t; let isRunningOutput: Bool; let bundleID: String }
struct TapFailure: Equatable { let message, detail: String }
enum PermissionBanner: Equatable { case none, requesting, askAgain, denied, unknown(probing: Bool) }

struct MixerEnvironment {
    typealias TapFactory = @Sendable ([AudioObjectID], AudioObjectID, TapParameters, String, Bool) throws -> MixerTap
    var defaults: UserDefaults, permission: AudioCapturePermissionProvider, listProcesses: @MainActor () -> [AudioProcess]
    var makeTap: TapFactory, now: @MainActor () -> Date, observeSystem: Bool, tapQueue: DispatchQueue = .global(qos: .userInitiated)
    @MainActor static func live() -> MixerEnvironment {
        MixerEnvironment(defaults: .standard, permission: TCCAudioCapturePermission(), listProcesses: {
            AudioObjectID.processObjects().map {
                AudioProcess(object: $0, pid: $0.read(kAudioProcessPropertyPID, default: -1),
                             isRunningOutput: $0.read(kAudioProcessPropertyIsRunningOutput, default: UInt32(0)) != 0,
                             bundleID: $0.readString(kAudioProcessPropertyBundleID) ?? "")
            }
        }, makeTap: { try AppTap(processObjects: $0, outputDevice: $1, params: $2, name: $3, monitorOnly: $4) }, now: Date.init, observeSystem: true)
    }
}

private enum TapResult: @unchecked Sendable { case permissionChanged, finished(Result<MixerTap, Error>) }
private final class TapRequest: Sendable {
    let processes: [AudioObjectID], monitorOnly: Bool, replacesHeardTap: Bool, cancelled = Atomic<Bool>(false)
    init(_ p: [AudioObjectID], monitorOnly: Bool, replacesHeardTap: Bool) { processes = p; self.monitorOnly = monitorOnly; self.replacesHeardTap = replacesHeardTap }
}

@MainActor @Observable final class MixerModel {
    private(set) var apps: [AudioApp] = []
    private(set) var settings: [String: AppSettings] = [:]
    private(set) var errors: [String: TapFailure] = [:]
    private(set) var meters: [String: Meter] = [:]
    private(set) var permission: AudioCaptureStatus = .notDetermined
    private(set) var requestInFlight = false
    private(set) var requestAttempted = false
    private(set) var probing = false
    private(set) var inferredGrant = false
    private var monitored: Set<String> = []
    private var panelShown = false

    private let env: MixerEnvironment, defaultsKey = "appSettings"
    private struct Runtime {
        var allGroups: [String: AudioApp] = [:], taps: [String: MixerTap] = [:], params: [String: TapParameters] = [:]
        var failedProcesses: [String: [AudioObjectID]] = [:], silentSince: [String: Date] = [:], heardTaps: Set<String> = []
        var pausedSince: Date?, outputDevice = AudioObjectID.defaultOutputDevice(), listeners: [PropertyListener] = []
        var pollTimer: Timer?, meterTimer: Timer?, debugTimer: Timer?, saveTimer: Timer?
        var persisted: [String: AppSettings] = [:], stopped = false, lastPermissionCheck = Date.distantPast
        var pendingTaps: [String: TapRequest] = [:] {
            willSet { for (id, r) in pendingTaps where newValue[id] !== r { r.cancelled.store(true, ordering: .relaxed) } }
        }
    }
    @ObservationIgnored private var rt = Runtime()
    static let permissionIntervalShown: TimeInterval = 2, permissionIntervalHidden: TimeInterval = 5, silenceLimit: TimeInterval = 2, pauseLimit: TimeInterval = 30

    init(environment: MixerEnvironment? = nil) {
        env = environment ?? .live()
        if let data = env.defaults.data(forKey: defaultsKey), let saved = try? JSONDecoder().decode([String: AppSettings].self, from: data) {
            settings = saved; rt.persisted = saved
        }
        permission = env.permission.status(); rt.lastPermissionCheck = env.now()
        if env.observeSystem {
            rt.listeners = [
                PropertyListener(object: .system, selector: kAudioHardwarePropertyProcessObjectList) { [weak self] in MainActor.assumeIsolated { self?.refresh() } },
                PropertyListener(object: .system, selector: kAudioHardwarePropertyDefaultOutputDevice) { [weak self] in MainActor.assumeIsolated { self?.outputDeviceChanged() } },
            ]
        }
        refresh()
        if env.observeSystem { startDebugLogging() }
    }

    deinit { rt.pollTimer?.invalidate(); rt.meterTimer?.invalidate(); rt.debugTimer?.invalidate(); rt.saveTimer?.invalidate(); rt.listeners.removeAll() }

    private func startDebugLogging() {
        let v = ProcessInfo.processInfo.environment
        guard v["VM_DEBUG"] == "1" else { return }
        if let s = v["VM_DEBUG_GAIN"], let eq = s.lastIndex(of: "="), let g = Double(s[s.index(after: eq)...]) { update(String(s[..<eq])) { $0.volume = g } }
        if let id = v["VM_DEBUG_MONITOR"] { setMonitored(true, for: id) }
        for p in rt.params.values { p.meteringEnabled.store(true, ordering: .relaxed) }
        rt.debugTimer = repeating(every: 1) { m in
            print("apps:", m.rt.allGroups.values.map { "\($0.id)\($0.isPlaying ? "*" : "")" }.sorted().joined(separator: " "), "permission:", m.permission, "banner:", m.banner)
            for (id, t) in m.rt.taps { let lv = t.params.takeMeters(); print(String(format: "tap %@ gain=%.2f peak=%.4f reduction=%.3f", id, t.params.gain, lv.peak, lv.reduction)) }
            if !m.errors.isEmpty { print("errors:", m.errors.mapValues(\.detail)) }
            fflush(stdout)
        }
    }

    private func repeating(every s: TimeInterval, _ action: @escaping @MainActor (MixerModel) -> Void) -> Timer {
        Timer.scheduledTimer(withTimeInterval: s, repeats: true) { [weak self] t in
            MainActor.assumeIsolated { guard let self, !self.rt.stopped else { t.invalidate(); return }; action(self) }
        }
    }

    func settings(for id: String) -> AppSettings { settings[id] ?? AppSettings() }
    func reset(_ id: String) { update(id) { $0 = AppSettings() } }

    func update(_ id: String, _ change: (inout AppSettings) -> Void) {
        var s = settings(for: id); change(&s); let next = s.isDefault ? nil : s
        if settings[id] != next { settings[id] = next; scheduleSave() } else if rt.failedProcesses[id] == nil { return }
        rt.failedProcesses[id] = nil; applyParameters(id); reconcileTap(id); updatePolling()
    }

    func setMonitored(_ on: Bool, for id: String) {
        guard monitored.contains(id) != on else { return }
        if on { monitored.insert(id); rt.failedProcesses[id] = nil } else { monitored.remove(id) }
        reconcileTap(id); updatePolling()
    }

    private func scheduleSave() {
        let due = Date(timeIntervalSinceNow: 0.3)
        if let t = rt.saveTimer { t.fireDate = due }
        else { rt.saveTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in MainActor.assumeIsolated { self?.flushSettings() } } }
    }

    func flushSettings() {
        rt.saveTimer?.invalidate(); rt.saveTimer = nil
        guard settings != rt.persisted, let data = try? JSONEncoder().encode(settings) else { return }
        env.defaults.set(data, forKey: defaultsKey); rt.persisted = settings
    }

    func setMetering(_ on: Bool) {
        panelShown = on
        for p in rt.params.values { _ = p.takeMeters(); p.meteringEnabled.store(on || rt.debugTimer != nil, ordering: .relaxed) }
        rt.meterTimer?.invalidate(); rt.meterTimer = nil
        guard on else {
            for id in Array(rt.taps.keys) where settings[id] == nil && !monitored.contains(id) { discardTap(id) }
            forgetInferredGrantIfIdle(); endFailedProbe(); meters.removeAll(); flushSettings(); updatePolling(); return
        }
        refresh(); checkPermission()
        rt.meterTimer = repeating(every: 1.0 / 20) { m in
            for id in Array(m.meters.keys) where m.rt.taps[id] == nil { m.meters[id] = nil }
            for (id, tap) in m.rt.taps {
                let lv = tap.params.takeMeters(), meter = m.meters[id] ?? { let v = Meter(); m.meters[id] = v; return v }()
                let peak = max(lv.peak, meter.peak * 0.8), red = min(lv.reduction, meter.reduction + (1 - meter.reduction) * 0.2)
                meter.peak = peak < 0.00001 ? 0 : peak; meter.reduction = red > 0.99999 ? 1 : red
            }
        }
    }

    var pollInterval: TimeInterval? {
        if rt.stopped { return nil }
        if panelShown || !rt.pendingTaps.isEmpty || (permission == .unknown && !rt.taps.isEmpty) { return 1 }
        return !rt.taps.isEmpty || (permission != .granted && wantsTaps) ? Self.permissionIntervalHidden : nil
    }

    private func updatePolling() {
        guard env.observeSystem, rt.pollTimer?.timeInterval != pollInterval else { return }
        rt.pollTimer?.invalidate()
        rt.pollTimer = pollInterval.map { s in repeating(every: s) { if s == 1 { $0.refresh() }; $0.pollPermission() } }
    }

    var banner: PermissionBanner {
        switch permission {
        case .granted: .none; case .denied: .denied
        case .notDetermined: requestInFlight ? .requesting : (requestAttempted ? .askAgain : .none)
        case .unknown: inferredGrant ? .none : .unknown(probing: probing)
        }
    }

    private var processingAllowed: Bool { permission == .granted || (permission == .unknown && inferredGrant) }
    private var monitorAllowed: Bool { processingAllowed || (permission == .unknown && probing) }
    private var wantsTaps: Bool { rt.allGroups.keys.contains { settings[$0] != nil || monitored.contains($0) } }
    var canTryAnyway: Bool { wantsTaps }

    func requestPermission() {
        guard permission == .notDetermined, !requestInFlight else { return }
        requestInFlight = true; requestAttempted = true
        env.permission.request { [weak self] in guard let self else { return }; self.requestInFlight = false; self.checkPermission() }
    }

    func tryAnyway() {
        guard permission == .unknown, !inferredGrant, canTryAnyway else { return }
        defer { updatePolling() }; probing = true; rt.failedProcesses.removeAll()
        for id in rt.allGroups.keys { reconcileTap(id) }
    }

    func pollPermission() {
        guard pollInterval != nil else { return }
        let interval = panelShown ? Self.permissionIntervalShown : Self.permissionIntervalHidden
        if permission == .unknown || env.now().timeIntervalSince(rt.lastPermissionCheck) >= interval { checkPermission(onlyChanges: true) }
    }

    func checkPermission(onlyChanges: Bool = false) {
        guard !rt.stopped else { return }
        defer { updatePolling() }; rt.lastPermissionCheck = env.now()
        let status = env.permission.status()
        if onlyChanges && status == permission && status != .unknown { return }
        if status != permission {
            let wasAllowed = monitorAllowed; permission = status
            for p in rt.params.values { p.detectSignal.store(status == .unknown, ordering: .relaxed) }
            if status != .unknown { probing = false; inferredGrant = false; rt.pausedSince = nil }
            if wasAllowed && !monitorAllowed { removeAllTaps() }
            if status == .granted { rt.pendingTaps.removeAll(); rt.failedProcesses.removeAll() }
        }
        if permission == .unknown { checkInferredGrant() }
        for id in rt.allGroups.keys { reconcileTap(id) }
    }

    private func checkInferredGrant() {
        let now = env.now()
        guard probing || inferredGrant else { return }
        if !anyTapPlaying {
            if !inferredGrant { for p in rt.params.values { _ = p.takeInputSignal() }; return }
            if rt.pausedSince == nil { pauseSeen(at: now) }
            if let since = rt.pausedSince, now.timeIntervalSince(since) >= Self.pauseLimit { proveGrantAgain() }
            return
        }
        rt.heardTaps.removeAll(keepingCapacity: true)
        for (id, tap) in rt.taps where tap.params.takeInputSignal() && rt.allGroups[id]?.isPlaying == true { rt.heardTaps.insert(id) }
        if !rt.heardTaps.isEmpty {
            if !inferredGrant { rt.failedProcesses.removeAll() }
            inferredGrant = true; rt.silentSince.removeAll(); rt.pausedSince = nil; return
        }
        guard inferredGrant else { return }
        for id in rt.taps.keys {
            guard rt.allGroups[id]?.isPlaying == true else { rt.silentSince[id] = nil; continue }
            let since = rt.silentSince[id] ?? now; rt.silentSince[id] = since
            if now.timeIntervalSince(since) >= Self.silenceLimit { inferredGrant = false; removeAllTaps(); return }
        }
    }

    private var anyTapPlaying: Bool {
        rt.taps.contains { id, tap in rt.allGroups[id].map { $0.isPlaying && tap.processObjects == $0.processObjects } == true }
            || rt.pendingTaps.contains { !$0.value.monitorOnly && $0.value.replacesHeardTap && rt.allGroups[$0.key]?.isPlaying == true }
    }

    private func pauseSeen(at now: Date, reconcile: Bool = true) {
        rt.pausedSince = now; rt.heardTaps.removeAll(); for p in rt.params.values { _ = p.takeInputSignal() }
        let muting = rt.pendingTaps.filter { !$0.value.monitorOnly }.map(\.key)
        for id in muting { rt.pendingTaps[id] = nil }
        if reconcile { for id in muting { reconcileTap(id) } }
    }

    private func proveGrantAgain() { inferredGrant = false; rt.pendingTaps.removeAll(); probing = true; rt.pausedSince = nil; rt.silentSince.removeAll() }
    private func endFailedProbe() { if probing && !inferredGrant && rt.taps.isEmpty && rt.pendingTaps.isEmpty { probing = false } }
    private func forgetInferredGrantIfIdle() {
        guard permission == .unknown, inferredGrant, rt.taps.isEmpty, rt.pendingTaps.isEmpty else { return }
        inferredGrant = false; probing = false; rt.silentSince.removeAll(); rt.pausedSince = nil
    }
    private func discardTap(_ id: String) {
        rt.taps[id] = nil; rt.params[id] = nil; rt.heardTaps.remove(id); rt.silentSince[id] = nil; rt.failedProcesses[id] = nil; errors[id] = nil
    }
    private func removeAllTaps() { rt.taps.removeAll(); rt.params.removeAll(); rt.heardTaps.removeAll(); rt.pendingTaps.removeAll(); rt.silentSince.removeAll() }

    func refresh() {
        guard !rt.stopped else { return }
        defer { updatePolling() }
        let ownPID = getpid(), processes = env.listProcesses(); AppIdentity.prune(processes)
        var groups: [String: AudioApp] = [:]
        for p in processes where p.pid > 0 && p.pid != ownPID {
            let owner = AppIdentity.resolve(p)
            if var app = groups[owner.id] { app.processObjects.append(p.object); app.isPlaying = app.isPlaying || p.isRunningOutput; groups[owner.id] = app }
            else { groups[owner.id] = AudioApp(owner: owner, processObjects: [p.object], isPlaying: p.isRunningOutput) }
        }
        for (id, req) in rt.pendingTaps where groups[id]?.processObjects != req.processes { rt.pendingTaps[id] = nil }
        for id in Array(rt.params.keys) where groups[id] == nil { discardTap(id) }
        let visible = groups.values.filter { $0.isPlaying || rt.taps[$0.id] != nil || settings[$0.id] != nil }
            .sorted { ($0.isPlaying ? 0 : 1, $0.name.lowercased(), $0.id) < ($1.isPlaying ? 0 : 1, $1.name.lowercased(), $1.id) }
        rt.allGroups = groups
        if permission == .unknown {
            if inferredGrant, rt.pausedSince == nil, !anyTapPlaying, !rt.taps.isEmpty || !rt.pendingTaps.isEmpty { pauseSeen(at: env.now(), reconcile: false) }
            else if !inferredGrant { for (id, p) in rt.params where groups[id]?.isPlaying != true { _ = p.takeInputSignal() } }
        }
        if visible != apps { apps = visible }
        for id in groups.keys { reconcileTap(id) }
        forgetInferredGrantIfIdle(); endFailedProbe()
    }

    private func outputDeviceChanged() {
        rt.outputDevice = AudioObjectID.defaultOutputDevice()
        if permission == .unknown, inferredGrant { proveGrantAgain() }
        removeAllTaps(); rt.failedProcesses.removeAll(); refresh()
    }

    private func applyParameters(_ id: String) {
        guard let p = rt.params[id] else { return }
        let s = settings(for: id); p.gain = Float(s.volume); p.limiterEnabled = s.limiterEnabled; p.threshold = Float(pow(10, s.limiterThresholdDB / 20))
    }

    private func reconcileTap(_ id: String) {
        guard let app = rt.allGroups[id] else { return }
        let needsTap = settings[id] != nil || monitored.contains(id)
        guard needsTap || rt.taps[id] != nil || rt.pendingTaps[id] != nil else { return }
        let keepsMuting = rt.taps[id].map { !$0.monitorOnly && $0.processObjects == app.processObjects } ?? false
        if settings[id] != nil, !keepsMuting, rt.pendingTaps[id]?.monitorOnly != false,
           permission == .unknown, inferredGrant, rt.pausedSince != nil || !anyTapPlaying {
            proveGrantAgain(); for other in rt.allGroups.keys where other != id { reconcileTap(other) }
        }
        let wantProcessing = settings[id] != nil && processingAllowed, wantMonitor = !wantProcessing && needsTap && monitorAllowed
        var replacesHeardTap = false
        if let tap = rt.taps[id] {
            let stale = tap.processObjects != app.processObjects
            if !stale && (tap.monitorOnly ? wantMonitor : processingAllowed) { return }
            replacesHeardTap = !stale && app.isPlaying && rt.heardTaps.contains(id); rt.heardTaps.remove(id); rt.taps[id] = nil
        }
        if settings[id] != nil && permission == .notDetermined && !requestAttempted { requestPermission() }
        guard wantProcessing || wantMonitor else { rt.pendingTaps[id] = nil; rt.params[id] = nil; forgetInferredGrantIfIdle(); endFailedProbe(); return }
        if let pending = rt.pendingTaps[id], pending.monitorOnly == wantProcessing { rt.pendingTaps[id] = nil }
        guard rt.failedProcesses[id] != app.processObjects, rt.pendingTaps[id] == nil else { forgetInferredGrantIfIdle(); return }

        let p = TapParameters()
        p.meteringEnabled.store(panelShown || rt.debugTimer != nil, ordering: .relaxed); p.detectSignal.store(permission == .unknown, ordering: .relaxed)
        rt.params[id] = p; applyParameters(id)
        let processes = app.processObjects, device = rt.outputDevice, name = app.name, monitorOnly = !wantProcessing, makeTap = env.makeTap
        if permission == .granted || !monitorOnly { guard env.permission.status() == permission else { checkPermission(); return } }
        let create = { Result { try makeTap(processes, device, p, name, monitorOnly) } }
        if permission == .granted { install(create(), for: id, processes: processes); return }

        let request = TapRequest(processes, monitorOnly: monitorOnly, replacesHeardTap: replacesHeardTap)
        rt.pendingTaps[id] = request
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
        guard !rt.stopped, rt.pendingTaps[id] === request else { return }
        rt.pendingTaps[id] = nil
        switch result {
        case .permissionChanged: checkPermission()
        case .finished(let tap):
            let wantProc = settings[id] != nil && processingAllowed && !(permission == .unknown && rt.pausedSince != nil)
            if rt.allGroups[id]?.processObjects == request.processes, request.monitorOnly != wantProc { install(tap, for: id, processes: request.processes) }
            reconcileTap(id); endFailedProbe(); updatePolling()
        }
    }

    nonisolated static func failureDetail(_ error: Error) -> String {
        String(localized: "Core Audio error \(String((error as? CoreAudioError)?.status ?? OSStatus(truncatingIfNeeded: (error as NSError).code)))")
    }

    private func install(_ result: Result<MixerTap, Error>, for id: String, processes: [AudioObjectID]) {
        switch result {
        case .success(let tap): rt.taps[id] = tap; rt.heardTaps.remove(id); errors[id] = nil; rt.failedProcesses[id] = nil
        case .failure(let error):
            let appName = rt.allGroups[id]?.name ?? id, device = rt.outputDevice.readString(kAudioObjectPropertyName) ?? String(localized: "the current output")
            errors[id] = TapFailure(message: String(localized: "Couldn't adjust \(appName) on \(device)."), detail: Self.failureDetail(error))
            rt.failedProcesses[id] = processes; NSLog("EasyVolume: \(error)")
        }
    }

    var hasPendingTaps: Bool { !rt.pendingTaps.isEmpty }
    func testTapParameters(for id: String) -> TapParameters? { rt.taps[id]?.params }
    func testPendingParameters(for id: String) -> TapParameters? { rt.pendingTaps[id] != nil ? rt.params[id] : nil }
    func tapKind(for id: String) -> String? { rt.taps[id].map { $0.monitorOnly ? "monitor" : "processing" } ?? (rt.pendingTaps[id] != nil ? "pending" : nil) }
    func testTap(for id: String) -> MixerTap? { rt.taps[id] }
    func testOutputDeviceChanged() { outputDeviceChanged() }
    func shutdown() {
        rt.stopped = true; flushSettings(); rt.listeners.removeAll(); removeAllTaps()
        rt.pollTimer?.invalidate(); rt.pollTimer = nil; rt.meterTimer?.invalidate(); rt.meterTimer = nil; rt.debugTimer?.invalidate(); rt.debugTimer = nil
    }
}

enum AppIdentity {
    final class Owner {
        let id, name: String; let pid: pid_t
        init(id: String, name: String, pid: pid_t) { self.id = id; self.name = name; self.pid = pid }
        @MainActor lazy var icon: NSImage? = {
            guard let src = NSRunningApplication(processIdentifier: pid)?.icon,
                  let bmp = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 40, bitsPerSample: 8, samplesPerPixel: 4,
                                             hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                  let ctx = NSGraphicsContext(bitmapImageRep: bmp) else { return nil }
            NSGraphicsContext.saveGraphicsState(); defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = ctx; src.draw(in: NSRect(x: 0, y: 0, width: 40, height: 40))
            let icon = NSImage(size: NSSize(width: 20, height: 20)); icon.addRepresentation(bmp); return icon
        }()
    }

    private typealias ResponsibleFn = @convention(c) (pid_t) -> pid_t
    private static let responsiblePID: ResponsibleFn? = dlsym(UnsafeMutableRawPointer(bitPattern: -2),
        "responsibility_get_pid_responsible_for_pid").map { unsafeBitCast($0, to: ResponsibleFn.self) }
    private struct Key: Hashable { let pid: pid_t; let bundle: String; let object: AudioObjectID }
    @MainActor private static var cache: [Key: Owner] = [:]

    @MainActor static func prune(_ processes: [AudioProcess]) {
        let live = Set(processes.lazy.map { Key(pid: $0.pid, bundle: $0.bundleID, object: $0.object) })
        for k in Array(cache.keys) where !live.contains(k) { cache[k] = nil }
    }

    @MainActor static func resolve(_ p: AudioProcess) -> Owner {
        let key = Key(pid: p.pid, bundle: p.bundleID, object: p.object)
        if let cached = cache[key] { return cached }
        let owner = lookup(pid: p.pid, bundle: p.bundleID); cache[key] = owner; return owner
    }

    @MainActor private static func lookup(pid: pid_t, bundle: String) -> Owner {
        func regular(_ app: NSRunningApplication?) -> Owner? {
            guard let app, app.activationPolicy == .regular, let id = app.bundleIdentifier else { return nil }
            return Owner(id: id, name: app.localizedName ?? id, pid: app.processIdentifier)
        }
        if let r = responsiblePID?(pid), r > 0, let o = regular(NSRunningApplication(processIdentifier: r)) { return o }
        if let o = regular(NSRunningApplication(processIdentifier: pid)) { return o }
        if !bundle.isEmpty, let m = NSWorkspace.shared.runningApplications
            .filter({ $0.activationPolicy == .regular && $0.bundleIdentifier.map { bundle.hasPrefix($0 + ".") } == true })
            .max(by: { ($0.bundleIdentifier?.count ?? 0) < ($1.bundleIdentifier?.count ?? 0) }), let o = regular(m) { return o }
        let id = bundle.isEmpty ? "pid.\(pid)" : bundle
        return Owner(id: id, name: NSRunningApplication(processIdentifier: pid)?.localizedName ?? bundle.split(separator: ".").last.map(String.init) ?? "PID \(pid)", pid: pid)
    }
}
