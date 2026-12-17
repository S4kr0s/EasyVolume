import Foundation
import Observation
import Synchronization

@MainActor @Observable final class DiscordFeature {
    static let enabledKey = "discordEnabled"
    typealias Prepare = @Sendable (_ wanted: @escaping @Sendable () -> Bool) -> CredentialStore?

    private(set) var controller: DiscordController?
    private(set) var isEnabled: Bool
    var isPreparing: Bool { rt.preparing }

    private let defaults: UserDefaults, prepare: Prepare?, oneAtATime = NSLock()
    private let makeController: @MainActor (CredentialStore?) -> DiscordController
    private struct Runtime { var wanted = WantedFlag(), preparing = false, panelShown = false }
    @ObservationIgnored private var rt = Runtime()

    init(defaults: UserDefaults = .standard, prepare: Prepare? = nil,
         makeController: @escaping @MainActor (CredentialStore?) -> DiscordController) {
        self.defaults = defaults; self.prepare = prepare; self.makeController = makeController
        if let saved = defaults.object(forKey: Self.enabledKey) as? Bool { isEnabled = saved }
        else { isEnabled = !(defaults.string(forKey: "discordClientID") ?? "").isEmpty; defaults.set(isEnabled, forKey: Self.enabledKey) }
        if isEnabled { start() }
    }

    func setPanelShown(_ shown: Bool) { rt.panelShown = shown; controller?.setPanelShown(shown) }

    private func start() {
        rt.wanted.set(true)
        guard let prepare else { finishPreparing(nil, for: rt.wanted); return }
        rt.preparing = true
        let run = rt.wanted, gate = oneAtATime
        // Blocking Keychain migration runs on GCD so it never starves Swift's cooperative pool.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            nonisolated(unsafe) let store = gate.withLock { prepare { run.value } }
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.finishPreparing(store, for: run) } }
        }
    }

    private func finishPreparing(_ prepared: CredentialStore?, for run: WantedFlag) {
        guard run === rt.wanted, isEnabled else { return }
        rt.preparing = false; controller = makeController(prepared); controller?.setPanelShown(rt.panelShown)
    }

    func setEnabled(_ on: Bool) {
        guard on != isEnabled else { return }
        isEnabled = on; defaults.set(on, forKey: Self.enabledKey)
        if on { start() } else { shutdown() }
    }

    func shutdown() { rt.wanted.set(false); rt.wanted = WantedFlag(); rt.preparing = false; controller?.shutdown(); controller = nil }
}

final class WantedFlag: Sendable {
    private let on = Atomic<Bool>(false)
    var value: Bool { on.load(ordering: .acquiring) }
    func set(_ value: Bool) { on.store(value, ordering: .releasing) }
}
