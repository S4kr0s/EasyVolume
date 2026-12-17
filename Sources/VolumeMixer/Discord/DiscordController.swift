import AppKit
import Observation
import Security

struct DiscordUser: Identifiable, Equatable {
    let id: String
    var name: String
    var avatarURL: URL?
    /// The volume you set for this person in Discord (Discord's 0...200 scale). Read-only here.
    var volume: Double
    var speaking = false
}

/// Read-only view of your current Discord voice channel: who is in it, the volume you set
/// for each person in Discord, and who is speaking. Nothing in Discord is ever changed.
///
/// Discord mixes everyone into one audio stream, so a person's level meter shows Discord's
/// level while they are speaking (shared between people who talk at the same time).
@MainActor
@Observable
final class DiscordController {
    enum State: Equatable {
        case notConfigured, disconnected, discordNotRunning
        case connecting, waitingForApproval, connected
        case failed(String)
    }

    static let discordBundleID = "com.hnc.Discord"
    static let redirectURI = "http://localhost"

    private(set) var state: State = .disconnected
    private(set) var channelName: String?
    private(set) var users: [DiscordUser] = []

    var clientID: String {
        didSet { if clientID != oldValue { defaults.set(clientID, forKey: "discordClientID") } }
    }
    private let autoConnect: Bool

    @ObservationIgnored private let mixer: MixerModel
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let store: CredentialStore
    @ObservationIgnored private var ipc: DiscordIPC?
    @ObservationIgnored private var selfUserID: String?
    @ObservationIgnored private var channelID: String?
    @ObservationIgnored private var reconnectTimer: Timer?
    @ObservationIgnored private var launchObserver: NSObjectProtocol?
    // A standalone controller serves a visible channel. DiscordFeature binds this
    // to the actual panel as soon as the controller is created.
    @ObservationIgnored private var panelShown = true
    /// The current connection was started automatically (launch or the reconnect timer), not by Connect.
    @ObservationIgnored private var quietConnect = false
    /// The current background Keychain re-read; dropping the connection stops it before its next read.
    @ObservationIgnored private var reloadWanted: WantedFlag?
    @ObservationIgnored private var userDisconnected = false
    @ObservationIgnored private let transport: Transport
    /// Token requests in flight; disconnecting cancels them so nothing more is sent once Discord is off.
    @ObservationIgnored private var requests: [UUID: Task<(Data, URLResponse), Error>] = [:]
    /// Bumped whenever the connection is dropped (switched off, Forget), so token responses that
    /// arrive afterwards are thrown away instead of written to the Keychain.
    @ObservationIgnored private var generation = 0

