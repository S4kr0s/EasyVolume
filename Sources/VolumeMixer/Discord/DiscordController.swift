import AppKit
import Observation
import Security

struct DiscordUser: Identifiable, Equatable { let id: String; var name: String; var avatarURL: URL?; var volume: Double; var speaking = false }

@MainActor @Observable final class DiscordController {
    enum State: Equatable { case notConfigured, disconnected, discordNotRunning, connecting, waitingForApproval, connected, failed(String) }
    static let discordBundleID = "com.hnc.Discord", redirectURI = "http://localhost"
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private(set) var state: State = .disconnected
    private(set) var channelName: String?
    private(set) var users: [DiscordUser] = []
    var clientID: String { didSet { if clientID != oldValue { defaults.set(clientID, forKey: "discordClientID") } } }

    private let autoConnect: Bool, mixer: MixerModel, defaults: UserDefaults, store: CredentialStore, transport: Transport
    private struct Runtime {
        var ipc: DiscordIPC?, selfUserID: String?, channelID: String?
        var reconnectTimer: Timer?, launchObserver: NSObjectProtocol?, reloadWanted: WantedFlag?
        var panelShown = true, quietConnect = false, userDisconnected = false, generation = 0
        var requests: [UUID: Task<(Data, URLResponse), Error>] = [:]
    }
    @ObservationIgnored private var rt = Runtime()

