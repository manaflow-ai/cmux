import CmuxNextCompat
import Darwin
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// The app's acpmux calls share one held connection and one `initialize` (``AcpmuxHeldLine``).
/// On cosmic-gray (2026-11-29) the app sent 1583 `initialize` per 10 min, one fresh connection per
/// call; these count `initialize` per N calls. Leo: "we need to improve cmux".
@Suite(.serialized)
struct AcpmuxHeldLineTests {
    @Test func fiftyCallsSendOneInitialize() async throws {
        let daemon = try CountingDaemon()
        defer { daemon.stop() }
        for _ in 0..<50 {
            _ = try await AcpmuxStatusClient.status(socketPath: daemon.path, deadline: .seconds(15))
        }
        #expect(daemon.count("initialize") == 1, "50 calls sent \(daemon.count("initialize")) initialize")
        #expect(daemon.count("_acpmux/status") == 50)
        #expect(daemon.accepted == 1, "50 calls opened \(daemon.accepted) connections")
    }

    @Test func concurrentCallsShareTheLine() async throws {
        let daemon = try CountingDaemon()
        defer { daemon.stop() }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<AcpmuxHeldLine.maxInFlight {
                group.addTask { _ = try await AcpmuxStatusClient.status(socketPath: daemon.path, deadline: .seconds(15)) }
            }
            try await group.waitForAll()
        }
        #expect(daemon.count("initialize") == 1, "\(AcpmuxHeldLine.maxInFlight) calls at once sent \(daemon.count("initialize")) initialize")
        #expect(daemon.count("_acpmux/status") == AcpmuxHeldLine.maxInFlight)
    }

    /// A real drop (the daemon closed the connection): the next call connects again, once.
    @Test func aClosedLineReconnectsOnce() async throws {
        let daemon = try CountingDaemon()
        defer { daemon.stop() }
        for _ in 0..<5 { _ = try await AcpmuxStatusClient.status(socketPath: daemon.path, deadline: .seconds(15)) }
        daemon.hangUpAll()
        var answered = 0
        for _ in 0..<10 {
            // The first call after the close may race it and fail as closed; it never hangs.
            if (try? await AcpmuxStatusClient.status(socketPath: daemon.path, deadline: .seconds(15))) != nil { answered += 1 }
        }
        #expect(answered >= 9)
        #expect(daemon.count("initialize") == 2, "a dropped line reconnected \(daemon.count("initialize") - 1) times")
    }

    /// A call that hears nothing misses its deadline alone; the next call is answered (on a fresh
    /// line, as the silent one was given up).
    @Test func aHungCallDoesNotWedgeTheNext() async throws {
        let daemon = try CountingDaemon(firstStatusHangs: true)
        defer { daemon.stop() }
        await #expect(throws: AgentPaneDeadlineExceeded.self) {
            _ = try await AcpmuxStatusClient.status(socketPath: daemon.path, deadline: .seconds(3))
        }
        _ = try await AcpmuxStatusClient.status(socketPath: daemon.path, deadline: .seconds(15))
        #expect(daemon.count("initialize") <= 2)
    }

    @Test func shutdownStaysOneShot() async throws {
        let daemon = try CountingDaemon()
        defer { daemon.stop() }
        _ = try await AcpmuxStatusClient.status(socketPath: daemon.path, deadline: .seconds(15))
        _ = try await AcpmuxStatusClient.call(socketPath: daemon.path, method: "_acpmux/shutdown", deadline: .seconds(15))
        #expect(daemon.accepted == 2)
    }

    /// A unix socket that answers every request at once (the first status, with `firstStatusHangs`,
    /// never), counting methods and accepted connections.
    nonisolated final class CountingDaemon: Sendable {
        let path: String
        private let descriptor: Int32
        private let firstStatusHangs: Bool
        private struct State {
            var methods: [String] = []
            var clients: [Int32] = []
            var statusCalls = 0
        }
        private let state = Mutex(State())

        var accepted: Int { state.withLock { $0.clients.count } }
        func count(_ method: String) -> Int { state.withLock { $0.methods.filter { $0 == method }.count } }

        init(firstStatusHangs: Bool = false) throws {
            path = "/tmp/ahl-\(UUID().uuidString.prefix(8)).sock"
            self.firstStatusHangs = firstStatusHangs
            let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
            self.descriptor = descriptor
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let path = path
            withUnsafeMutableBytes(of: &address.sun_path) { buffer in
                buffer.copyBytes(from: path.utf8)
                buffer[path.utf8.count] = 0
            }
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            guard bound == 0, listen(descriptor, 64) == 0 else { throw POSIXError(.EADDRINUSE) }
            Thread.detachNewThread { [self] in
                while true {
                    let client = accept(descriptor, nil, nil)
                    guard client >= 0 else { return }
                    var noSigPipe: Int32 = 1
                    _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                    state.withLock { $0.clients.append(client) }
                    Thread.detachNewThread { self.serve(client) }
                }
            }
        }

        private func serve(_ client: Int32) {
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = recv(client, &chunk, chunk.count, 0)
                guard count > 0 else { return }
                buffer += Data(chunk[0..<count])
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let line = Data(buffer[buffer.startIndex..<newline])
                    buffer.removeSubrange(buffer.startIndex...newline)
                    guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                    let method = object["method"] as? String ?? ""
                    let hang = state.withLock { state in
                        state.methods.append(method)
                        guard method == "_acpmux/status" else { return false }
                        state.statusCalls += 1
                        return firstStatusHangs && state.statusCalls == 1
                    }
                    guard let id = (object["id"] as? NSNumber)?.intValue, !hang else { continue }
                    let result: [String: Any] = method == "_acpmux/status" ? ["pid": Int(getpid()), "build": "counting"] : [:]
                    guard var data = try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result])
                    else { continue }
                    data.append(0x0A)
                    _ = data.withUnsafeBytes { Darwin.send(client, $0.baseAddress, data.count, 0) }
                }
            }
        }

        /// Closes every accepted connection, as a daemon that went away does.
        func hangUpAll() {
            for client in state.withLock({ $0.clients }) { shutdown(client, SHUT_RDWR) }
        }

        func stop() {
            hangUpAll()
            shutdown(descriptor, SHUT_RDWR)
            close(descriptor)
            unlink(path)
        }
    }
}
