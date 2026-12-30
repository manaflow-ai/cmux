import Foundation
import Testing
@testable import CmuxNextAgentPane

/// Regression coverage for the local `cmux NIGHTLY` acpmux IPC connection storm:
/// 1. `AcpmuxPersonKey.alreadyDelivered` + `enrollOutcome` skip redundant `_acpmux/person_enroll`
///    calls for the same live daemon process (pid + start time + audit token) while still enrolling
///    on daemon restart or explicit `force: true`.
/// 2. `AgentPanePeerApprover.registerNow` registers `_acpmux/mac_approver_set` once per live daemon
///    instance and re-registers when the daemon restarts or a prior attempt failed.
/// 3. `AcpmuxStatusClient.webModesReader` shares the host-provided `AcpmuxStatusPool` across panes
///    and `AcpmuxHost.lookupStatus` reuses the same pool across lookups (one `initialize` instead
///    of one fresh Unix socket per pane/lookup).
@Suite("Acpmux connect storm deduplication")
struct AcpmuxConnectStormTests {
    @Test @MainActor func peerApproverRegistersOncePerLiveDaemonProcessAndReregistersOnRestart() async throws {
        let approver = AgentPanePeerApprover(key: AcpmuxMacApprover(keychainService: nil))
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-approver-\(UUID().uuidString)")
        let env = AcpmuxEnvironment(executable: URL(fileURLWithPath: "/usr/bin/true"),
                                    home: home,
                                    socketPath: home.appendingPathComponent("acpmux.sock").path,
                                    daemonArguments: [],
                                    childEnvironment: [:])
        let daemonA = AcpmuxDaemonStop.Daemon(pid: 4242, startSeconds: 100, startMicroseconds: 0, token: audit_token_t(val: (0, 0, 0, 0, 0, 4242, 0, 1)))
        let daemonAReused = AcpmuxDaemonStop.Daemon(pid: 4242, startSeconds: 200, startMicroseconds: 0, token: audit_token_t(val: (0, 0, 0, 0, 0, 4242, 0, 2)))

        final class State { var sentCount = 0; var acceptNext = false }
        let state = State()
        let send: @MainActor (AcpmuxEnvironment, (id: String, publicKey: String), String) async -> Bool = { _, _, _ in
            state.sentCount += 1
            return state.acceptNext
        }

        // A failed attempt is not cached: the next connect retries.
        await approver.registerNow(env, daemonPid: 4242, processLookup: { _ in daemonA }, sendApprover: send)
        #expect(state.sentCount == 1)

        // First accepted registration for (pid=4242, daemonA) is cached.
        state.acceptNext = true
        await approver.registerNow(env, daemonPid: 4242, processLookup: { _ in daemonA }, sendApprover: send)
        #expect(state.sentCount == 2)

        // Repeated connects to the exact same live daemon instance send zero RPCs.
        for _ in 0..<5 {
            await approver.registerNow(env, daemonPid: 4242, processLookup: { _ in daemonA }, sendApprover: send)
        }
        #expect(state.sentCount == 2)

        // A restarted daemon (even reusing the same pid with a new kernel start time/audit token) re-registers.
        await approver.registerNow(env, daemonPid: 4242, processLookup: { _ in daemonAReused }, sendApprover: send)
        #expect(state.sentCount == 3)

        // And a different pid also re-registers.
        await approver.registerNow(env, daemonPid: 5555, processLookup: { _ in daemonA }, sendApprover: send)
        #expect(state.sentCount == 4)
    }

