import Foundation

/// Minimal client for Discord's local RPC socket ($TMPDIR/discord-ipc-N).
/// Frames are: UInt32 LE opcode, UInt32 LE length, JSON payload.
final class DiscordIPC: @unchecked Sendable {
    enum Opcode: UInt32 { case handshake = 0, frame = 1, close = 2, ping = 3, pong = 4 }

    typealias JSON = [String: Any]

    /// Called on the main queue for every DISPATCH event (and for the READY handshake reply).
    var onEvent: ((String, JSON) -> Void)?
    /// Called on the main queue when the socket closes.
    var onClose: ((String) -> Void)?

    private var fd: Int32 = -1
    private let readQueue = DispatchQueue(label: "EasyVolume.discord.read")
    private let writeLock = NSLock()
    private var pending: [String: (Result<JSON, Error>) -> Void] = [:]
    private let pendingLock = NSLock()

    struct RPCError: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    var isConnected: Bool { fd >= 0 }

    func connect(clientID: String) throws {
        let tmp = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        for i in 0..<10 {
            let path = (tmp as NSString).appendingPathComponent("discord-ipc-\(i)")
            if let socket = Self.openSocket(path) {
                fd = socket
                break
            }
        }
        guard fd >= 0 else { throw RPCError(message: String(localized: "Discord is not running (no RPC socket found).")) }

        try write(.handshake, ["v": 1, "client_id": clientID])
        readQueue.async { [weak self] in self?.readLoop() }
    }

    func disconnect() {
        if fd >= 0 { close(fd) }
        fd = -1
    }

    /// Sends a command and calls `completion` on the main queue with its `data` (or the error).
    func send(_ cmd: String, args: JSON = [:], evt: String? = nil, completion: ((Result<JSON, Error>) -> Void)? = nil) {
        let nonce = UUID().uuidString
        var payload: JSON = ["cmd": cmd, "args": args, "nonce": nonce]
        if let evt { payload["evt"] = evt }
        if let completion {
            pendingLock.withLock { pending[nonce] = completion }
        }
        do {
            try write(.frame, payload)
        } catch {
            _ = pendingLock.withLock { pending.removeValue(forKey: nonce) }
            DispatchQueue.main.async { completion?(.failure(error)) }
        }
    }

    func send(_ cmd: String, args: JSON = [:], evt: String? = nil) async throws -> JSON {
        try await withCheckedThrowingContinuation { cont in
            send(cmd, args: args, evt: evt) { cont.resume(with: $0) }
        }
    }

    func subscribe(_ evt: String, args: JSON = [:]) {
        send("SUBSCRIBE", args: args, evt: evt) { _ in }
    }

    func unsubscribe(_ evt: String, args: JSON = [:]) {
        send("UNSUBSCRIBE", args: args, evt: evt) { _ in }
    }

    // MARK: Socket

    private static func openSocket(_ path: String) -> Int32? {
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { return nil }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(s); return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        if !ok { close(s); return nil }
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        return s
    }

    private func write(_ op: Opcode, _ payload: JSON) throws {
        let body = try JSONSerialization.data(withJSONObject: payload)
        var header = Data(count: 8)
        header.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: op.rawValue.littleEndian, toByteOffset: 0, as: UInt32.self)
            raw.storeBytes(of: UInt32(body.count).littleEndian, toByteOffset: 4, as: UInt32.self)
        }
        let frame = header + body
        try writeLock.withLock {
            guard fd >= 0 else { throw RPCError(message: String(localized: "Not connected to Discord.")) }
            var sent = 0
            try frame.withUnsafeBytes { raw in
                while sent < frame.count {
                    let n = Darwin.write(fd, raw.baseAddress! + sent, frame.count - sent)
                    if n <= 0 { throw RPCError(message: String(localized: "Writing to Discord failed.")) }
                    sent += n
                }
            }
        }
    }

    private func readExactly(_ count: Int) -> Data? {
        var data = Data(count: count)
        var got = 0
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            while got < count {
                let n = read(fd, raw.baseAddress! + got, count - got)
                if n <= 0 { return false }
                got += n
            }
            return true
        }
        return ok ? data : nil
    }

    private func readLoop() {
        var reason = String(localized: "Discord closed the connection.")
        while fd >= 0 {
            guard let header = readExactly(8) else { break }
            let op = header.withUnsafeBytes { UInt32(littleEndian: $0.load(fromByteOffset: 0, as: UInt32.self)) }
            let length = header.withUnsafeBytes { UInt32(littleEndian: $0.load(fromByteOffset: 4, as: UInt32.self)) }
            guard let body = readExactly(Int(length)) else { break }
            let json = (try? JSONSerialization.jsonObject(with: body)) as? JSON ?? [:]

            switch Opcode(rawValue: op) {
            case .ping:
                try? write(.pong, json)
            case .close:
                reason = json["message"] as? String ?? reason
                disconnect()
            case .frame:
                handle(json)
            default:
                break
            }
        }
        let pendingCalls = pendingLock.withLock { () -> [(Result<JSON, Error>) -> Void] in
            defer { pending.removeAll() }
            return Array(pending.values)
        }
        disconnect()
        DispatchQueue.main.async { [weak self] in
            pendingCalls.forEach { $0(.failure(RPCError(message: reason))) }
            self?.onClose?(reason)
        }
    }

    /// Discord's own error text is in Discord's language, so it comes inside a sentence in the app's.
    static func errorMessage(_ data: JSON) -> String {
        guard let message = data["message"] as? String, !message.isEmpty else {
            return String(localized: "Discord returned an error.")
        }
        return String(localized: "Discord returned an error: \(message)")
    }

    private func handle(_ json: JSON) {
        let cmd = json["cmd"] as? String
        let evt = json["evt"] as? String
        let data = json["data"] as? JSON ?? [:]

        if cmd == "DISPATCH" {
            DispatchQueue.main.async { [weak self] in self?.onEvent?(evt ?? "", data) }
            return
        }
        guard let nonce = json["nonce"] as? String,
              let completion = pendingLock.withLock({ pending.removeValue(forKey: nonce) }) else { return }
        let result: Result<JSON, Error> = evt == "ERROR"
            ? .failure(RPCError(message: Self.errorMessage(data)))
            : .success(data)
        DispatchQueue.main.async { completion(result) }
    }
}
