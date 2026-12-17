import XCTest
@testable import EasyVolume

final class DiscordIPCTests: XCTestCase {
    private func pair() throws -> (Int32, Int32) {
        var sockets: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { throw POSIXError(.EIO) }
        return (sockets[0], sockets[1])
    }

    private func sendHeader(_ length: UInt32, to socket: Int32) {
        [DiscordIPC.Opcode.frame.rawValue.littleEndian, length.littleEndian].withUnsafeBytes {
            XCTAssertEqual(write(socket, $0.baseAddress, $0.count), $0.count)
        }
    }

    func testInvalidLengthsRejectedBeforeReadingAnyBody() throws {
        let (reader, writer) = try pair()
        defer { close(reader); close(writer) }
        // Keep the peer open. An invalid frame must leave the following header intact.
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        XCTAssertEqual(setsockopt(reader, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))), 0)
        for length: UInt32 in [0, UInt32(DiscordIPC.maxFrameLength + 1), .max] {
            for _ in 0..<100 {
                sendHeader(length, to: writer)
                sendHeader(2, to: writer)
                XCTAssertEqual(write(writer, "{}", 2), 2)
                XCTAssertNil(DiscordIPC.readFrame(from: reader))
                XCTAssertEqual(DiscordIPC.readFrame(from: reader)?.1, Data("{}".utf8))
            }
        }
    }

    func testExactLimitAndTruncatedFrame() throws {
        let (reader, writer) = try pair()
        defer { close(reader) }
        let payload = Data(repeating: 42, count: DiscordIPC.maxFrameLength)
        sendHeader(UInt32(payload.count), to: writer)
        DispatchQueue.global().async {
            defer { close(writer) }
            payload.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var offset = 0
                while offset < raw.count {
                    let sent = Darwin.send(writer, base + offset, min(4096, raw.count - offset), MSG_NOSIGNAL)
                    guard sent > 0 else { return }
                    offset += sent
                }
            }
            self.sendHeader(12, to: writer)
            _ = write(writer, "{}", 2)
        }
        XCTAssertEqual(DiscordIPC.readFrame(from: reader)?.1, payload)
        XCTAssertNil(DiscordIPC.readFrame(from: reader))
    }

    func testDisconnectDuringConcurrentWritesCompletesEachCallOnce() throws {
        for _ in 0..<20 {
            let (socket, peer) = try pair()
            defer { close(peer) }
            let ipc = DiscordIPC()
            let completions = expectation(description: "all commands fail once")
            completions.expectedFulfillmentCount = 32
            completions.assertForOverFulfill = true
            let closed = expectation(description: "reader stopped")
            ipc.onClose = { _ in closed.fulfill() }
            try ipc.start(socket: socket, clientID: "test")
            DispatchQueue.concurrentPerform(iterations: 32) { index in
                if index == 16 { ipc.disconnect() }
                ipc.send("GET_SELECTED_VOICE_CHANNEL") { result in
                    if case .success = result { XCTFail("No server reply") }
                    completions.fulfill()
                }
            }
            wait(for: [closed, completions], timeout: 2)
            XCTAssertFalse(ipc.isConnected)
        }
    }
}