    /// The OAuth token request; tests replace it.
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)


    init(mixer: MixerModel, defaults: UserDefaults = .standard, store: CredentialStore,
         transport: @escaping Transport = { try await URLSession.shared.data(for: $0) }) {
        self.mixer = mixer
        self.transport = transport
        self.defaults = defaults
        self.store = store
        clientID = defaults.string(forKey: "discordClientID") ?? ""
        autoConnect = defaults.object(forKey: "discordAutoConnect") as? Bool ?? true
        // Per-user data from earlier versions that changed volumes inside Discord.
        if defaults.object(forKey: "discordUsers") != nil { defaults.removeObject(forKey: "discordUsers") }
        if !isConfigured { state = .notConfigured }

        // Park the timer until the panel needs a retry and Discord is running.
        let timer = Timer(fire: .distantFuture, interval: 10, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                self.reconnectIfNeeded()
            }
        }
        reconnectTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        launchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                if app?.bundleIdentifier == Self.discordBundleID { self?.reconnectIfNeeded() }
            }
        }
        reconnectIfNeeded()
    }

    deinit {
        reconnectTimer?.invalidate()
        if let launchObserver { NSWorkspace.shared.notificationCenter.removeObserver(launchObserver) }
        ipc?.disconnect()
    }

    private var needsReconnect: Bool {
        reconnectTimer != nil && autoConnect && !userDisconnected && ipc == nil &&
            (state == .disconnected || state == .discordNotRunning) && isConfigured && hasToken
    }

    private func reconnectIfNeeded() {
        guard needsReconnect else { return }
        if NSRunningApplication.runningApplications(withBundleIdentifier: Self.discordBundleID).isEmpty {
            state = .discordNotRunning
            reconnectTimer?.fireDate = .distantFuture
        } else {
            connect(quietly: true)
        }
    }

    private func scheduleRetry() {
        let retry = panelShown && needsReconnect &&
            !NSRunningApplication.runningApplications(withBundleIdentifier: Self.discordBundleID).isEmpty
        reconnectTimer?.fireDate = retry ? Date(timeIntervalSinceNow: 10) : .distantFuture
    }

    func setPanelShown(_ shown: Bool) {
        panelShown = shown
        mixer.setMonitored(shown && channelID != nil, for: Self.discordBundleID)
        if shown { reconnectIfNeeded() }
        scheduleRetry()
    }

    func shutdown() {
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        if let launchObserver { NSWorkspace.shared.notificationCenter.removeObserver(launchObserver) }
        launchObserver = nil
        disconnect()
    }

    var hasReconnectTimer: Bool { reconnectTimer?.isValid == true }
    var isConnectionOpen: Bool { ipc != nil }

    var isConfigured: Bool { !clientID.isEmpty && store.get("clientSecret") != nil }
    private var hasToken: Bool { store.get("refreshToken") != nil }
    /// Anything Forget can remove, even an item the Keychain won't let the app read.
    var hasStoredCredentials: Bool {
        !clientID.isEmpty || CredentialMigration.keys.contains { store.read($0) != .missing }
    }

    /// False when nothing changed: the Keychain refused the new secret or the old tokens, or a new
    /// Client ID came without its own secret. The previous setup then stays exactly as it was.
    @discardableResult
    func saveCredentials(clientID: String, secret: String) -> Bool {
        let id = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        // An authorization still running for the previous setup never writes its tokens afterwards.
        disconnect()
        let saveFailed = String(localized: "Couldn't save the Discord credentials to the Keychain. The previous ones are still in use.")
        guard !id.isEmpty else {
            state = .failed(String(localized: "Enter the Client ID."))
            return false
        }
        // Another application's Client ID never borrows the previous application's secret.
        guard !secret.isEmpty || id == self.clientID else {
            state = .failed(String(localized: "Enter the client secret of the new Client ID."))
            return false
        }
        let reauthorize = String(localized: "Couldn't save the Discord credentials to the Keychain. The previous ones are still in use: click Connect to authorize Discord again.")
        // The old tokens go first and the new secret last, so the working secret is never replaced
        // before the save can succeed. A refused step can then cost the old setup only its tokens,
        // which Connect gets again (and the message says so).
        let previousAccess = store.read("accessToken"), previousRefresh = store.read("refreshToken")
        func restore(_ key: String, _ previous: CredentialRead) -> Bool {
            switch previous {
            case .value(let value): return store.set(value, for: key)
            case .missing: return true
            case .failed: return false   // unreadable, so it can't be put back
            }
        }
        // The access token goes first: a refused delete then leaves the old setup its refresh token.
        let accessGone = store.delete("accessToken")
        guard accessGone, store.delete("refreshToken") else {
            state = .failed(!accessGone || restore("accessToken", previousAccess) ? saveFailed : reauthorize)
            return false
        }
        if !secret.isEmpty && !store.set(secret, for: "clientSecret") {
            let restored = [restore("accessToken", previousAccess), restore("refreshToken", previousRefresh)]
            state = .failed(restored.allSatisfy { $0 } ? saveFailed : reauthorize)
            return false
        }
        self.clientID = id
        state = isConfigured ? .disconnected : .notConfigured
        return true
    }

    func forgetCredentials() {
        disconnect()
        // Tokens first, the secret last: while anything is left the setup still counts as configured,
        // so Forget stays available. A refused delete leaves the item in the Keychain; showing the
        // setup as forgotten would let the next Client ID pick the secret up again.
        let accessGone = store.delete("accessToken"), refreshGone = store.delete("refreshToken")
        guard accessGone && refreshGone, store.delete("clientSecret") else {
            state = .failed(String(localized: "Couldn't remove the Discord credentials from the Keychain. Try again, or delete the “de.sakros.EasyVolume.discord” items in Keychain Access."))
            return
        }
        clientID = ""
        state = .notConfigured
    }

    // MARK: Connection

    /// `quietly`: started automatically, so it never asks for a new Discord authorization.
    func connect(quietly: Bool = false) {
        guard isConfigured else { state = .notConfigured; return }
        disconnect()
        userDisconnected = false
        defer { scheduleRetry() }
        quietConnect = quietly
        state = .connecting

        let ipc = DiscordIPC()
        attach(ipc)
        ipc.onClose = { [weak self, weak ipc] reason in
            guard let self, self.ipc === ipc else { return }
            self.connectionClosed(reason)
        }
        do {
            try ipc.connect(clientID: clientID)
        } catch {
            self.ipc = nil
            state = .discordNotRunning
        }
    }

    /// Makes `ipc` the current socket. Its events count only while it is: a socket replaced meanwhile
    /// (a late READY, say) never acts on the new connection.
    private func attach(_ ipc: DiscordIPC) {
        self.ipc = ipc
        ipc.onEvent = { [weak self, weak ipc] evt, data in
            guard let self, let ipc, self.ipc === ipc else { return }
            self.handleEvent(evt, data)
        }
    }

    /// Discord closed the socket (quit, say): like a disconnect, token requests and replies of this
    /// connection change nothing afterwards.
    private func connectionClosed(_ reason: String) {
        let wasConnected = state == .connected
        disconnect()
        state = wasConnected ? .disconnected : .failed(reason)
        scheduleRetry()
    }

    func connectionClosedForTesting(_ reason: String) { connectionClosed(reason) }

    /// Disconnect at the user's request (stays disconnected until they reconnect).
    func userDisconnect() {
        disconnect()
        userDisconnected = true
    }

    func disconnect() {
        reconnectTimer?.fireDate = .distantFuture
        generation += 1
        reloadWanted?.set(false)
        reloadWanted = nil
        for request in requests.values { request.cancel() }
        requests.removeAll()
        clearChannel()
        ipc?.onClose = nil
        ipc?.disconnect()
        ipc = nil
        if state != .notConfigured { state = .disconnected }
    }

    private func handleEvent(_ evt: String, _ data: DiscordIPC.JSON) {
        switch evt {
        case "READY":
            // Bound to this connection: a reconnect before the task runs makes it a no-op.
            let session = generation
            Task { await authenticate(session: session) }
        case "VOICE_CHANNEL_SELECT":
            let session = generation
            Task { await loadSelectedChannel(session: session) }
        case "VOICE_STATE_CREATE", "VOICE_STATE_UPDATE":
            upsert(voiceState: data)
        case "VOICE_STATE_DELETE":
            if let id = (data["user"] as? DiscordIPC.JSON)?["id"] as? String {
                users.removeAll { $0.id == id }
            }
        case "SPEAKING_START", "SPEAKING_STOP":
            if let id = data["user_id"] as? String, let i = users.firstIndex(where: { $0.id == id }) {
                users[i].speaking = evt == "SPEAKING_START"
            }
        default:
            break
        }
    }

    /// `session` is the generation of the connection whose READY asked for this; token requests stop
    /// once that connection is dropped, and nothing starts if it was dropped before this ran.
    private func authenticate(session: Int) async {
        guard generation == session else { return }
        // Items deleted in Keychain Access since launch are not used, nor written back by a refresh.
        let wanted = WantedFlag()
        wanted.set(true)
        reloadWanted = wanted
        await store.reload(CredentialMigration.keys, while: { wanted.value })
        guard let ipc, generation == session else { return }
        do {
            var token = store.get("accessToken")
            if token == nil, store.get("refreshToken") != nil {
                token = try await refreshUnlessUnsaved(session: session)
            }
            var auth: DiscordIPC.JSON?
            if let token {
                auth = try? await ipc.send("AUTHENTICATE", args: ["access_token": token])
                if auth == nil, let refreshed = try await refreshUnlessUnsaved(session: session) {
                    auth = try? await ipc.send("AUTHENTICATE", args: ["access_token": refreshed])
                }
            }
            guard generation == session else { return }   // dropped meanwhile: leave the state alone
            // An automatic connection never asks Discord for a new authorization (tokens deleted,
            // or the refresh token rejected); Connect does.
            if auth == nil, quietConnect { disconnect(); return }
            if auth == nil {
                state = .waitingForApproval
                let result = try await ipc.send("AUTHORIZE", args: [
                    "client_id": clientID,
                    "scopes": ["rpc", "rpc.voice.read"],
                ])
                guard let code = result["code"] as? String else {
                    throw DiscordIPC.RPCError(message: String(localized: "Discord did not return an authorization code."))
                }
                let fresh = try await exchange(["grant_type": "authorization_code", "code": code], session: session)
                auth = try await ipc.send("AUTHENTICATE", args: ["access_token": fresh])
            }
            guard generation == session else { return }
            selfUserID = (auth?["user"] as? DiscordIPC.JSON)?["id"] as? String
            state = .connected
            ipc.subscribe("VOICE_CHANNEL_SELECT")
            await loadSelectedChannel(session: session)
        } catch {
            authenticationFailed(error, session: session)
        }
    }

    /// A failure of a connection that was dropped meanwhile changes nothing: the state and `ipc`
    /// may belong to a newer connection by now.
    private func authenticationFailed(_ error: Error, session: Int) {
        guard generation == session else { return }
        // Foundation errors (offline, say) show their localized text, not their debug description.
        var message = (error as? DiscordIPC.RPCError)?.message ?? error.localizedDescription
        if message.localizedCaseInsensitiveContains("scope") {
            // Discord only grants RPC scopes of unapproved apps to the app's owner/team and App Testers.
            message += "\n\n" + String(localized: "Discord only allows this for the app's owner and its App Testers. Make sure the Discord app on this Mac is logged into the account that created the application, and add that account under App Testers in the Developer Portal (accept the invite if one is sent).")
        }
        state = .failed(message)
        ipc?.onClose = nil
        ipc?.disconnect()
        ipc = nil
    }

    func authenticationFailedForTesting(_ error: Error, session: Int) { authenticationFailed(error, session: session) }

    // MARK: OAuth

    private func refreshToken(session: Int? = nil) async throws -> String {
        let session = session ?? generation
        guard generation == session else { throw CancellationError() }
        guard let refresh = store.get("refreshToken") else {
            throw DiscordIPC.RPCError(message: String(localized: "No refresh token."))
        }
        do {
            return try await exchange(["grant_type": "refresh_token", "refresh_token": refresh], session: session)
        } catch let rejected as TokenRejected where rejected.invalidGrant {
            // Only a refresh token Discord refused goes, and only that one: a new one saved meanwhile
            // stays. Being offline, a server error or a Keychain refusal say nothing about the token.
            if store.get("refreshToken") == refresh { store.delete("refreshToken") }
            throw rejected
        }
    }

    /// A refresh for reconnecting: any failure means "authorize again", except a Keychain refusal,
    /// which a new authorization would only hide (it couldn't be saved either).
    private func refreshUnlessUnsaved(session: Int) async throws -> String? {
        do { return try await refreshToken(session: session) }
        catch let error as KeychainSaveFailed { throw error }
        catch { return nil }
    }

    /// Discord answered the token request with an error.
    struct TokenRejected: LocalizedError {
        let message: String
        /// Discord's "invalid_grant": the code or refresh token is no longer valid.
        let invalidGrant: Bool
        var errorDescription: String? { message }
    }

    /// The tokens Discord issued couldn't be written to the Keychain.
    struct KeychainSaveFailed: LocalizedError {
        var errorDescription: String? {
            String(localized: "Couldn't save the Discord authorization to the Keychain. Try connecting again.")
        }
    }

    /// `session` is the generation the caller's connection started in; nothing is sent or stored
    /// once the connection was dropped since.
    private func exchange(_ fields: [String: String], session: Int? = nil) async throws -> String {
        let started = session ?? generation
        guard generation == started else { throw CancellationError() }
        guard let secret = store.get("clientSecret") else {
            throw DiscordIPC.RPCError(message: String(localized: "Client secret missing."))
        }
        var form = fields
        form["client_id"] = clientID
        form["client_secret"] = secret
        form["redirect_uri"] = Self.redirectURI

        guard let url = URL(string: "https://discord.com/api/oauth2/token") else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        request.httpBody = form
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.value)" }
            .joined(separator: "&")
            .data(using: .utf8)

        let data: Data, response: URLResponse
        do {
            let transport = transport, id = UUID()
            let task = Task { try Task.checkCancellation(); return try await transport(request) }   // cancelled before it ran: nothing is sent
            requests[id] = task
            defer { requests[id] = nil }
            (data, response) = try await task.value
        } catch {
            if generation != started { throw CancellationError() }
            throw error
        }
        guard generation == started else { throw CancellationError() }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200, let access = json["access_token"] as? String else {
            let detail = Self.tokenErrorDetail(json: json, status: status)
            throw TokenRejected(message: String(localized: "Token exchange failed: \(detail). Check the client secret and that \(Self.redirectURI) is listed under OAuth2 → Redirects."),
                                invalidGrant: json["error"] as? String == "invalid_grant")
        }
        let accessSaved = store.set(access, for: "accessToken")
        let refreshSaved = (json["refresh_token"] as? String).map { store.set($0, for: "refreshToken") } ?? true
        guard accessSaved && refreshSaved else {
            // A token kept from before would be stale (Discord replaces refresh tokens): drop it. A new
            // refresh token that did save stays, so the next connect can still use it.
            store.delete("accessToken")
            if !refreshSaved { store.delete("refreshToken") }
            throw KeychainSaveFailed()
        }
        return access
    }

    /// Discord's own error text, or the HTTP status when the response has none (an empty 502, say).
    nonisolated static func tokenErrorDetail(json: [String: Any], status: Int) -> String {
        json["error_description"] as? String ?? json["error"] as? String
            ?? String(localized: "HTTP status \(String(status))")
    }

    func exchangeForTesting(_ fields: [String: String]) async throws -> String { try await exchange(fields) }
    func refreshForTesting(session: Int? = nil) async throws -> String { try await refreshToken(session: session ?? generation) }
    var sessionForTesting: Int { generation }

    // MARK: Channel

    private static let channelEvents = ["VOICE_STATE_CREATE", "VOICE_STATE_UPDATE", "VOICE_STATE_DELETE",
                                        "SPEAKING_START", "SPEAKING_STOP"]

    private func loadSelectedChannel(session: Int) async {
        guard let ipc, generation == session else { return }
        let data = (try? await ipc.send("GET_SELECTED_VOICE_CHANNEL")) ?? [:]
        applySelectedChannel(data, session: session)
    }

    func selectedChannelForTesting(_ data: DiscordIPC.JSON, session: Int) { applySelectedChannel(data, session: session) }
    /// Drops the current connection and opens an unconnected one in a new generation (writes to it fail).
    func reconnectForTesting(quietly: Bool = false) { disconnect(); quietConnect = quietly; attach(DiscordIPC()) }
    var ipcForTesting: DiscordIPC? { ipc }
    func authenticateForTesting() async { await authenticate(session: generation) }

    /// A reply for a connection dropped meanwhile (Discord switched off, reconnected) changes nothing.
    private func applySelectedChannel(_ data: DiscordIPC.JSON, session: Int) {
        guard generation == session, let ipc else { return }
        let newID = data["id"] as? String

        if newID != channelID {
            clearChannel()
            channelID = newID
            if let newID {
                for evt in Self.channelEvents { ipc.subscribe(evt, args: ["channel_id": newID]) }
            }
        }
        channelName = data["name"] as? String
        for state in data["voice_states"] as? [DiscordIPC.JSON] ?? [] {
            upsert(voiceState: state)
        }
        mixer.setMonitored(panelShown && channelID != nil, for: Self.discordBundleID)
    }

    private func clearChannel() {
        if let channelID, let ipc {
            for evt in Self.channelEvents { ipc.unsubscribe(evt, args: ["channel_id": channelID]) }
        }
        channelID = nil
        channelName = nil
        users = []
        mixer.setMonitored(false, for: Self.discordBundleID)
    }

    private func upsert(voiceState data: DiscordIPC.JSON) {
        guard let user = data["user"] as? DiscordIPC.JSON, let id = user["id"] as? String, id != selfUserID else { return }
        let name = (data["nick"] as? String) ?? (user["global_name"] as? String) ?? (user["username"] as? String) ?? id
        let avatarURL = (user["avatar"] as? String).flatMap {
            URL(string: "https://cdn.discordapp.com/avatars/\(id)/\($0).png?size=64")
        }
        let volume = (data["volume"] as? NSNumber)?.doubleValue ?? 100
        var entry = DiscordUser(id: id, name: name, avatarURL: avatarURL, volume: volume)
        if let i = users.firstIndex(where: { $0.id == id }) {
            entry.speaking = users[i].speaking
            users[i] = entry
        } else {
            users.append(entry)
            users.sort { $0.name.lowercased() < $1.name.lowercased() }
        }
    }

}

