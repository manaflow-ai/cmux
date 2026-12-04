import CmuxNextCloud
import CmuxNextCompat
import CmuxNextDaemon
import Foundation
import Testing

/// Covers ``CloudAgentPrewarm/sendTrustingCopy(sourceTrusted:surface:endpoint:ownerLink:permissionMode:credentials:)``
/// and ``CloudStartTrustBeside/trustAndPrewarm(_:early:cwd:trusted:surface:endpoint:ownerLink:permissionMode:sameAccount:read:log:)``
/// across:
/// - `trusted: true` (single combined RPC, no fallback `agent-session-trust`),
/// - `sourceTrusted: false` (never sends `trust_copied`),
/// - older daemon (missing `agent-session-prewarm-trust-v1`, or `trusted` absent in reply -> falls back to `agent-session-trust`),
/// - thrown error during `sendTrustingCopy` (falls back to `agent-session-trust`),
/// - account change after `early` prefetched a credential (discards cached credential), and
/// - single-flight fallback awaiting an in-flight ``CloudStartTrustBeside/EarlyCredential`` instead of reading twice.
@Suite(.timeLimit(.minutes(1)))
@MainActor
struct CloudStartTrustBesideTests {
    private enum PrewarmReply: Sendable {
        case accepted(trusted: Bool?)
        case refused
    }

