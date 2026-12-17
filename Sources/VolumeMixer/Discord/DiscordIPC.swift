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

    // One session per IPC. Shutdown wakes a blocked reader. Only that reader closes
    // the descriptor, after all writers have relinquished it.
    private var fd: Int32?
    private var started = false
    private let readQueue = DispatchQueue(label: "EasyVolume.discord.read")
    private let writeLock = NSLock()
    private var pending: [String: (Result<JSON, Error>) -> Void] = [:]

    struct RPCError: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    var isConnected: Bool { writeLock.withLock { fd != nil } }

    func connect(clientID: String) throws {
        let tmp = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        for i in 0..<10 {
            let path = (tmp as NSString).appendingPathComponent("discord-ipc-\(i)")
            if let socket = Self.openSocket(path) {
                try start(socket: socket, clientID: clientID)
                return
            }
        }
        throw RPCError(message: String(localized: "Discord is not running (no RPC socket found)."))
    }

    func start(socket: Int32, clientID: String) throws {
        try writeLock.withLock {
            guard !started else {
                close(socket)
                throw RPCError(message: String(localized: "Writing to Discord failed."))
            }
            started = true
            fd = socket
        }
        do {
            try write(.handshake, ["v": 1, "client_id": clientID])
        } catch {
            disconnect()
            close(socket)
            throw error
        }
        readQueue.async { self.readLoop(socket) }
    }

    func disconnect() {
        writeLock.withLock {
            if let fd { shutdown(fd, SHUT_RDWR) }
            fd = nil
        }
    }

    /// Sends a command and calls `completion` on the main queue with its `data` (or the error).
    func send(_ cmd: String, args: JSON = [:], evt: String? = nil, completion: ((Result<JSON, Error>) -> Void)? = nil) {
        let nonce = UUID().uuidString
        var payload: JSON = ["cmd": cmd, "args": args, "nonce": nonce]
        if let evt { payload["evt"] = evt }
        if let completion {
            writeLock.withLock { pending[nonce] = completion }
        }
        do {
            try write(.frame, payload)
        } catch {
            // The reader may already have drained this continuation.
            let failed = writeLock.withLock { pending.removeValue(forKey: nonce) }
            if let failed { DispatchQueue.main.async { failed(.failure(error)) } }
        }
    }

    func send(_ cmd: String, args: JSON = [:], evt: String? = nil) async throws -> JSON {
        try await withCheckedThrowingContinuation { cont in
            send(cmd, args: args, evt: evt) { cont.resume(with: $0) }
        }
    }

    func subscribe(_ evt: String, args: JSON = [:]) {
        send("SUBSCRIBE", args: args, evt: evt, completion: nil)
    }

    func unsubscribe(_ evt: String, args: JSON = [:]) {
        send("UNSUBSCRIBE", args: args, evt: evt, completion: nil)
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
        return s
    }

    private func write(_ op: Opcode, _ payload: JSON) throws {
        let body = try JSONSerialization.data(withJSONObject: payload)
        guard let length = UInt32(exactly: body.count) else { throw RPCError(message: String(localized: "Writing to Discord failed.")) }
        var frame = [op.rawValue.littleEndian, length.littleEndian].withUnsafeBytes { Data($0) }
        frame.append(body)
        try writeLock.withLock {
            guard let fd else { throw RPCError(message: String(localized: "Not connected to Discord.")) }
            var sent = 0
            try frame.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                while sent < frame.count {
                    let n = Darwin.send(fd, base + sent, frame.count - sent, MSG_DONTWAIT | MSG_NOSIGNAL)
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else {
                        shutdown(fd, SHUT_RDWR)
                        self.fd = nil
                        throw RPCError(message: String(localized: "Writing to Discord failed."))
                    }
                    sent += n
                }
            }
        }
    }

    static let maxFrameLength = 1 << 20

    private static func readExactly(_ count: Int, from fd: Int32) -> Data? {
        guard count > 0, count <= maxFrameLength else { return nil }
        var data = Data(count: count)
        var got = 0
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while got < count {
                let n = read(fd, base + got, count - got)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                got += n
            }
            return true
        }
        return ok ? data : nil
    }

    static func readFrame(from socket: Int32) -> (Opcode, Data)? {
        guard let header = readExactly(8, from: socket) else { return nil }
        let op = header.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
        let length = header.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self)) }
        guard let opcode = Opcode(rawValue: op), let data = readExactly(Int(length), from: socket) else { return nil }
        return (opcode, data)
    }

    private func readLoop(_ socket: Int32) {
        var reason = String(localized: "Discord closed the connection.")
        frames: while let (op, body) = Self.readFrame(from: socket) {
            let json = (try? JSONSerialization.jsonObject(with: body)) as? JSON ?? [:]

            switch op {
            case .ping:
                try? write(.pong, json)
            case .close:
                reason = json["message"] as? String ?? reason
                break frames
            case .frame:
                handle(json)
            default:
                break
            }
        }
        disconnect()
        close(socket)
        let pendingCalls = writeLock.withLock {
            defer { pending.removeAll() }
            return pending.values
        }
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
              let completion = writeLock.withLock({ pending.removeValue(forKey: nonce) }) else { return }
        let result: Result<JSON, Error> = evt == "ERROR"
            ? .failure(RPCError(message: Self.errorMessage(data)))
            : .success(data)
        DispatchQueue.main.async { completion(result) }
    }
}