/// Where the Discord credentials live (the Keychain, or a dictionary in tests).
/// A read that tells a missing item from one the Keychain wouldn't hand out (access denied, locked).
enum CredentialRead: Equatable {
    case value(String), missing, failed

    var string: String? {
        if case .value(let value) = self { return value }
        return nil
    }
}

protocol CredentialStore {
    func get(_ key: String) -> String?
    func read(_ key: String) -> CredentialRead
    @discardableResult func set(_ value: String, for key: String) -> Bool
    /// False when the item is still there (the Keychain refused the delete).
    @discardableResult func delete(_ key: String) -> Bool
    /// Reads the items again off the main thread, for a store that answers from an earlier read.
    /// Stops before the next read once `wanted` is false (the connection was dropped meanwhile).
    @MainActor func reload(_ keys: [String], while wanted: @escaping @Sendable () -> Bool) async
}

extension CredentialStore {
    func read(_ key: String) -> CredentialRead { get(key).map(CredentialRead.value) ?? .missing }
    @MainActor func reload(_ keys: [String], while wanted: @escaping @Sendable () -> Bool) async {}
}

/// Reads `keys` from `store` on a background queue; a key not read because `wanted` turned false is nil.
func readInBackground(_ store: CredentialStore, _ keys: [String],
                      while wanted: @escaping @Sendable () -> Bool) async -> [CredentialRead?] {
    nonisolated(unsafe) let store = store
    return await Task.detached(priority: .userInitiated) {
        keys.map { wanted() ? store.read($0) : nil }
    }.value
}