    private nonisolated final class FakePrewarmDaemon: @unchecked Sendable { // fd is written once in init and closed once in stop
        let path: String
        private let descriptor: Int32
        private let prewarmReply: PrewarmReply
        private let recorded = Mutex<[Data]>([])
        private let clients = Mutex<[Int32]>([])

        var frames: [[String: Any]] {
            recorded.withLock { $0 }.compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }

        func commands(_ name: String) -> [[String: Any]] {
            frames.filter { $0["cmd"] as? String == name }
        }

        init(capabilities: [String], prewarmReply: PrewarmReply) throws {
            self.prewarmReply = prewarmReply
            path = FileManager.default.temporaryDirectory
                .appendingPathComponent("ctb-\(UUID().uuidString.prefix(8)).sock").path
            descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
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
            guard bound == 0, listen(descriptor, 8) == 0 else { throw POSIXError(.EADDRINUSE) }
            let caps = capabilities
            Thread.detachNewThread { [self] in
                while true {
                    let client = accept(descriptor, nil, nil)
                    guard client >= 0 else { return }
                    self.clients.withLock { $0.append(client) }
                    Thread.detachNewThread { self.serve(client, capabilities: caps) }
                }
            }
        }

        private func serve(_ client: Int32, capabilities: [String]) {
            defer { close(client) }
            let identity: [String: Any] = ["app": "cmux-tui", "protocol": 12, "generation": "boot-1", "capabilities": capabilities]
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = recv(client, &chunk, chunk.count, 0)
                guard count > 0 else { return }
                buffer += Data(chunk[0..<count])
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let line = Data(buffer[buffer.startIndex..<newline])
                    buffer.removeSubrange(buffer.startIndex...newline)
                    guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let id = object["id"] else { continue }
                    recorded.withLock { $0.append(line) }
                    let cmd = object["cmd"] as? String
                    let response: [String: Any]
                    if cmd == "identify" {
                        response = ["id": id, "ok": true, "data": identity]
                    } else if cmd == "agent-session-prewarm" {
                        switch prewarmReply {
                        case .accepted(let trusted):
                            var data: [String: Any] = ["accepted": true]
                            if let trusted { data["trusted"] = trusted }
                            response = ["id": id, "ok": true, "data": data]
                        case .refused:
                            response = ["id": id, "ok": false, "code": "agent_session.refused", "error": "refused"]
                        }
                    } else {
                        response = ["id": id, "ok": true, "data": [:]]
                    }
                    guard var reply = try? JSONSerialization.data(withJSONObject: response) else { continue }
                    reply.append(0x0A)
                    _ = reply.withUnsafeBytes { send(client, $0.baseAddress, reply.count, 0) }
                }
            }
        }

        func stop() {
            for client in clients.withLock({ $0 }) { shutdown(client, SHUT_RDWR) }
            shutdown(descriptor, SHUT_RDWR)
            close(descriptor)
            unlink(path)
        }
    }

    private static let baseCapabilities = [
        "agent-session-attach-v1",
        "agent-session-start-v1",
        DaemonCapability.agentSessionStartVMKind.rawValue,
        "agent-session-trust-v1",
        DaemonCapability.agentSessionTrustVMKind.rawValue,
        AgentSessionAttachClient.prewarmCapability,
    ]

    private static let fullCapabilities = baseCapabilities + [AgentSessionAttachClient.prewarmTrustCapability]

    private static func prewarm() throws -> CloudAgentPrewarm {
        try #require(CloudAgentPrewarm(cwd: "/home/cmux/work/app", harness: "claude", model: nil, mode: nil, served: true))
    }

    private static let ownerLink: AgentSessionAttachClient.OwnerLink = { 7 }

    @Test func sendTrustingCopyCoversTrustedAbsentErrorSourceGuardAndCapabilityGate() async throws {
        let prewarm = try Self.prewarm()

        // 1. trusted: true on a daemon serving prewarmTrustCapability -> sends trust_copied and answers trusted: true.
        let trustedDaemon = try FakePrewarmDaemon(capabilities: Self.fullCapabilities, prewarmReply: .accepted(trusted: true))
        defer { trustedDaemon.stop() }
        let trusted = await prewarm.sendTrustingCopy(sourceTrusted: true, surface: 1, endpoint: { DaemonEndpoint(socketPath: trustedDaemon.path) }, ownerLink: Self.ownerLink, permissionMode: nil, credentials: nil)
        #expect(trusted.trusted)
        #expect(trusted.outcome == "accepted, folder trusted")
        #expect(trustedDaemon.commands("agent-session-prewarm").first?["trust_copied"] as? Bool == true)

        // 2. sourceTrusted: false -> never sends trust_copied and answers trusted: false.
        let untrustedDaemon = try FakePrewarmDaemon(capabilities: Self.fullCapabilities, prewarmReply: .accepted(trusted: true))
        defer { untrustedDaemon.stop() }
        let untrusted = await prewarm.sendTrustingCopy(sourceTrusted: false, surface: 1, endpoint: { DaemonEndpoint(socketPath: untrustedDaemon.path) }, ownerLink: Self.ownerLink, permissionMode: nil, credentials: nil)
        #expect(!untrusted.trusted)
        #expect(untrustedDaemon.commands("agent-session-prewarm").first?["trust_copied"] == nil)

        // 3. Older daemon lacking prewarmTrustCapability -> client withholds trust_copied and answers trusted: false.
        let olderDaemon = try FakePrewarmDaemon(capabilities: Self.baseCapabilities, prewarmReply: .accepted(trusted: true))
        defer { olderDaemon.stop() }
        let older = await prewarm.sendTrustingCopy(sourceTrusted: true, surface: 1, endpoint: { DaemonEndpoint(socketPath: olderDaemon.path) }, ownerLink: Self.ownerLink, permissionMode: nil, credentials: nil)
        #expect(!older.trusted)
        #expect(olderDaemon.commands("agent-session-prewarm").first?["trust_copied"] == nil)

        // 4. Daemon replies without `trusted` -> answers trusted: false so caller falls back to trustCopiedFolder.
        let absentDaemon = try FakePrewarmDaemon(capabilities: Self.fullCapabilities, prewarmReply: .accepted(trusted: nil))
        defer { absentDaemon.stop() }
        let absent = await prewarm.sendTrustingCopy(sourceTrusted: true, surface: 1, endpoint: { DaemonEndpoint(socketPath: absentDaemon.path) }, ownerLink: Self.ownerLink, permissionMode: nil, credentials: nil)
        #expect(!absent.trusted)
        #expect(absent.outcome == "accepted, folder trust left to the start")

        // 5. Thrown error (refused) -> answers trusted: false and "not sent (...)".
        let failingDaemon = try FakePrewarmDaemon(capabilities: Self.fullCapabilities, prewarmReply: .refused)
        defer { failingDaemon.stop() }
        let failed = await prewarm.sendTrustingCopy(sourceTrusted: true, surface: 1, endpoint: { DaemonEndpoint(socketPath: failingDaemon.path) }, ownerLink: Self.ownerLink, permissionMode: nil, credentials: nil)
        #expect(!failed.trusted)
        #expect(failed.outcome.hasPrefix("not sent ("))
    }

    @Test func trustAndPrewarmUsesOneCallWhenTrustedAndFallsBackOnAbsentOrError() async throws {
        let prewarm = try Self.prewarm()

        // One call when daemon reports trusted: true — no separate agent-session-trust RPC.
        let oneCallDaemon = try FakePrewarmDaemon(capabilities: Self.fullCapabilities, prewarmReply: .accepted(trusted: true))
        defer { oneCallDaemon.stop() }
        let ready = CloudStartTrustBeside.EarlyCredential { nil }
        while ready.result == nil { await Task.yield() }
        await CloudStartTrustBeside.trustAndPrewarm(prewarm, early: ready, cwd: prewarm.cwd, trusted: true, surface: 1,
                                                    endpoint: { DaemonEndpoint(socketPath: oneCallDaemon.path) }, ownerLink: Self.ownerLink,
                                                    permissionMode: nil, read: { nil }, log: { _ in })
        #expect(oneCallDaemon.commands("agent-session-prewarm").count == 1)
        #expect(oneCallDaemon.commands("agent-session-trust").isEmpty)

        // Falls back to agent-session-trust when `trusted` is absent or prewarm throws.
        for reply in [PrewarmReply.accepted(trusted: nil), PrewarmReply.refused] {
            let daemon = try FakePrewarmDaemon(capabilities: Self.fullCapabilities, prewarmReply: reply)
            defer { daemon.stop() }
            let early = CloudStartTrustBeside.EarlyCredential { nil }
            while early.result == nil { await Task.yield() }
            await CloudStartTrustBeside.trustAndPrewarm(prewarm, early: early, cwd: prewarm.cwd, trusted: true, surface: 1,
                                                        endpoint: { DaemonEndpoint(socketPath: daemon.path) }, ownerLink: Self.ownerLink,
                                                        permissionMode: nil, read: { nil }, log: { _ in })
            #expect(daemon.commands("agent-session-trust").count == 1, "must fall back to trustCopiedFolder for \(reply)")
        }
    }

    @Test func trustAndPrewarmRevalidatesAccountBeforeUsingEarlyCredential() async throws {
        let prewarm = try Self.prewarm()
        let daemon = try FakePrewarmDaemon(capabilities: Self.fullCapabilities, prewarmReply: .accepted(trusted: true))
        defer { daemon.stop() }

        let early = CloudStartTrustBeside.EarlyCredential {
            CloudAgentPrewarm.Credential(env: ["ANTHROPIC_API_KEY": "sk-test"], endpoint: nil, harness: "claude", model: nil, connection: "saved-key:abc")
        }
        while early.result == nil { await Task.yield() }

        let fallbackReads = Mutex<Int>(0)
        let logDone = Mutex<String?>(nil)
        await CloudStartTrustBeside.trustAndPrewarm(prewarm, early: early, cwd: prewarm.cwd, trusted: true, surface: 1,
                                                    endpoint: { DaemonEndpoint(socketPath: daemon.path) }, ownerLink: Self.ownerLink,
                                                    permissionMode: nil, sameAccount: { false },
                                                    read: { fallbackReads.withLock { $0 += 1 }; return nil },
                                                    log: { msg in logDone.withLock { $0 = msg } })
        for _ in 0..<50 where logDone.withLock({ $0 }) == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(daemon.commands("agent-session-prewarm").isEmpty, "stale early credential must not be sent after account change")
        #expect(fallbackReads.withLock { $0 } == 0)
        #expect(logDone.withLock { $0 }?.hasPrefix("credential unavailable") == true)
    }

    @Test func trustAndPrewarmFallbackAwaitsInFlightEarlyCredentialSingleFlight() async throws {
        let prewarm = try Self.prewarm()
        let daemon = try FakePrewarmDaemon(capabilities: Self.fullCapabilities, prewarmReply: .accepted(trusted: true))
        defer { daemon.stop() }

        @MainActor final class Gate {
            var continuation: CheckedContinuation<Void, Never>?
            var started = false
            var reads = 0
            func read() async -> CloudAgentPrewarm.Credential? {
                reads += 1
                started = true
                await withCheckedContinuation { continuation = $0 }
                return nil
            }
            func finish() { continuation?.resume(); continuation = nil }
        }
        let gate = Gate()
        let early = CloudStartTrustBeside.EarlyCredential { await gate.read() }
        while !gate.started { await Task.yield() }

        let fallbackReads = Mutex<Int>(0)
        let logDone = Mutex<String?>(nil)
        await CloudStartTrustBeside.trustAndPrewarm(prewarm, early: early, cwd: prewarm.cwd, trusted: true, surface: 1,
                                                    endpoint: { DaemonEndpoint(socketPath: daemon.path) }, ownerLink: Self.ownerLink,
                                                    permissionMode: nil, sameAccount: { true },
                                                    read: { fallbackReads.withLock { $0 += 1 }; return nil },
                                                    log: { msg in logDone.withLock { $0 = msg } })
        // Mimic `defer { early?.cancel() }` in CloudStartChat.openUploaded: must not cancel the detached in-flight read.
        early.cancel()
        gate.finish()
        for _ in 0..<100 where logDone.withLock({ $0 }) == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(gate.reads == 1)
        #expect(fallbackReads.withLock { $0 } == 0, "fallback must await in-flight early read instead of calling read() again")
        #expect(daemon.commands("agent-session-trust").count == 1)
        #expect(daemon.commands("agent-session-prewarm").count == 1)
    }

    @Test func earlyPrewarmSendsWorkspaceKeyBeforeOpenAndSkipsPostOpenTrust() async throws {
        let prewarm = try Self.prewarm()
        let earlyCaps = Self.fullCapabilities + [AgentSessionAttachClient.prewarmEarlyCapability]
        let daemon = try FakePrewarmDaemon(capabilities: earlyCaps, prewarmReply: .accepted(trusted: true))
        defer { daemon.stop() }
        let workspaceKey = "11111111-2222-3333-4444-555555555555"

        let logged = Mutex<[String]>([])
        let early = CloudStartTrustBeside.begin(prewarm, workspaceKey: workspaceKey, trusted: true,
                                                supports: { earlyCaps.contains($0) },
                                                endpoint: { DaemonEndpoint(socketPath: daemon.path) }, ownerLink: Self.ownerLink,
                                                permissionMode: nil, sameAccount: { true }, read: { nil },
                                                log: { msg in logged.withLock { $0.append(msg) } })
        defer { early?.cancel() }
        #expect(early != nil)
        // Wait for the early prewarm to reach the daemon BEFORE finish() (simulating workspace open overlap).
        for _ in 0..<100 where daemon.commands("agent-session-prewarm").isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        let sent = try #require(daemon.commands("agent-session-prewarm").first)
        #expect(sent["workspace_key"] as? String == workspaceKey)
        #expect(sent["surface"] == nil)
        #expect(sent["trust_copied"] as? Bool == true)

        await CloudStartTrustBeside.finish(early, prewarm: prewarm, cwd: prewarm.cwd, trusted: true, surface: 9,
                                           endpoint: { DaemonEndpoint(socketPath: daemon.path) }, ownerLink: Self.ownerLink,
                                           permissionMode: nil, sameAccount: { true }, read: { nil },
                                           log: { msg in logged.withLock { $0.append(msg) } })
        #expect(daemon.commands("agent-session-trust").isEmpty, "early prewarm already recorded trust")
        #expect(daemon.commands("agent-session-prewarm").count == 1)
        #expect(logged.withLock { $0 }.contains { $0.contains("early") })
    }

    @Test func earlyPrewarmFallsBackToTrustAndSurfacePrewarmAndDetachesNonBlockingWhenUntrusted() async throws {
        let prewarm = try Self.prewarm()
        let earlyCaps = Self.fullCapabilities + [AgentSessionAttachClient.prewarmEarlyCapability]

        // 1. Trusted copy where early prewarm is refused -> finish() falls back to agent-session-trust and surface-based prewarm.
        let refusedDaemon = try FakePrewarmDaemon(capabilities: earlyCaps, prewarmReply: .refused)
        defer { refusedDaemon.stop() }
        let refusedKey = "22222222-2222-3333-4444-555555555555"
        let refusedEarly = CloudStartTrustBeside.begin(prewarm, workspaceKey: refusedKey, trusted: true,
                                                       supports: { earlyCaps.contains($0) },
                                                       endpoint: { DaemonEndpoint(socketPath: refusedDaemon.path) }, ownerLink: Self.ownerLink,
                                                       permissionMode: nil, sameAccount: { true }, read: { nil }, log: { _ in })
        defer { refusedEarly?.cancel() }
        await CloudStartTrustBeside.finish(refusedEarly, prewarm: prewarm, cwd: prewarm.cwd, trusted: true, surface: 9,
                                           endpoint: { DaemonEndpoint(socketPath: refusedDaemon.path) }, ownerLink: Self.ownerLink,
                                           permissionMode: nil, sameAccount: { true }, read: { nil }, log: { _ in })
        #expect(refusedDaemon.commands("agent-session-trust").count == 1)
        for _ in 0..<100 where refusedDaemon.commands("agent-session-prewarm").count < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let fallback = try #require(refusedDaemon.commands("agent-session-prewarm").last)
        #expect(fallback["surface"] as? Int == 9)
        #expect(fallback["workspace_key"] == nil)

        // 2. Untrusted folder (trusted: false) -> finish() returns BEFORE the held early prewarm completes, without sending trust_copied.
        let untrustedDaemon = try FakePrewarmDaemon(capabilities: earlyCaps, prewarmReply: .accepted(trusted: false))
        defer { untrustedDaemon.stop() }
        let untrustedKey = "33333333-2222-3333-4444-555555555555"
        @MainActor final class ReadGate {
            var continuation: CheckedContinuation<Void, Never>?
            var entered = false
            func wait() async -> CloudAgentPrewarm.Credential? {
                entered = true
                await withCheckedContinuation { continuation = $0 }
                return nil
            }
            func release() { continuation?.resume(); continuation = nil }
        }
        let gate = ReadGate()
        let untrustedEarly = CloudStartTrustBeside.begin(prewarm, workspaceKey: untrustedKey, trusted: false,
                                                         supports: { earlyCaps.contains($0) },
                                                         endpoint: { DaemonEndpoint(socketPath: untrustedDaemon.path) }, ownerLink: Self.ownerLink,
                                                         permissionMode: nil, sameAccount: { true }, read: { await gate.wait() }, log: { _ in })
        while !gate.entered { await Task.yield() }
        await CloudStartTrustBeside.finish(untrustedEarly, prewarm: prewarm, cwd: prewarm.cwd, trusted: false, surface: 9,
                                           endpoint: { DaemonEndpoint(socketPath: untrustedDaemon.path) }, ownerLink: Self.ownerLink,
                                           permissionMode: nil, sameAccount: { true }, read: { nil }, log: { _ in })
        // Prove finish() returned before the early prewarm was answered, and cancel() does not kill the detached task.
        #expect(untrustedDaemon.commands("agent-session-prewarm").isEmpty, "finish() must not wait on untrusted early prewarm")
        untrustedEarly?.cancel()
        gate.release()
        for _ in 0..<100 where untrustedDaemon.commands("agent-session-prewarm").isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        let sent = try #require(untrustedDaemon.commands("agent-session-prewarm").first)
        #expect(sent["workspace_key"] as? String == untrustedKey)
        #expect(sent["trust_copied"] == nil)
        #expect(untrustedDaemon.commands("agent-session-trust").isEmpty)

        // 3. Untrusted folder where early prewarm is refused -> detached watcher still falls back to surface-based prewarm.
        let untrustedRefused = try FakePrewarmDaemon(capabilities: earlyCaps, prewarmReply: .refused)
        defer { untrustedRefused.stop() }
        let untrustedRefusedKey = "44444444-2222-3333-4444-555555555555"
        let untrustedRefusedEarly = CloudStartTrustBeside.begin(prewarm, workspaceKey: untrustedRefusedKey, trusted: false,
                                                                supports: { earlyCaps.contains($0) },
                                                                endpoint: { DaemonEndpoint(socketPath: untrustedRefused.path) }, ownerLink: Self.ownerLink,
                                                                permissionMode: nil, sameAccount: { true }, read: { nil }, log: { _ in })
        await CloudStartTrustBeside.finish(untrustedRefusedEarly, prewarm: prewarm, cwd: prewarm.cwd, trusted: false, surface: 9,
                                           endpoint: { DaemonEndpoint(socketPath: untrustedRefused.path) }, ownerLink: Self.ownerLink,
                                           permissionMode: nil, sameAccount: { true }, read: { nil }, log: { _ in })
        for _ in 0..<100 where untrustedRefused.commands("agent-session-prewarm").count < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let untrustedFallback = try #require(untrustedRefused.commands("agent-session-prewarm").last)
        #expect(untrustedFallback["surface"] as? Int == 9)
        #expect(untrustedFallback["workspace_key"] == nil)
    }

    @Test func earlyCredentialPrefetchesForHomeAndRepoAndSkipsDuplicatePrewarmWithoutTrustCap() async throws {
        let prewarms = [
            try #require(CloudAgentPrewarm(cwd: nil, harness: "claude", model: nil, mode: nil, served: true, servesChatFolder: true)),
            try #require(CloudAgentPrewarm(cwd: "/home/cmux/work/app", harness: "claude", model: nil, mode: nil, served: true)),
        ]
        for prewarm in prewarms {
            let reads = Mutex<Int>(0)
            let early = CloudStartTrustBeside.early(prewarm, trusted: false, supports: { _ in false }) {
                reads.withLock { $0 += 1 }
                return nil
            }
            let started = try #require(early, "early credential prefetch must run for home and repo prewarms")
            #expect(!started.canTrustCopy)
            _ = try await started.value()
            #expect(reads.withLock { $0 } == 1)
        }
        #expect(CloudStartTrustBeside.early(nil, trusted: false, supports: { _ in true }) { nil } == nil)

        // Older daemon without prewarmTrustCapability: trusted start prefetches credentials but must not send a prewarm before trust.
        let folderPrewarm = try Self.prewarm()
        let olderDaemon = try FakePrewarmDaemon(capabilities: Self.baseCapabilities, prewarmReply: .accepted(trusted: nil))
        defer { olderDaemon.stop() }
        let early = try #require(CloudStartTrustBeside.early(folderPrewarm, trusted: true, supports: { Self.baseCapabilities.contains($0) }) { nil })
        #expect(!early.canTrustCopy)
        while early.result == nil { await Task.yield() }
        let done = Mutex<String?>(nil)
        await CloudStartTrustBeside.trustAndPrewarm(folderPrewarm, early: early, cwd: folderPrewarm.cwd, trusted: true, surface: 1,
                                                    endpoint: { DaemonEndpoint(socketPath: olderDaemon.path) }, ownerLink: Self.ownerLink,
                                                    permissionMode: nil, read: { nil }, log: { msg in done.withLock { $0 = msg } })
        for _ in 0..<100 where done.withLock({ $0 }) == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(olderDaemon.commands("agent-session-trust").count == 1)
        #expect(olderDaemon.commands("agent-session-prewarm").count == 1, "must not send a duplicate prewarm before trustCopiedFolder")
    }
}