    init(mixer: MixerModel, defaults: UserDefaults = .standard, store: CredentialStore,
         transport: @escaping Transport = { try await URLSession.shared.data(for: $0) }) {
        self.mixer = mixer; self.transport = transport; self.defaults = defaults; self.store = store
        clientID = defaults.string(forKey: "discordClientID") ?? ""
        autoConnect = defaults.object(forKey: "discordAutoConnect") as? Bool ?? true
        if defaults.object(forKey: "discordUsers") != nil { defaults.removeObject(forKey: "discordUsers") }
        if !isConfigured { state = .notConfigured }
        let timer = Timer(fire: .distantFuture, interval: 10, repeats: true) { [weak self] t in
            MainActor.assumeIsolated { guard let self else { t.invalidate(); return }; self.reconnectIfNeeded() }
        }
        rt.reconnectTimer = timer; RunLoop.main.add(timer, forMode: .common)
        rt.launchObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                if (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier == Self.discordBundleID { self?.reconnectIfNeeded() }
            }
        }
        reconnectIfNeeded()
    }

    deinit {
        rt.reconnectTimer?.invalidate(); if let obs = rt.launchObserver { NSWorkspace.shared.notificationCenter.removeObserver(obs) }; rt.ipc?.disconnect()
    }

    private var discordRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: Self.discordBundleID).isEmpty }
    private var needsReconnect: Bool {
        rt.reconnectTimer != nil && autoConnect && !rt.userDisconnected && rt.ipc == nil &&
            (state == .disconnected || state == .discordNotRunning) && isConfigured && store.get("refreshToken") != nil
    }
    private func reconnectIfNeeded() {
        guard needsReconnect else { return }
        if discordRunning { connect(quietly: true) } else { state = .discordNotRunning; rt.reconnectTimer?.fireDate = .distantFuture }
    }
    private func scheduleRetry() { rt.reconnectTimer?.fireDate = (rt.panelShown && needsReconnect && discordRunning) ? Date(timeIntervalSinceNow: 10) : .distantFuture }

    func setPanelShown(_ shown: Bool) { rt.panelShown = shown; mixer.setMonitored(shown && rt.channelID != nil, for: Self.discordBundleID); if shown { reconnectIfNeeded() }; scheduleRetry() }
    func shutdown() { rt.reconnectTimer?.invalidate(); rt.reconnectTimer = nil; if let obs = rt.launchObserver { NSWorkspace.shared.notificationCenter.removeObserver(obs) }; rt.launchObserver = nil; disconnect() }

    var hasReconnectTimer: Bool { rt.reconnectTimer?.isValid == true }; var isConnectionOpen: Bool { rt.ipc != nil }
    var isConfigured: Bool { !clientID.isEmpty && store.get("clientSecret") != nil }
    var hasStoredCredentials: Bool { !clientID.isEmpty || CredentialMigration.keys.contains { store.read($0) != .missing } }

    @discardableResult func saveCredentials(clientID: String, secret: String) -> Bool {
        let id = clientID.trimmingCharacters(in: .whitespacesAndNewlines), sec = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        disconnect()
        let saveFailed = String(localized: "Couldn't save the Discord credentials to the Keychain. The previous ones are still in use.")
        guard !id.isEmpty else { state = .failed(String(localized: "Enter the Client ID.")); return false }
        guard !sec.isEmpty || id == self.clientID else { state = .failed(String(localized: "Enter the client secret of the new Client ID.")); return false }
        let reauth = String(localized: "Couldn't save the Discord credentials to the Keychain. The previous ones are still in use: click Connect to authorize Discord again.")
        let prevA = store.read("accessToken"), prevR = store.read("refreshToken")
        func restore(_ k: String, _ p: CredentialRead) -> Bool { switch p { case .value(let v): store.set(v, for: k); case .missing: true; case .failed: false } }
        let accessGone = store.delete("accessToken")
        guard accessGone, store.delete("refreshToken") else { state = .failed(!accessGone || restore("accessToken", prevA) ? saveFailed : reauth); return false }
        if !sec.isEmpty && !store.set(sec, for: "clientSecret") {
            let a = restore("accessToken", prevA), r = restore("refreshToken", prevR)
            state = .failed(a && r ? saveFailed : reauth); return false
        }
        self.clientID = id; state = isConfigured ? .disconnected : .notConfigured; return true
    }

    func forgetCredentials() {
        disconnect()
        let a = store.delete("accessToken"), r = store.delete("refreshToken")
        guard a && r, store.delete("clientSecret") else {
            state = .failed(String(localized: "Couldn't remove the Discord credentials from the Keychain. Try again, or delete the “de.sakros.EasyVolume.discord” items in Keychain Access.")); return
        }
        clientID = ""; state = .notConfigured
    }

    func connect(quietly: Bool = false) {
        guard isConfigured else { state = .notConfigured; return }
        disconnect(); rt.userDisconnected = false; defer { scheduleRetry() }; rt.quietConnect = quietly; state = .connecting
        let ipc = DiscordIPC(); attach(ipc)
        ipc.onClose = { [weak self, weak ipc] reason in guard let self, self.rt.ipc === ipc else { return }; self.connectionClosed(reason) }
        do { try ipc.connect(clientID: clientID) } catch { rt.ipc = nil; state = .discordNotRunning }
    }

    private func attach(_ ipc: DiscordIPC) {
        rt.ipc = ipc
        ipc.onEvent = { [weak self, weak ipc] evt, data in guard let self, let ipc, self.rt.ipc === ipc else { return }; self.handleEvent(evt, data) }
    }

    private func connectionClosed(_ reason: String) {
        let wasConnected = state == .connected; disconnect(); state = wasConnected ? .disconnected : .failed(reason); scheduleRetry()
    }

    func userDisconnect() { disconnect(); rt.userDisconnected = true }

    func disconnect() {
        rt.reconnectTimer?.fireDate = .distantFuture; rt.generation += 1; rt.reloadWanted?.set(false); rt.reloadWanted = nil
        for req in rt.requests.values { req.cancel() }; rt.requests.removeAll()
        clearChannel(); rt.ipc?.onClose = nil; rt.ipc?.disconnect(); rt.ipc = nil
        if state != .notConfigured { state = .disconnected }
    }

    private func handleEvent(_ evt: String, _ data: DiscordIPC.JSON) {
        switch evt {
        case "READY": let s = rt.generation; Task { await authenticate(session: s) }
        case "VOICE_CHANNEL_SELECT": let s = rt.generation; Task { await loadSelectedChannel(session: s) }
        case "VOICE_STATE_CREATE", "VOICE_STATE_UPDATE": upsert(voiceState: data)
        case "VOICE_STATE_DELETE": if let id = (data["user"] as? DiscordIPC.JSON)?["id"] as? String { users.removeAll { $0.id == id } }
        case "SPEAKING_START", "SPEAKING_STOP":
            if let id = data["user_id"] as? String, let i = users.firstIndex(where: { $0.id == id }) { users[i].speaking = evt == "SPEAKING_START" }
        default: break
        }
    }

    private func authenticate(session: Int) async {
        guard rt.generation == session else { return }
        let wanted = WantedFlag(); wanted.set(true); rt.reloadWanted = wanted
        await store.reload(CredentialMigration.keys, while: { wanted.value })
        guard let ipc = rt.ipc, rt.generation == session else { return }
        do {
            var token = store.get("accessToken")
            if token == nil, store.get("refreshToken") != nil { token = try await refreshUnlessUnsaved(session: session) }
            var auth: DiscordIPC.JSON?
            if let token {
                auth = try? await ipc.send("AUTHENTICATE", args: ["access_token": token])
                if auth == nil, let refreshed = try await refreshUnlessUnsaved(session: session) { auth = try? await ipc.send("AUTHENTICATE", args: ["access_token": refreshed]) }
            }
            guard rt.generation == session else { return }
            if auth == nil, rt.quietConnect { disconnect(); return }
            if auth == nil {
                state = .waitingForApproval
                let res = try await ipc.send("AUTHORIZE", args: ["client_id": clientID, "scopes": ["rpc", "rpc.voice.read"]])
                guard let code = res["code"] as? String else { throw DiscordIPC.RPCError(message: String(localized: "Discord did not return an authorization code.")) }
                let fresh = try await exchange(["grant_type": "authorization_code", "code": code], session: session)
                auth = try await ipc.send("AUTHENTICATE", args: ["access_token": fresh])
            }
            guard rt.generation == session else { return }
            rt.selfUserID = (auth?["user"] as? DiscordIPC.JSON)?["id"] as? String; state = .connected
            ipc.subscribe("VOICE_CHANNEL_SELECT"); await loadSelectedChannel(session: session)
        } catch { authenticationFailed(error, session: session) }
    }

    private func authenticationFailed(_ error: Error, session: Int) {
        guard rt.generation == session else { return }
        var msg = (error as? DiscordIPC.RPCError)?.message ?? error.localizedDescription
        if msg.localizedCaseInsensitiveContains("scope") {
            msg += "\n\n" + String(localized: "Discord only allows this for the app's owner and its App Testers. Make sure the Discord app on this Mac is logged into the account that created the application, and add that account under App Testers in the Developer Portal (accept the invite if one is sent).")
        }
        state = .failed(msg); rt.ipc?.onClose = nil; rt.ipc?.disconnect(); rt.ipc = nil
    }

    private func refreshToken(session: Int? = nil) async throws -> String {
        let session = session ?? rt.generation
        guard rt.generation == session else { throw CancellationError() }
        guard let refresh = store.get("refreshToken") else { throw DiscordIPC.RPCError(message: String(localized: "No refresh token.")) }
        do { return try await exchange(["grant_type": "refresh_token", "refresh_token": refresh], session: session) }
        catch let r as TokenRejected where r.invalidGrant { if store.get("refreshToken") == refresh { store.delete("refreshToken") }; throw r }
    }

    private func refreshUnlessUnsaved(session: Int) async throws -> String? {
        do { return try await refreshToken(session: session) } catch let e as KeychainSaveFailed { throw e } catch { return nil }
    }

    struct TokenRejected: LocalizedError { let message: String; let invalidGrant: Bool; var errorDescription: String? { message } }
    struct KeychainSaveFailed: LocalizedError { var errorDescription: String? { String(localized: "Couldn't save the Discord authorization to the Keychain. Try connecting again.") } }

    private func exchange(_ fields: [String: String], session: Int? = nil) async throws -> String {
        let started = session ?? rt.generation
        guard rt.generation == started else { throw CancellationError() }
        guard let secret = store.get("clientSecret") else { throw DiscordIPC.RPCError(message: String(localized: "Client secret missing.")) }
        var form = fields; form["client_id"] = clientID; form["client_secret"] = secret; form["redirect_uri"] = Self.redirectURI
        guard let url = URL(string: "https://discord.com/api/oauth2/token") else { throw URLError(.badURL) }
        var req = URLRequest(url: url); req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.alphanumerics; allowed.insert(charactersIn: "-._~")
        req.httpBody = form.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.value)" }.joined(separator: "&").data(using: .utf8)

        let data: Data, response: URLResponse
        do {
            let transport = transport, id = UUID(), task = Task { try Task.checkCancellation(); return try await transport(req) }
            rt.requests[id] = task; defer { rt.requests[id] = nil }
            (data, response) = try await task.value
        } catch { if rt.generation != started { throw CancellationError() }; throw error }
        guard rt.generation == started else { throw CancellationError() }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:], status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200, let access = json["access_token"] as? String else {
            let detail = Self.tokenErrorDetail(json: json, status: status)
            throw TokenRejected(message: String(localized: "Token exchange failed: \(detail). Check the client secret and that \(Self.redirectURI) is listed under OAuth2 → Redirects."),
                                invalidGrant: json["error"] as? String == "invalid_grant")
        }
        let accessSaved = store.set(access, for: "accessToken"), refreshSaved = (json["refresh_token"] as? String).map { store.set($0, for: "refreshToken") } ?? true
        guard accessSaved && refreshSaved else { store.delete("accessToken"); if !refreshSaved { store.delete("refreshToken") }; throw KeychainSaveFailed() }
        return access
    }

    nonisolated static func tokenErrorDetail(json: [String: Any], status: Int) -> String {
        json["error_description"] as? String ?? json["error"] as? String ?? String(localized: "HTTP status \(String(status))")
    }

    private static let channelEvents = ["VOICE_STATE_CREATE", "VOICE_STATE_UPDATE", "VOICE_STATE_DELETE", "SPEAKING_START", "SPEAKING_STOP"]

    private func loadSelectedChannel(session: Int) async {
        guard let ipc = rt.ipc, rt.generation == session else { return }
        applySelectedChannel((try? await ipc.send("GET_SELECTED_VOICE_CHANNEL")) ?? [:], session: session)
    }

    private func applySelectedChannel(_ data: DiscordIPC.JSON, session: Int) {
        guard rt.generation == session, let ipc = rt.ipc else { return }
        let newID = data["id"] as? String
        if newID != rt.channelID {
            clearChannel(); rt.channelID = newID
            if let newID { for evt in Self.channelEvents { ipc.subscribe(evt, args: ["channel_id": newID]) } }
        }
        channelName = data["name"] as? String
        for s in data["voice_states"] as? [DiscordIPC.JSON] ?? [] { upsert(voiceState: s) }
        mixer.setMonitored(rt.panelShown && rt.channelID != nil, for: Self.discordBundleID)
    }

    private func clearChannel() {
        if let id = rt.channelID, let ipc = rt.ipc { for evt in Self.channelEvents { ipc.unsubscribe(evt, args: ["channel_id": id]) } }
        rt.channelID = nil; channelName = nil; users = []; mixer.setMonitored(false, for: Self.discordBundleID)
    }

    private func upsert(voiceState data: DiscordIPC.JSON) {
        guard let user = data["user"] as? DiscordIPC.JSON, let id = user["id"] as? String, id != rt.selfUserID else { return }
        let name = (data["nick"] as? String) ?? (user["global_name"] as? String) ?? (user["username"] as? String) ?? id
        let avatar = (user["avatar"] as? String).flatMap { URL(string: "https://cdn.discordapp.com/avatars/\(id)/\($0).png?size=64") }
        var entry = DiscordUser(id: id, name: name, avatarURL: avatar, volume: (data["volume"] as? NSNumber)?.doubleValue ?? 100)
        if let i = users.firstIndex(where: { $0.id == id }) { entry.speaking = users[i].speaking; users[i] = entry }
        else { users.append(entry); users.sort { $0.name.lowercased() < $1.name.lowercased() } }
    }

    func connectionClosedForTesting(_ r: String) { connectionClosed(r) }
    func authenticationFailedForTesting(_ e: Error, session: Int) { authenticationFailed(e, session: session) }
    func exchangeForTesting(_ f: [String: String]) async throws -> String { try await exchange(f) }
    func refreshForTesting(session: Int? = nil) async throws -> String { try await refreshToken(session: session ?? rt.generation) }
    var sessionForTesting: Int { rt.generation }; var ipcForTesting: DiscordIPC? { rt.ipc }
    func selectedChannelForTesting(_ d: DiscordIPC.JSON, session: Int) { applySelectedChannel(d, session: session) }
    func reconnectForTesting(quietly: Bool = false) { disconnect(); rt.quietConnect = quietly; attach(DiscordIPC()) }
    func authenticateForTesting() async { await authenticate(session: rt.generation) }
}