enum CredentialMigration {
    static let keys = ["clientSecret", "accessToken", "refreshToken"]
    static let doneKey = "discordCredentialsMigrated"
    /// The old app's items deleted through a `FallbackStore`; they stay hidden on later launches.
    static let hiddenKey = "discordCredentialsHidden"

    /// Copy missing items once. Failed copies remain readable until retry.
    /// Forget hides legacy items permanently without modifying the old app's Keychain.
    static func migrate(from legacy: CredentialStore, to current: CredentialStore,
                        defaults: UserDefaults? = nil) -> CredentialStore {
        migrate(from: legacy, to: current, defaults: defaults, while: { true }) ?? current
    }

    /// Stops before the next Keychain read once `wanted` is false (Discord switched off meanwhile)
    /// and returns nil; nothing is marked done, so the next start migrates again.
    static func migrate(from legacy: CredentialStore, to current: CredentialStore,
                        defaults: UserDefaults?,
                        while wanted: () -> Bool) -> CredentialStore? {
        // EasyVolume's own items are read here, in the background, too: a read that needs
        // confirmation must never first happen on the main thread.
        guard let current = PreloadedStore(current, keys: keys, while: wanted) else { return nil }
        if defaults?.bool(forKey: doneKey) == true { return current }
        let hidden = Set(defaults?.stringArray(forKey: hiddenKey) ?? [])
        var complete = true, copies: [String: String] = [:], unreadable: Set<String> = []
        // Never mix applications' tokens. Equal secrets allow a partial migration to resume.
        var ownSetup: Bool
        switch current.read("clientSecret") {
        case .missing: ownSetup = false
        case .failed: ownSetup = true
        case .value where keys.allSatisfy({ current.get($0) != nil }):
            ownSetup = true   // nothing missing: the old items are never read
        case .value(let secret):
            guard wanted() else { return nil }
            switch legacy.read("clientSecret") {
            case .value(let old): ownSetup = old != secret
            case .missing: ownSetup = true
            case .failed: ownSetup = true; complete = false   // can't tell yet: ask again next launch
            }
        }
        // Earlier EasyVolume builds used the old Keychain service with their own client ID.
        for key in keys where !hidden.contains(key) {
            guard wanted() else { return nil }
            switch current.read(key) {
            case .value: continue
            case .failed: complete = false; unreadable.insert(key); continue   // not missing: never overwrite it
            case .missing: if ownSetup { continue }
            }
            guard wanted() else { return nil }
            let value: String
            switch legacy.read(key) {
            case .value(let found): value = found
            case .missing: continue
            case .failed: complete = false; continue   // denied: ask again next launch, not now
            }
            guard wanted() else { return nil }   // the read may have waited on an access prompt
            if !current.set(value, for: key) { complete = false; copies[key] = value }
        }
        guard complete else {
            return FallbackStore(current: current, legacyValues: copies, defaults: defaults, hidden: hidden,
                                 unreadable: unreadable, legacy: legacy)
        }
        finish(defaults)
        return current
    }

