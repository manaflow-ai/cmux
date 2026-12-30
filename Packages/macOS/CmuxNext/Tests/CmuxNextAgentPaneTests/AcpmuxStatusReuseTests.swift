import Foundation
import os
import Testing
@testable import CmuxNextAgentPane

/// ``AcpmuxStatusPool`` reuses one initialized Unix-socket connection across repeated
/// `_acpmux/status` and `_acpmux/web_modes` calls, forwards lightweight mode params
/// (`hostPressure`, `omitPeers`), and transparently reconnects if the daemon closes the socket.
struct AcpmuxStatusReuseTests {
    private struct RecordedRequest: Sendable, Equatable {
        let id: Int
        let method: String
        let hostPressure: Bool?
        let omitPeers: Bool?
    }

    @Test func repeatedStatusAndWebModesCallsReuseOneConnectionAndInitializeOnce() async throws {
        let counter = OSAllocatedUnfairLock(initialState: 0)
        let transports = OSAllocatedUnfairLock<[MockStatusTransport]>(initialState: [])
        let pool = AcpmuxStatusPool(idleTimeout: .seconds(60)) { _ in
            counter.withLock { $0 += 1 }
            let transport = MockStatusTransport(closeAfterCalls: nil)
            transports.withLock { $0.append(transport) }
            return AcpmuxStatusPool.ManagedTransport(transport: transport, close: { Task { await transport.markClosed() } })
        }

        let first = try await pool.call(socketPath: "/tmp/sock-a", method: "_acpmux/status", params: ["hostPressure": true], deadline: .seconds(5))
        let second = try await pool.call(socketPath: "/tmp/sock-a", method: "_acpmux/status", params: ["omitPeers": true], deadline: .seconds(5))
        let third = try await pool.call(socketPath: "/tmp/sock-a", method: "_acpmux/web_modes", params: [:], deadline: .seconds(5))
        let fourth = try await pool.call(socketPath: "/tmp/sock-a", method: "_acpmux/status", params: [:], deadline: .seconds(5))

        #expect(first["host_pressure"] != nil)
        #expect(second["peers"] == nil)
        #expect((third["modeFields"] as? [String]) == ["mode"])
        #expect(fourth["peers"] != nil)
        #expect(counter.withLock { $0 } == 1, "all 4 calls must reuse one socket")

        let created = transports.withLock { $0 }
        #expect(created.count == 1)
        let sent = await created[0].sentRequests
        #expect(sent.map(\.method) == ["initialize", "_acpmux/status", "_acpmux/status", "_acpmux/web_modes", "_acpmux/status"])
        #expect(sent.map(\.id) == [1, 2, 3, 4, 5])
        #expect(sent[1].hostPressure == true)
        #expect(sent[2].omitPeers == true)
        #expect(sent[4].hostPressure == nil && sent[4].omitPeers == nil)
    }

    @Test func closedReusedSocketReconnectsOnceTransparently() async throws {
        let counter = OSAllocatedUnfairLock(initialState: 0)
        let pool = AcpmuxStatusPool(idleTimeout: .seconds(60)) { _ in
            let index = counter.withLock { value -> Int in
                value += 1
                return value
            }
            // First socket serves 1 call then returns EOF on the second call.
            let transport = MockStatusTransport(closeAfterCalls: index == 1 ? 1 : nil)
            return AcpmuxStatusPool.ManagedTransport(transport: transport, close: { Task { await transport.markClosed() } })
        }

        _ = try await pool.call(socketPath: "/tmp/sock-b", method: "_acpmux/status", params: ["hostPressure": true], deadline: .seconds(5))
        let recovered = try await pool.call(socketPath: "/tmp/sock-b", method: "_acpmux/status", params: ["omitPeers": true], deadline: .seconds(5))
        #expect(recovered["pid"] as? Int == 42)
        #expect(counter.withLock { $0 } == 2, "stale socket must reconnect transparently once")
    }