enum CredentialRead: Equatable { case value(String), missing, failed; var string: String? { if case .value(let v) = self { v } else { nil } } }

protocol CredentialStore {
    func get(_ key: String) -> String?; func read(_ key: String) -> CredentialRead
    @discardableResult func set(_ value: String, for key: String) -> Bool
    @discardableResult func delete(_ key: String) -> Bool
    @MainActor func reload(_ keys: [String], while wanted: @escaping @Sendable () -> Bool) async
}
extension CredentialStore {
    func read(_ key: String) -> CredentialRead { get(key).map(CredentialRead.value) ?? .missing }
    @MainActor func reload(_ keys: [String], while wanted: @escaping @Sendable () -> Bool) async {}
}

func readInBackground(_ store: CredentialStore, _ keys: [String], while wanted: @escaping @Sendable () -> Bool) async -> [CredentialRead?] {
    nonisolated(unsafe) let store = store
    return await withCheckedContinuation { done in
        DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: keys.map { wanted() ? store.read($0) : nil }) }
    }
}

enum CredentialMigration {
    static let keys = ["clientSecret", "accessToken", "refreshToken"]
    static let doneKey = "discordCredentialsMigrated", hiddenKey = "discordCredentialsHidden"

    static func migrate(from legacy: CredentialStore, to current: CredentialStore, defaults: UserDefaults? = nil) -> CredentialStore {
        migrate(from: legacy, to: current, defaults: defaults, while: { true }) ?? current
    }