    static func finish(_ defaults: UserDefaults?) {
        defaults?.set(true, forKey: doneKey)
        defaults?.removeObject(forKey: hiddenKey)
    }
}

/// A store whose items were read once in the background; later reads are answered from that read,
/// so the main thread never waits on a Keychain access prompt. Writes go through.
final class PreloadedStore: CredentialStore {
    private let store: CredentialStore
    private var values: [String: CredentialRead] = [:]
    /// Keys written since the latest reload started: its older read doesn't replace them.
    private var written: Set<String> = []
    /// Only the latest reload updates the cache; an earlier one finishing later read older items.
    private var reloads = 0

    init?(_ store: CredentialStore, keys: [String], while wanted: () -> Bool) {
        self.store = store
        for key in keys {
            guard wanted() else { return nil }
            values[key] = store.read(key)
        }
    }

    func read(_ key: String) -> CredentialRead { values[key] ?? store.read(key) }

    /// Honor external edits. Failed reads and stale reloads leave the cache untouched.
    @MainActor func reload(_ keys: [String], while wanted: @escaping @Sendable () -> Bool) async {
        reloads += 1
        let reload = reloads
        written.removeAll()
        let fresh = await readInBackground(store, keys, while: wanted)
        guard reload == reloads else { return }
        for (key, value) in zip(keys, fresh) where !written.contains(key) {
            if let value, value != .failed { values[key] = value }
        }
    }

