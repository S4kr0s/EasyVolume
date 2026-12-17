import Foundation
import Observation
import Synchronization

/// The opt-in Discord voice-channel display (Settings → Advanced). While it is off, no
/// `DiscordController` exists: no IPC socket, no reconnect timer, no network, no Keychain access.
@MainActor
@Observable
final class DiscordFeature {
    static let enabledKey = "discordEnabled"

    private(set) var controller: DiscordController?
    private(set) var isEnabled: Bool

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let prepare: Prepare?
    /// Read by `prepare` before each Keychain access, so switching off stops the migration.
    /// Replaced at each switch-off, so a preparation still running from before is never used.
    @ObservationIgnored private var wanted = WantedFlag()
    /// One preparation at a time: one from before an off/on switch finishes (or stops) before the
    /// next one reads, so its late Keychain write can't follow the new reads or a Forget.
    @ObservationIgnored private let oneAtATime = NSLock()
    @ObservationIgnored private let makeController: @MainActor (CredentialStore?) -> DiscordController
    @ObservationIgnored private var preparing = false
    @ObservationIgnored private var panelShown = false

    func setPanelShown(_ shown: Bool) {
        panelShown = shown
        controller?.setPanelShown(shown)
    }

    typealias Prepare = @Sendable (_ wanted: @escaping @Sendable () -> Bool) -> CredentialStore?

    init(defaults: UserDefaults = .standard, prepare: Prepare? = nil,
         makeController: @escaping @MainActor (CredentialStore?) -> DiscordController) {
        self.defaults = defaults
        self.prepare = prepare
        self.makeController = makeController
        if let saved = defaults.object(forKey: Self.enabledKey) as? Bool {
            isEnabled = saved
        } else {
            // Upgrading from a version where Discord was always on: keep an existing setup working.
            isEnabled = !(defaults.string(forKey: "discordClientID") ?? "").isEmpty
            defaults.set(isEnabled, forKey: Self.enabledKey)
        }
        if isEnabled { start() }
    }

    /// True while `prepare` runs; the controller appears when it finishes.
    var isPreparing: Bool { preparing }

    private func start() {
        wanted.set(true)
        guard let prepare else { finishPreparing(nil, for: wanted); return }
        preparing = true
        let wanted = self.wanted, oneAtATime = self.oneAtATime
        Task.detached(priority: .utility) { [weak self] in
            let store = oneAtATime.withLock { prepare { wanted.value } }
            await self?.finishPreparing(store, for: wanted)
        }
    }

    private func finishPreparing(_ prepared: CredentialStore?, for run: WantedFlag) {
        guard run === wanted else { return }   // from before a switch-off: the items may have changed
        preparing = false
        controller = makeController(prepared)
        controller?.setPanelShown(panelShown)
    }

    func setEnabled(_ on: Bool) {
        guard on != isEnabled else { return }
        isEnabled = on
        defaults.set(on, forKey: Self.enabledKey)
        if on { start() } else { shutdown() }
    }

    func shutdown() {
        wanted.set(false)
        wanted = WantedFlag()
        preparing = false
        controller?.shutdown()
        controller = nil
    }
}

/// A Bool shared with the preparing thread.
final class WantedFlag: Sendable {
    private let on = Atomic<Bool>(false)
    var value: Bool { on.load(ordering: .acquiring) }
    func set(_ value: Bool) { on.store(value, ordering: .releasing) }
}