    static func migrate(from legacy: CredentialStore, to current: CredentialStore, defaults: UserDefaults?, while wanted: () -> Bool) -> CredentialStore? {
        guard let current = PreloadedStore(current, keys: keys, while: wanted) else { return nil }
        if defaults?.bool(forKey: doneKey) == true { return current }
        let hidden = Set(defaults?.stringArray(forKey: hiddenKey) ?? [])
        var complete = true, copies: [String: String] = [:], unreadable: Set<String> = [], ownSetup = true
        switch current.read("clientSecret") {
        case .missing: ownSetup = false
        case .failed: break
        case .value where keys.allSatisfy({ current.get($0) != nil }): break
        case .value(let secret):
            guard wanted() else { return nil }
            switch legacy.read("clientSecret") { case .value(let old): ownSetup = old != secret; case .missing: break; case .failed: complete = false }
        }
        for key in keys where !hidden.contains(key) {
            guard wanted() else { return nil }
            switch current.read(key) {
            case .value: continue
            case .failed: complete = false; unreadable.insert(key); continue
            case .missing: if ownSetup { continue }
            }
            guard wanted() else { return nil }
            let value: String
            switch legacy.read(key) { case .value(let v): value = v; case .missing: continue; case .failed: complete = false; continue }
            guard wanted() else { return nil }
            if !current.set(value, for: key) { complete = false; copies[key] = value }
        }
        guard complete else { return FallbackStore(current: current, legacyValues: copies, defaults: defaults, hidden: hidden, unreadable: unreadable, legacy: legacy) }
        finish(defaults); return current
    }