    @Test func personKeyAlreadyDeliveredChecksPidAndKernelProcess() async throws {
        let socket = "/tmp/cmux-person-key-\(UUID().uuidString).sock"
        let pid = getpid()
        let live = try #require(AcpmuxDaemonStop.kernelProcess(pid: pid))
        let other = AcpmuxDaemonStop.Daemon(pid: pid, startSeconds: live.startSeconds + 10,
                                            startMicroseconds: live.startMicroseconds, token: live.token)

        // Never delivered yet.
        #expect(!AcpmuxPersonKey.alreadyDelivered(socketPath: socket, pid: pid, process: { _ in live }))

        // Enroll against a live local Unix socket server (pid == getpid()) so it succeeds once,
        // then verify a second enrollOutcome with the same pid short-circuits with zero extra calls.
        let dir = URL(fileURLWithPath: "/tmp/ce-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let sockPath = dir.appendingPathComponent("a.sock").path
        let exePath = try #require(AcpmuxServerPeer.executablePath(pid: pid))
        let server = try AcpmuxEnrollEchoServer(socketPath: sockPath)
        defer { server.stop() }
        let env = AcpmuxEnvironment(executable: URL(fileURLWithPath: exePath), home: dir, socketPath: sockPath,
                                    daemonArguments: [], childEnvironment: [:])
        let status = AcpmuxStatus(["pid": Int(pid)])

        let first = await AcpmuxPersonKey.enrollOutcome(status, environment: env, mayHandOff: false, retryDelays: [])
        #expect(first == .delivered)
        #expect(server.enrollCalls == 1)
        #expect(AcpmuxPersonKey.alreadyDelivered(socketPath: sockPath, pid: pid, process: { _ in live }))
        #expect(!AcpmuxPersonKey.alreadyDelivered(socketPath: sockPath, pid: pid, process: { _ in other }))
        #expect(!AcpmuxPersonKey.alreadyDelivered(socketPath: sockPath, pid: pid + 1, process: { _ in live }))

        // Second and third handshakes for the exact same running daemon skip `_acpmux/person_enroll`.
        let second = await AcpmuxPersonKey.enrollOutcome(status, environment: env, mayHandOff: false, retryDelays: [])
        let third = await AcpmuxPersonKey.enrollOutcome(status, environment: env, mayHandOff: false, retryDelays: [])
        #expect(second == .delivered)
        #expect(third == .delivered)
        #expect(server.enrollCalls == 1)

        // Explicit `force: true` (recovery after proof refusal) still sends `_acpmux/person_enroll`.
        let forced = await AcpmuxPersonKey.enrollOutcome(status, environment: env, mayHandOff: false, retryDelays: [], force: true)
        #expect(forced == .delivered)
        #expect(server.enrollCalls == 2)
    }

    @Test @MainActor func sharedStatusPoolReusesOneConnectionAcrossPanesAndLookups() async throws {
        nonisolated final class FakeTransport: AcpmuxRPCTransport, @unchecked Sendable {
            private let onSend: @Sendable (String) -> Data
            private var queued: [Data] = []
            init(onSend: @escaping @Sendable (String) -> Data) { self.onSend = onSend }
            func start() async throws {}
            func send(_ data: Data) async throws {
                let text = String(decoding: data, as: UTF8.self)
                for line in text.split(separator: "\n") {
                    queued.append(onSend(String(line)))
                }
            }
            func receive() async throws -> Data? {
                queued.isEmpty ? nil : queued.removeFirst()
            }
        }

        nonisolated final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            private var opens = 0
            private var methods: [String] = []
            func recordOpen() { lock.withLock { opens += 1 } }
            func recordMethod(_ m: String) { lock.withLock { methods.append(m) } }
            func snapshot() -> (Int, [String]) { lock.withLock { (opens, methods) } }
        }
        let recorder = Recorder()
        let pool = AcpmuxStatusPool(idleTimeout: .seconds(60)) { _ in
            recorder.recordOpen()
            let transport = FakeTransport { line in
                guard let data = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let id = obj["id"] as? Int,
                      let method = obj["method"] as? String else { return Data() }
                recorder.recordMethod(method)
                let reply: [String: Any]
                switch method {
                case "initialize":
                    reply = ["jsonrpc": "2.0", "id": id, "result": ["protocolVersion": 1]]
                case "_acpmux/status":
                    reply = ["jsonrpc": "2.0", "id": id, "result": ["webUrl": "http://127.0.0.1:9999/?token=abc", "pid": 123]]
                case "_acpmux/web_modes":
                    reply = ["jsonrpc": "2.0", "id": id, "result": ["modeFields": ["mode"], "freeConfigIds": ["model"]]]
                default:
                    reply = ["jsonrpc": "2.0", "id": id, "result": [:]]
                }
                return (try? JSONSerialization.data(withJSONObject: reply)).map { $0 + Data([0x0A]) } ?? Data()
            }
            return AcpmuxStatusPool.ManagedTransport(transport: transport, close: {})
        }

        // Simulate 3 lookups + 6 pane web_modes queries all sharing the host pool.
        let sock = "/tmp/shared-pool-\(UUID().uuidString).sock"
        for _ in 0..<3 {
            let status = try await AcpmuxHost.lookupStatus(socketPath: sock, pool: pool)
            #expect(status.pid == 123)
        }
        for _ in 0..<6 {
            let host = AcpmuxStatusClient.hostWebModesReader(socketPath: sock, pool: pool)
            let reader = AcpmuxStatusClient.webModesReader(socketPath: { sock }, hostReader: { host })
            let modes = await reader(nil, nil, nil)
            #expect(modes?.modeFields == ["mode"])
        }

        let (totalOpens, recordedMethods) = recorder.snapshot()

        #expect(totalOpens == 1, "expected 1 pooled socket across 3 lookups + 6 panes, got \(totalOpens)")
        #expect(recordedMethods.filter { $0 == "initialize" }.count == 1)
        #expect(recordedMethods.filter { $0 == "_acpmux/status" }.count == 3)
        #expect(recordedMethods.filter { $0 == "_acpmux/web_modes" }.count == 6)
    }
}

/// Minimal Unix-socket JSON-RPC server for `person_enroll` deduplication tests.
private nonisolated final class AcpmuxEnrollEchoServer: @unchecked Sendable {
    private let fd: Int32
    private let lock = NSLock()
    private var stopped = false
    private var _enrollCalls = 0
    var enrollCalls: Int { lock.withLock { _enrollCalls } }

    init(socketPath: String) throws {
        fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            socketPath.utf8.prefix(buf.count - 1).enumerated().forEach { buf[$0.offset] = $0.element }
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, len) }
        }
        guard rc == 0, Darwin.listen(fd, 8) == 0 else {
            Darwin.close(fd)
            throw POSIXError(.EIO)
        }
        let serverFd = fd
        DispatchQueue.global().async { [weak self] in
            while let self, !self.lock.withLock({ self.stopped }) {
                let client = Darwin.accept(serverFd, nil, nil)
                if client < 0 { break }
                self.serve(client)
                Darwin.close(client)
            }
        }
    }

    private func serve(_ client: Int32) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(client, &chunk, chunk.count)
            if n <= 0 { break }
            buffer.append(contentsOf: chunk[0..<n])
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<nl])
                buffer.removeSubrange(buffer.startIndex...nl)
                guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let id = obj["id"] as? Int,
                      let method = obj["method"] as? String else { continue }
                if method == "_acpmux/person_enroll" {
                    lock.withLock { _enrollCalls += 1 }
                }
                let reply: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": ["ok": true]]
                if let out = try? JSONSerialization.data(withJSONObject: reply) {
                    var framed = out
                    framed.append(0x0A)
                    _ = framed.withUnsafeBytes { Darwin.write(client, $0.baseAddress, $0.count) }
                }
            }
        }
    }

    func stop() {
        lock.withLock { stopped = true }
        Darwin.shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
    }
}
