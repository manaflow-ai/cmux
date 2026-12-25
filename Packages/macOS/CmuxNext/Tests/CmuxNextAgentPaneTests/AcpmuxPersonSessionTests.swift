import Foundation
import Testing
@testable import CmuxNextAgentPane

@MainActor @Suite struct AcpmuxPersonSessionTests {
    @MainActor final class FakeLine: AcpmuxPersonSessionLine {
        var isClosed = false
        var isPerson: Bool
        var capabilities: Set<String>
        var lastError: String?
        var lastErrorCode: Int?
        var lastErrorReason: String?
        var notPersonReason: AcpmuxPersonLine.NotPerson?
        var foreignPeerPath: String?
        var clearDeadlineCount = 0
        var closeCount = 0
        var calls: [(method: String, gated: Bool, deadline: Duration?)] = []
        var handler: ((FakeLine, String, [String: Any]) async -> [String: Any]?)?

        init(isPerson: Bool = true, capabilities: Set<String> = ["read-grants-v1", "machine-consent-v1"]) {
            self.isPerson = isPerson
            self.capabilities = capabilities
        }

        func clearDeadline() {
            clearDeadlineCount += 1
        }

        func call(_ method: String, _ params: [String: Any],
                  through gate: (@Sendable (() -> Void) -> Bool)?,
                  deadline: Duration?) async -> [String: Any]? {
            calls.append((method, gate != nil, deadline))
            guard !isClosed else { return nil }
            lastError = nil
            lastErrorCode = nil
            lastErrorReason = nil
            if let handler { return await handler(self, method, params) }
            return ["ok": true]
        }

        func pending(of session: String) async -> [[String: Any]] { [] }
        func ownPending(of session: String, chiefHomeID: String?) async -> [[String: Any]] { [] }

        func close() {
            guard !isClosed else { return }
            isClosed = true
            closeCount += 1
        }
    }

    private func env(_ name: String = "a") -> AcpmuxEnvironment {
        let home = URL(fileURLWithPath: "/tmp/acpmux-person-session-\(name)", isDirectory: true)
        return AcpmuxEnvironment(
            executable: URL(fileURLWithPath: "/usr/bin/true"),
            home: home,
            socketPath: home.appending(path: "acpmux.sock").path,
            daemonArguments: [],
            childEnvironment: [:]
        )
    }

    @Test func reusesOneProvenConnectionAcrossRepeatedCalls() async throws {
        var opened: [FakeLine] = []
        let session = AcpmuxPersonSession(idleTimeout: .seconds(60)) { _, _, _, _ in
            let line = FakeLine()
            opened.append(line)
            return .success(line)
        }
        let environment = env("reuse")
        for index in 0..<5 {
            let lease = try #require(await session.open(environment))
            let reply = await lease.call("_acpmux/read_grants_get", ["n": index])
            lease.close()
            #expect(reply?["ok"] as? Bool == true)
        }
        #expect(opened.count == 1, "5 calls should share 1 initialized + proven socket")
        #expect(opened[0].clearDeadlineCount == 1)
        #expect(opened[0].calls.count == 5)
        #expect(opened[0].closeCount == 0)
        session.invalidate()
        #expect(opened[0].closeCount == 1)
    }

    @Test func reconnectsOnceWhenReusedLineHitsTransportClose() async throws {
        var opened: [FakeLine] = []
        let session = AcpmuxPersonSession(idleTimeout: .seconds(60)) { _, _, _, _ in
            let line = FakeLine()
            if opened.isEmpty {
                line.handler = { this, _, _ in
                    if this.calls.count == 1 { return ["ok": "first"] }
                    // Simulate daemon restart / EOF on the second (reused) call.
                    this.isClosed = true
                    return nil
                }
            } else {
                line.handler = { _, _, _ in ["ok": "reconnected"] }
            }
            opened.append(line)
            return .success(line)
        }
        let environment = env("reconnect")
        let first = try #require(await session.open(environment))
        #expect(await first.call("_acpmux/read_grants_get", [:])?["ok"] as? String == "first")
        first.close()

        let second = try #require(await session.open(environment))
        #expect(await second.call("_acpmux/read_grants_get", [:])?["ok"] as? String == "reconnected")
        second.close()

        #expect(opened.count == 2)
        #expect(opened[0].isClosed)
        #expect(!opened[1].isClosed)

        // Third call reuses the freshly reconnected line.
        let third = try #require(await session.open(environment))
        #expect(await third.call("_acpmux/read_grants_get", [:])?["ok"] as? String == "reconnected")
        third.close()
        #expect(opened.count == 2)
        session.invalidate()
    }

    @Test func neverRetriesJsonRpcErrorOrGatedWrite() async throws {
        var opened: [FakeLine] = []
        let session = AcpmuxPersonSession(idleTimeout: .seconds(60)) { _, _, _, _ in
            let line = FakeLine()
            line.handler = { this, method, _ in
                if method == "_acpmux/rpc_fail" {
                    this.lastError = "permission denied"
                    return nil
                }
                if method == "_acpmux/gated" {
                    this.isClosed = true
                    return nil
                }
                return ["ok": true]
            }
            opened.append(line)
            return .success(line)
        }
        let environment = env("noretry")
        let warm = try #require(await session.open(environment))
        _ = await warm.call("_acpmux/ping", [:])
        warm.close()

        // JSON-RPC error keeps the socket open and does NOT reconnect.
        let errLease = try #require(await session.open(environment))
        #expect(await errLease.call("_acpmux/rpc_fail", [:]) == nil)
        #expect(errLease.lastError == "permission denied")
        errLease.close()
        #expect(opened.count == 1)

        // Gated write carries a single-use ticket and must NOT retry even on transport close.
        let gatedLease = try #require(await session.open(environment))
        let res = await gatedLease.call("_acpmux/gated", [:], through: { write in write(); return true })
        gatedLease.close()
        #expect(res == nil)
        #expect(opened.count == 1)
        session.invalidate()
    }

    @Test func fallsBackToOneShotWhenBusyAndDoesNotCacheUnprovenOwnLine() async throws {
        var opened: [FakeLine] = []
        var nextIsPerson = true
        let session = AcpmuxPersonSession(idleTimeout: .seconds(60)) { _, _, _, _ in
            let line = FakeLine(isPerson: nextIsPerson)
            opened.append(line)
            return .success(line)
        }
        let environment = env("busy")
        let held = try #require(await session.open(environment))
        let concurrent = try #require(await session.open(environment))
        #expect(await concurrent.call("_acpmux/github_app_lease", [:])?["ok"] as? Bool == true)
        concurrent.close()
        #expect(opened.count == 2)
        #expect(opened[1].isClosed, "busy one-shot fallback closes on release")
        #expect(!opened[0].isClosed)
        held.close()

        // Unproven own-daemon line is not cached so a later enroll can establish proof.
        session.invalidate()
        nextIsPerson = false
        let unproven = try #require(await session.open(environment))
        unproven.close()
        #expect(opened[2].isClosed)
    }

    @Test func closesIdleConnectionAfterTimeout() async throws {
        var opened: [FakeLine] = []
        let session = AcpmuxPersonSession(idleTimeout: .milliseconds(40)) { _, _, _, _ in
            let line = FakeLine()
            opened.append(line)
            return .success(line)
        }
        let environment = env("idle")
        let lease = try #require(await session.open(environment))
        lease.close()
        #expect(!opened[0].isClosed)

        let deadline = ContinuousClock.now + .seconds(2)
        while !opened[0].isClosed, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(opened[0].isClosed, "idle timer should close cached socket")
    }
}