    static func finish(_ defaults: UserDefaults?) { defaults?.set(true, forKey: doneKey); defaults?.removeObject(forKey: hiddenKey) }
}

final class PreloadedStore: CredentialStore {
    private let store: CredentialStore; private var values: [String: CredentialRead] = [:], written: Set<String> = [], reloads = 0
    init?(_ store: CredentialStore, keys: [String], while wanted: () -> Bool) {
        self.store = store; for k in keys { guard wanted() else { return nil }; values[k] = store.read(k) }
    }
    func read(_ key: String) -> CredentialRead { values[key] ?? store.read(key) }
    func get(_ key: String) -> String? { read(key).string }
    func wraps(_ other: CredentialStore) -> Bool { store as AnyObject === other as AnyObject }
    @MainActor func reload(_ keys: [String], while wanted: @escaping @Sendable () -> Bool) async {
        reloads += 1; let r = reloads; written.removeAll()
        let fresh = await readInBackground(store, keys, while: wanted)
        guard r == reloads else { return }
        for (k, v) in zip(keys, fresh) where !written.contains(k) { if let v, v != .failed { values[k] = v } }
    }
    func set(_ value: String, for key: String) -> Bool { guard store.set(value, for: key) else { return false }; values[key] = .value(value); written.insert(key); return true }
    func delete(_ key: String) -> Bool { guard store.delete(key) else { return false }; written.insert(key); if case .value = values[key] { values[key] = .missing }; return true }
}