    /// For tests: whether this is `other`, read ahead.
    func wraps(_ other: CredentialStore) -> Bool { store as AnyObject === other as AnyObject }

    func get(_ key: String) -> String? { read(key).string }

    func set(_ value: String, for key: String) -> Bool {
        guard store.set(value, for: key) else { return false }
        values[key] = .value(value)
        written.insert(key)
        return true
    }

    func delete(_ key: String) -> Bool {
        guard store.delete(key) else { return false }
        written.insert(key)
        if case .value = values[key] { values[key] = .missing }   // an unreadable item stays unread
        return true
    }
}

/// EasyVolume's store with the old app's items behind it, after a migration copy failed. The old
/// values are the ones the background migration already read, so the old Keychain item is never
/// read again on the main thread (that read could show an access prompt and block the UI).
final class FallbackStore: CredentialStore {
    private let current: CredentialStore, defaults: UserDefaults?
    private var legacyValues: [String: String]
    /// The old app's store, read again (in the background) on reload, so an old item deleted in
    /// Keychain Access since launch isn't used from memory.
    private let legacy: CredentialStore?
    private var reloads = 0
    private var deleted: Set<String>
    /// EasyVolume's own items the migration could not read: not read again this launch (the read
    /// could show an access prompt on the main thread) until a new value is saved.
    private var unreadable: Set<String>