    @Test func invalidateDropsCachedConnection() async throws {
        let counter = OSAllocatedUnfairLock(initialState: 0)
        let pool = AcpmuxStatusPool(idleTimeout: .seconds(60)) { _ in
            counter.withLock { $0 += 1 }
            let transport = MockStatusTransport(closeAfterCalls: nil)
            return AcpmuxStatusPool.ManagedTransport(transport: transport, close: { Task { await transport.markClosed() } })
        }

        _ = try await pool.call(socketPath: "/tmp/sock-c", method: "_acpmux/status", params: [:], deadline: .seconds(5))
        await pool.invalidate(socketPath: "/tmp/sock-c")
        _ = try await pool.call(socketPath: "/tmp/sock-c", method: "_acpmux/status", params: [:], deadline: .seconds(5))
        #expect(counter.withLock { $0 } == 2)
    }

    @Test func serverRPCErrorPreservesHealthySocketWithoutRetrying() async throws {
        let counter = OSAllocatedUnfairLock(initialState: 0)
        let transports = OSAllocatedUnfairLock<[MockStatusTransport]>(initialState: [])
        let pool = AcpmuxStatusPool(idleTimeout: .seconds(60)) { _ in
            counter.withLock { $0 += 1 }
            let transport = MockStatusTransport(closeAfterCalls: nil)
            transports.withLock { $0.append(transport) }
            return AcpmuxStatusPool.ManagedTransport(transport: transport, close: { Task { await transport.markClosed() } })
        }

        // First call warms the socket; second & third return JSON-RPC errors (plain and detailed).
        _ = try await pool.call(socketPath: "/tmp/sock-err", method: "_acpmux/status", params: ["omitPeers": true], deadline: .seconds(5))
        do {
            _ = try await pool.call(socketPath: "/tmp/sock-err", method: "_acpmux/missing", deadline: .seconds(5))
            Issue.record("expected Failure.rpc")
        } catch AcpmuxStatusClient.Failure.rpc(let message) {
            #expect(message == "no such method")
        }
        do {
            _ = try await pool.call(socketPath: "/tmp/sock-err", method: "_acpmux/missing", deadline: .seconds(5), detailed: true)
            Issue.record("expected AcpmuxRPCError")
        } catch let error as AcpmuxRPCError {
            #expect(error.code == -32601)
        }
        let after = try await pool.call(socketPath: "/tmp/sock-err", method: "_acpmux/status", params: ["omitPeers": true], deadline: .seconds(5))
        #expect(after["pid"] as? Int == 42)
        #expect(counter.withLock { $0 } == 1, "JSON-RPC errors must keep the healthy pooled socket alive without reconnecting")

        let sent = await transports.withLock { $0 }[0].sentRequests
        #expect(sent.map(\.method) == ["initialize", "_acpmux/status", "_acpmux/missing", "_acpmux/missing", "_acpmux/status"])
    }