final class FallbackStore: CredentialStore {
    private let current: CredentialStore, defaults: UserDefaults?, legacy: CredentialStore?
    private var legacyValues: [String: String], deleted: Set<String>, unreadable: Set<String>, reloads = 0
    init(current: CredentialStore, legacyValues: [String: String], defaults: UserDefaults?, hidden: Set<String> = [], unreadable: Set<String> = [], legacy: CredentialStore? = nil) {
        self.current = current; self.legacyValues = legacyValues; self.legacy = legacy; self.defaults = defaults; deleted = hidden; self.unreadable = unreadable
    }
    func get(_ key: String) -> String? { unreadable.contains(key) ? nil : (current.get(key) ?? (deleted.contains(key) ? nil : legacyValues[key])) }
    func set(_ value: String, for key: String) -> Bool { guard current.set(value, for: key) else { return false }; unreadable.remove(key); return true }
    @MainActor func reload(_ keys: [String], while wanted: @escaping @Sendable () -> Bool) async {
        reloads += 1; let r = reloads; await current.reload(keys, while: wanted)
        guard let legacy, r == reloads else { return }
        let held = keys.filter { !deleted.contains($0) && legacyValues[$0] != nil }, fresh = await readInBackground(legacy, held, while: wanted)
        guard r == reloads else { return }
        for (k, v) in zip(held, fresh) { if case .value(let s)? = v { legacyValues[k] = s } else if case .missing? = v { legacyValues[k] = nil } }
    }
    func delete(_ key: String) -> Bool {
        guard current.delete(key) else { return false }
        legacyValues[key] = nil; deleted.insert(key)
        if deleted.isSuperset(of: CredentialMigration.keys) { CredentialMigration.finish(defaults) } else { defaults?.set(deleted.sorted(), forKey: CredentialMigration.hiddenKey) }
        return true
    }
}

struct KeychainCalls: Sendable {
    var add: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemAdd
    var update: @Sendable (CFDictionary, CFDictionary) -> OSStatus = SecItemUpdate
    var delete: @Sendable (CFDictionary) -> OSStatus = SecItemDelete
    static let system = KeychainCalls()
}

struct KeychainStore: CredentialStore {
    static let current = "de.sakros.EasyVolume.discord", legacy = "dev.philipp.VolumeMixer.discord"
    let service: String; var calls = KeychainCalls.system
    private func query(_ key: String) -> [String: Any] { [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: key] }
    func get(_ key: String) -> String? { read(key).string }
    func read(_ key: String) -> CredentialRead {
        var q = query(key); q[kSecReturnData as String] = true; var res: AnyObject?
        switch SecItemCopyMatching(q as CFDictionary, &res) {
        case errSecSuccess: return (res as? Data).flatMap { String(data: $0, encoding: .utf8) }.map(CredentialRead.value) ?? .failed
        case errSecItemNotFound: return .missing
        default: return .failed
        }
    }
    @discardableResult func set(_ value: String, for key: String) -> Bool {
        let q = query(key), data = Data(value.utf8)
        switch calls.update(q as CFDictionary, [kSecValueData as String: data] as CFDictionary) {
        case errSecSuccess: return true
        case errSecItemNotFound: var item = q; item[kSecValueData as String] = data; return calls.add(item as CFDictionary, nil) == errSecSuccess
        default: return false
        }
    }
    func delete(_ key: String) -> Bool { let s = calls.delete(query(key) as CFDictionary); return s == errSecSuccess || s == errSecItemNotFound }
}
