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

    private actor MockStatusTransport: AcpmuxRPCTransport {
        let closeAfterCalls: Int?
        private var callsServed = 0
        private var closed = false
        private(set) var sentRequests: [RecordedRequest] = []
        private var outgoing: [Data] = []

        init(closeAfterCalls: Int?) {
            self.closeAfterCalls = closeAfterCalls
        }

        func markClosed() {
            closed = true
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
                callsServed += 1
                var result: [String: Any]
                if method == "_acpmux/web_modes" {
                    result = ["modeFields": ["mode"], "freeConfigIds": []]
                } else if hostPressure == true {
                    result = ["host_pressure": ["ok": true]]
                } else if omitPeers == true {
                    result = ["pid": 42, "host_pressure": ["ok": true]]
                } else {
                    result = ["pid": 42, "host_pressure": ["ok": true], "peers": [["name": "peer-a"]]]
                }
                let reply: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": result]
                outgoing.append(try JSONSerialization.data(withJSONObject: reply) + Data([0x0A]))
            }
        }

        func receive() async throws -> Data? {
            if !outgoing.isEmpty {
                return outgoing.removeFirst()
            }
            return nil
        }
    }
}
