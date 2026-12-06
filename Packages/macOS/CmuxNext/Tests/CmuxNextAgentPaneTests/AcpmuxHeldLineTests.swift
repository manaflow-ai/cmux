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

    /// Calls at once share the line, and each gets its own reply though the daemon answers them
    /// out of order (each batch of 4 in reverse): replies are routed by id.
    @Test func concurrentCallsShareTheLine() async throws {
        let daemon = try CountingDaemon(reverseBatch: 4)
        defer { daemon.stop() }
        let mismatched = try await withThrowingTaskGroup(of: Bool.self) { group in
            for n in 0..<AcpmuxHeldLine.maxInFlight {
                group.addTask {
                    let reply = try await AcpmuxStatusClient.call(socketPath: daemon.path, method: CountingDaemon.echo,
                                                                  params: ["n": n], deadline: .seconds(15))
                    return (reply["n"] as? NSNumber)?.intValue != n
                }
            }
            return try await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
        #expect(mismatched == 0, "\(mismatched) calls got another call's reply")
        #expect(daemon.count("initialize") == 1, "\(AcpmuxHeldLine.maxInFlight) calls at once sent \(daemon.count("initialize")) initialize")
        #expect(daemon.count(CountingDaemon.echo) == AcpmuxHeldLine.maxInFlight)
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

    /// A call that hears nothing for longer than ``AcpmuxHeldLine/silentLine`` misses its deadline
    /// alone and retires the silent line: the next call is answered on a fresh one.
    @Test func aHungCallRetiresTheLine() async throws {
        let daemon = try CountingDaemon(firstStatusHangs: true)
        defer { daemon.stop() }
        await #expect(throws: AgentPaneDeadlineExceeded.self) {
            _ = try await AcpmuxStatusClient.status(socketPath: daemon.path, deadline: .seconds(3))
        }
        _ = try await AcpmuxStatusClient.status(socketPath: daemon.path, deadline: .seconds(15))
        _ = try await AcpmuxStatusClient.status(socketPath: daemon.path, deadline: .seconds(15))
        #expect(daemon.count("initialize") == 2, "the silent line was not retired")
        #expect(daemon.accepted == 2)
    }

    /// A call the daemon cut with `daemon.restarting` (retryable, `shutdown_drain.rs`) goes once
    /// more on a fresh line and is answered there.
    @Test func aRestartingReplyRetriesOnAFreshLine() async throws {
        let daemon = try CountingDaemon(firstStatusRestarting: true)
        defer { daemon.stop() }
        _ = try await AcpmuxStatusClient.status(socketPath: daemon.path, deadline: .seconds(15))
        _ = try await AcpmuxStatusClient.status(socketPath: daemon.path, deadline: .seconds(15))
        #expect(daemon.count("_acpmux/status") == 3)
        #expect(daemon.count("initialize") == 2)
        #expect(daemon.accepted == 2)
    }

    @Test func shutdownStaysOneShot() async throws {
        let daemon = try CountingDaemon()
        defer { daemon.stop() }
        _ = try await AcpmuxStatusClient.status(socketPath: daemon.path, deadline: .seconds(15))
        _ = try await AcpmuxStatusClient.call(socketPath: daemon.path, method: "_acpmux/shutdown", deadline: .seconds(15))
        #expect(daemon.accepted == 2)
    }

    /// A unix socket that answers every request at once, counting methods and accepted
    /// connections. With `firstStatusHangs` the first status is never answered; with
    /// `firstStatusRestarting` it is answered `daemon.restarting`; with `reverseBatch` each
    /// `reverseBatch` echo requests are held and answered last first.
    nonisolated final class CountingDaemon: Sendable {
        static let echo = "test/echo"
        let path: String
        private let descriptor: Int32
        private let firstStatusHangs: Bool
        private let firstStatusRestarting: Bool
        private let reverseBatch: Int
        private struct State {
            var methods: [String] = []
            var clients: [Int32] = []
            var accepted = 0
            var statusCalls = 0
            var held: [Data] = []
        }
        private let state = Mutex(State())

        var accepted: Int { state.withLock { $0.accepted } }
        func count(_ method: String) -> Int { state.withLock { $0.methods.filter { $0 == method }.count } }

        init(firstStatusHangs: Bool = false, firstStatusRestarting: Bool = false, reverseBatch: Int = 1) throws {
            path = "/tmp/ahl-\(UUID().uuidString.prefix(8)).sock"
            self.firstStatusHangs = firstStatusHangs
            self.firstStatusRestarting = firstStatusRestarting
            self.reverseBatch = reverseBatch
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
                    state.withLock {
                        $0.clients.append(client)
                        $0.accepted += 1
                    }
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
                    let (hang, restarting) = state.withLock { state in
                        state.methods.append(method)
                        guard method == "_acpmux/status" else { return (false, false) }
                        state.statusCalls += 1
                        return (firstStatusHangs && state.statusCalls == 1, firstStatusRestarting && state.statusCalls == 1)
                    }
                    guard let id = (object["id"] as? NSNumber)?.intValue, !hang else { continue }
                    var answer: [String: Any] = ["jsonrpc": "2.0", "id": id]
                    if restarting {
                        answer["error"] = ["code": -32000, "message": "acpmux is restarting",
                                           "data": ["errorKind": "daemon.restarting", "retryable": true]] as [String: Any]
                    } else if method == "_acpmux/status" {
                        answer["result"] = ["pid": Int(getpid()), "build": "counting"]
                    } else if method == Self.echo {
                        answer["result"] = ["n": (object["params"] as? [String: Any])?["n"] ?? -1]
                    } else {
                        answer["result"] = [String: Any]()
                    }
                    guard var data = try? JSONSerialization.data(withJSONObject: answer) else { continue }
                    data.append(0x0A)
                    let batch: [Data] = method == Self.echo && reverseBatch > 1
                        ? state.withLock { state in
                            state.held.append(data)
                            guard state.held.count >= reverseBatch else { return [] }
                            defer { state.held = [] }
                            return state.held.reversed()
                        }
                        : [data]
                    for data in batch { _ = data.withUnsafeBytes { Darwin.send(client, $0.baseAddress, data.count, 0) } }
                }
            }
        }

        /// Closes every accepted connection, as a daemon that went away does.
        func hangUpAll() {
            let clients = state.withLock { state in
                defer { state.clients = [] }
                return state.clients
            }
            for client in clients {
                shutdown(client, SHUT_RDWR)
                close(client)
            }
        }

        func stop() {
            hangUpAll()
            shutdown(descriptor, SHUT_RDWR)
            close(descriptor)
            unlink(path)
        }
    }
}