    init(current: CredentialStore, legacyValues: [String: String], defaults: UserDefaults?, hidden: Set<String> = [],
         unreadable: Set<String> = [], legacy: CredentialStore? = nil) {
        self.current = current
        self.legacyValues = legacyValues
        self.legacy = legacy
        self.defaults = defaults
        deleted = hidden
        self.unreadable = unreadable
    }

    func get(_ key: String) -> String? {
        if unreadable.contains(key) { return nil }
        return current.get(key) ?? (deleted.contains(key) ? nil : legacyValues[key])
    }

    func set(_ value: String, for key: String) -> Bool {
        guard current.set(value, for: key) else { return false }
        unreadable.remove(key)
        return true
    }

    @MainActor func reload(_ keys: [String], while wanted: @escaping @Sendable () -> Bool) async {
        reloads += 1
        let reload = reloads
        await current.reload(keys, while: wanted)
        guard let legacy, reload == reloads else { return }
        let held = keys.filter { !deleted.contains($0) && legacyValues[$0] != nil }
        let fresh = await readInBackground(legacy, held, while: wanted)
        guard reload == reloads else { return }
        for (key, value) in zip(held, fresh) {
            switch value {
            case .value(let v)?: legacyValues[key] = v
            case .missing?: legacyValues[key] = nil
            case .failed?, nil: break
            }
        }
    }