    @Test func sharedPoolServesHostHelpersPendingAsksAndMailboxWithBrokenSocketRecovery() async throws {
        let counter = OSAllocatedUnfairLock(initialState: 0)
        let pool = AcpmuxStatusPool(idleTimeout: .seconds(60)) { _ in
            let index = counter.withLock { n -> Int in n += 1; return n }
            // Socket #1 serves 7 calls then EOFs on call #8 to prove transparent recovery for mailbox/asks.
            let transport = MockStatusTransport(closeAfterCalls: index == 1 ? 7 : nil)
            return AcpmuxStatusPool.ManagedTransport(transport: transport, close: { Task { await transport.markClosed() } })
        }
        let sock = "/tmp/sock-shared"

        let status = try await AcpmuxHost.lookupStatus(socketPath: sock, pool: pool)
        #expect(status.pid == 42)
        let webModes = await AcpmuxStatusClient.webModesReader(socketPath: { sock }, caller: { AcpmuxStatusClient.hostStatusCaller(socketPath: sock, pool: pool) }, fallback: AcpmuxStatusPool())(nil, nil, nil)
        #expect(webModes?.modeFields == ["mode"])
        let peers = try await AcpmuxStatusClient.chatPeers(socketPath: sock, pool: pool, deadline: .seconds(5))
        #expect(peers.map(\.name) == ["peer-a"])
        // sessionFolder triggers exactSessionId -> -32602 JSON-RPC error -> legacy fallback, all on the SAME socket!
        let folder = try await AcpmuxStatusClient.sessionFolder(socketPath: sock, sessionId: "sess-1", pool: pool)
        #expect(folder?.cwd == "/tmp/project")
        let pendingAsks = await MainActor.run { AgentPanePendingAsks(pool: pool) }
        let asks = await MainActor.run { pendingAsks }.pending(of: "sess-1", at: sock)
        #expect(asks != .null)
        let mailbox = AcpmuxMailboxClient(pool: pool)
        let page1 = try await mailbox.wait(socketPath: sock, recipient: "reports:me", after: 0)
        #expect(page1.nextCursor == 5)
        #expect(counter.withLock { $0 } == 1, "all 7 pooled calls (including -32602 resolve fallback) must share 1 socket")

        // 8th call hits EOF on socket #1 and recovers transparently on socket #2.
        let page2 = try await mailbox.wait(socketPath: sock, recipient: "reports:me", after: 5)
        #expect(page2.nextCursor == 5)
        #expect(counter.withLock { $0 } == 2, "broken socket must reconnect once transparently")
    }

    @Test func timeoutCancelsWithoutReconnecting() async throws {
        let counter = OSAllocatedUnfairLock(initialState: 0)
        let pool = AcpmuxStatusPool(idleTimeout: .seconds(60)) { _ in
            counter.withLock { $0 += 1 }
            let transport = MockStatusTransport(closeAfterCalls: nil, hangMethod: "_acpmux/slow")
            return AcpmuxStatusPool.ManagedTransport(transport: transport, close: { Task { await transport.markClosed() } })
        }

        _ = try await pool.call(socketPath: "/tmp/sock-timeout", method: "_acpmux/status", params: ["omitPeers": true], deadline: .seconds(5))
        do {
            _ = try await pool.call(socketPath: "/tmp/sock-timeout", method: "_acpmux/slow", deadline: .milliseconds(80))
            Issue.record("expected AgentPaneDeadlineExceeded")
        } catch is AgentPaneDeadlineExceeded {
            // expected
        }
        #expect(counter.withLock { $0 } == 1, "a timed-out call must not open a reconnect socket")
    }

    @Test func harnessesReadsReuseOneSocketAndInitializeOnce() async throws {
        let transports = OSAllocatedUnfairLock(initialState: [MockStatusTransport]())
        let session = AcpmuxStatusSession(socketPath: "/tmp/harnesses-reuse.sock", idleTimeout: .seconds(60)) { _ in
            let transport = MockStatusTransport(closeAfterCalls: nil)
            transports.withLock { $0.append(transport) }
            return AcpmuxStatusPool.ManagedTransport(transport: transport, close: {
                Task { await transport.markClosed() }
            })
        }
        let env = AcpmuxEnvironment(executable: URL(fileURLWithPath: "/usr/bin/true"),
                                    home: URL(fileURLWithPath: "/tmp/harnesses-home"),
                                    socketPath: "/tmp/harnesses-reuse.sock",
                                    daemonArguments: [],
                                    childEnvironment: [:])

        let data1 = try await env.harness(.list, session: session)
        let rows1 = try await env.harnessRows(session: session)
        let catalog1 = await env.harnessCatalog(session: session)
        let data2 = try await env.harness(.list, session: session)

        #expect(!data1.isEmpty)
        #expect(!data2.isEmpty)
        #expect(catalog1 != nil)
        #expect(rows1.map(\.id) == ["claude"])
        let created = transports.withLock { $0 }
        #expect(created.count == 1, "repeated _acpmux/harnesses reads must reuse one socket")
        let requests = await created[0].sentRequests
        #expect(requests.filter { $0.method == "initialize" }.count == 1)
        #expect(requests.filter { $0.method == "_acpmux/harnesses" }.count == 4)

        await session.invalidate()
    }

    private actor MockStatusTransport: AcpmuxRPCTransport {
        let closeAfterCalls: Int?
        let hangMethod: String?
        private var callsServed = 0
        private var closed = false
        private var hanging = false
        private var pendingReceive: CheckedContinuation<Data?, any Error>?
        private(set) var sentRequests: [RecordedRequest] = []
        private var outgoing: [Data] = []

        init(closeAfterCalls: Int?, hangMethod: String? = nil) {
            self.closeAfterCalls = closeAfterCalls
            self.hangMethod = hangMethod
        }

        func markClosed() {
            closed = true
            if let cont = pendingReceive {
                pendingReceive = nil
                cont.resume(throwing: AcpmuxStatusClient.Failure.closed)
            }
        }

        func start() async throws {}

        func send(_ data: Data) async throws {
            if closed { throw AcpmuxStatusClient.Failure.closed }
            for raw in data.split(separator: 0x0A) where !raw.isEmpty {
                guard let req = try JSONSerialization.jsonObject(with: Data(raw)) as? [String: Any] else { continue }
                let id = (req["id"] as? NSNumber)?.intValue ?? 0
                let method = req["method"] as? String ?? ""
                let params = req["params"] as? [String: Any] ?? [:]
                let hostPressure = params["hostPressure"] as? Bool
                let omitPeers = params["omitPeers"] as? Bool
                sentRequests.append(RecordedRequest(id: id, method: method, hostPressure: hostPressure, omitPeers: omitPeers))
                if method == "initialize" {
                    let reply: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": ["protocolVersion": 1]]
                    outgoing.append(try JSONSerialization.data(withJSONObject: reply) + Data([0x0A]))
                    continue
                }
                if let limit = closeAfterCalls, callsServed >= limit {
                    closed = true
                    return
                }
                if method == hangMethod {
                    hanging = true
                    continue
                }
                callsServed += 1
                if method == "_acpmux/missing" {
                    let reply: [String: Any] = ["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "no such method"]]
                    outgoing.append(try JSONSerialization.data(withJSONObject: reply) + Data([0x0A]))
                    continue
                }
                if method == "_acpmux/resolve" && params["exactSessionId"] as? Bool == true {
                    let reply: [String: Any] = ["jsonrpc": "2.0", "id": id, "error": ["code": -32602, "message": "unknown exactSessionId"]]
                    outgoing.append(try JSONSerialization.data(withJSONObject: reply) + Data([0x0A]))
                    continue
                }
                var result: [String: Any]
                if method == "_acpmux/web_modes" {
                    result = ["modeFields": ["mode"], "freeConfigIds": []]
                } else if method == "_acpmux/resolve" {
                    result = ["matches": [["sessionId": "sess-1", "cwd": "/tmp/project"]]]
                } else if method == "_acpmux/info" {
                    result = ["pending": []]
                } else if method == "_acpmux/harnesses" {
                    result = ["harnesses": ["claude": ["kind": "claude-stdio", "displayName": "Claude"]]]
                } else if method == "_acpmux/mail/wait" {
                    result = ["messages": [], "nextCursor": 5]
                } else if hostPressure == true {
                    result = ["host_pressure": ["ok": true]]
                } else if omitPeers == true {
                    result = ["pid": 42, "host_pressure": ["ok": true]]
                } else {
                    result = ["pid": 42, "host_pressure": ["ok": true], "peers": [["name": "peer-a", "connected": true]]]
                }
                let reply: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": result]
                outgoing.append(try JSONSerialization.data(withJSONObject: reply) + Data([0x0A]))
            }
        }

        func receive() async throws -> Data? {
            if !outgoing.isEmpty {
                return outgoing.removeFirst()
            }
            if hanging && !closed {
                return try await withCheckedThrowingContinuation { cont in
                    if closed {
                        cont.resume(throwing: AcpmuxStatusClient.Failure.closed)
                    } else {
                        pendingReceive = cont
                    }
                }
            }
            return nil
        }
    }
}