    func delete(_ key: String) -> Bool {
        guard current.delete(key) else { return false }   // still there: the old item stays visible too
        legacyValues[key] = nil
        deleted.insert(key)
        if deleted.isSuperset(of: CredentialMigration.keys) {
            CredentialMigration.finish(defaults)
        } else {
            defaults?.set(deleted.sorted(), forKey: CredentialMigration.hiddenKey)
        }
        return true
    }
}

/// The Security calls KeychainStore writes with, replaceable in tests.
struct KeychainCalls: Sendable {
    var add: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemAdd
    var update: @Sendable (CFDictionary, CFDictionary) -> OSStatus = SecItemUpdate
    var delete: @Sendable (CFDictionary) -> OSStatus = SecItemDelete
    static let system = KeychainCalls()
}

struct KeychainStore: CredentialStore {
    static let current = "de.sakros.EasyVolume.discord"
    /// Volume Mixer's service, read once to carry Discord credentials over.
    static let legacy = "dev.philipp.VolumeMixer.discord"

    let service: String
    var calls = KeychainCalls.system

    private func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service, kSecAttrAccount as String: key]
    }

    func get(_ key: String) -> String? { read(key).string }

    func read(_ key: String) -> CredentialRead {
        var query = query(key)
        query[kSecReturnData as String] = true
        var result: AnyObject?
        switch SecItemCopyMatching(query as CFDictionary, &result) {
        case errSecSuccess:
            guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else { return .failed }
            return .value(value)
        case errSecItemNotFound: return .missing
        default: return .failed
        }
    }

    @discardableResult
    func set(_ value: String, for key: String) -> Bool {
        // Replace in place, so a refused write leaves the old item instead of deleting it first.
        let query = query(key)
        let data = Data(value.utf8)
        switch calls.update(query as CFDictionary, [kSecValueData as String: data] as CFDictionary) {
        case errSecSuccess: return true
        case errSecItemNotFound:
            var item = query
            item[kSecValueData as String] = data
            return calls.add(item as CFDictionary, nil) == errSecSuccess
        default: return false
        }
    }

    func delete(_ key: String) -> Bool {
        let query = query(key)
        let status = calls.delete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
