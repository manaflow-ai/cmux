import Foundation
import os
import Testing
@testable import CmuxNextAgentPane

/// The app's pane answers its read-only peer status request from the existing
/// unix socket, preserving the daemon's cached minute reading without making
/// the WebSocket's LocalApp reply expose it.
struct AgentPaneTransportStatusTests {
    private static func socket() throws -> AcpmuxPaneSocket {
        let url = try #require(URL(string: "ws://127.0.0.1"))
        return AcpmuxPaneSocket(request: URLRequest(url: url),
                                limits: AgentPaneTransport.Limits(), options: AcpmuxPermissionOptions(),
                                sessions: AcpmuxPaneSessions(), ids: AcpmuxRequestIds(), signal: {})
    }

    private static func snapshot(path: String? = "/tmp/acpmux.sock", remote: Bool = false,
                                 statusPool: AcpmuxStatusPool? = nil) -> AgentPaneTransport.Snapshot {
        AgentPaneTransport.Snapshot(isFirst: false, localAppToken: nil, socketPath: path,
                                     statusCall: statusPool.flatMap { AcpmuxStatusClient.hostStatusCaller(socketPath: path, pool: $0) },
                                     modeFields: nil, sessions: AcpmuxPaneSessions(),
                                     options: AcpmuxPermissionOptions(), remoteWire: remote)
    }

    @Test func onlyOneStatusReadCanRunPerConnection() {
        let slot = AcpmuxStatusReadSlot()
        #expect(slot.begin())
        #expect(!slot.begin())
        slot.end()
        #expect(slot.begin())
        slot.end()
    }

    @Test func localStatusRepliesRespectTheInboundByteLimit() throws {
        var limits = AgentPaneTransport.Limits()
        limits.maximumQueuedBytes = 8
        limits.ceilingQueuedBytes = 8
        let url = try #require(URL(string: "ws://127.0.0.1"))
        let socket = AcpmuxPaneSocket(request: URLRequest(url: url), limits: limits,
                                     options: AcpmuxPermissionOptions(), sessions: AcpmuxPaneSessions(),
                                     ids: AcpmuxRequestIds(), signal: {})
        socket.receiveLocalReply("a reply larger than eight bytes")
        let batch = socket.take(maximumFrames: 10, maximumBytes: 100)
        #expect(batch.frames.isEmpty)
        #expect(batch.closed?.error == .inboundOverflow)
    }

    @Test func closingTheConnectionDropsLateStatusReplies() throws {
        let old = try Self.socket()
        #expect(old.statusRead.begin())
        old.close(code: 1000, reason: "reconnect", error: nil)
        old.receiveLocalReply(#"{"jsonrpc":"2.0","id":1,"result":{"peers":[]}}"#)
        #expect(old.queuedFrames == 0)
        let replacement = try Self.socket()
        #expect(replacement.statusRead.begin())
        old.statusRead.end()
        #expect(!replacement.statusRead.begin())
        replacement.statusRead.end()
    }

    @Test func localStatusUsesTheExistingUnixSocket() throws {
        let ids = AcpmuxRequestIds()
        let socket = try Self.socket()
        let frame = #"{"jsonrpc":"2.0","id":7,"method":"_acpmux/status","params":{}}"#
        guard case .status(let pageID, let relayID, let path) = AgentPaneTransport.analyzeOne(
            frame, Self.snapshot(), socket: socket, ids: ids) else {
            Issue.record("local status was not intercepted")
            return
        }
        #expect(pageID == "7")
        #expect(relayID == 1)
        #expect(path == "/tmp/acpmux.sock")
    }

    @Test func aRemoteWireStillSendsStatusThroughItsWire() throws {
        let ids = AcpmuxRequestIds()
        let socket = try Self.socket()
        let frame = #"{"jsonrpc":"2.0","id":7,"method":"_acpmux/status","params":{}}"#
        guard case .sent = AgentPaneTransport.analyzeOne(frame, Self.snapshot(remote: true), socket: socket, ids: ids) else {
            Issue.record("remote status was intercepted locally")
            return
        }
    }

    /// A param status does not take is dropped (P0), not refused: the status answer is the same.
    @Test func statusWithUnknownParamsDropsThem() throws {
        let ids = AcpmuxRequestIds()
        let socket = try Self.socket()
        let frame = #"{"jsonrpc":"2.0","id":7,"method":"_acpmux/status","params":{"secret":"no"}}"#
        if case .refuse = AgentPaneTransport.analyzeOne(frame, Self.snapshot(), socket: socket, ids: ids) {
            Issue.record("status was refused over a param it does not take")
        }
    }

    @Test func statusCannotBeTheHandshakeFrame() throws {
        let ids = AcpmuxRequestIds()
        let socket = try Self.socket()
        let frame = #"{"jsonrpc":"2.0","id":1,"method":"_acpmux/status","params":{}}"#
        guard case .refuse = AgentPaneTransport.analyzeOne(
            frame, Self.snapshot().withFirstFrame, socket: socket, ids: ids) else {
            Issue.record("status bypassed first-frame initialize rule")
            return
        }
    }

    @Test func relayedStatusReusesSharedPoolAndRecoversFromBrokenSocket() async throws {
        let opens = OSAllocatedUnfairLock(initialState: 0)
        let methods = OSAllocatedUnfairLock<[String]>(initialState: [])
        let pool = AcpmuxStatusPool(idleTimeout: .seconds(60)) { _ in
            let index = opens.withLock { n -> Int in n += 1; return n }
            // Socket #1 serves 2 status reads then EOFs on the 3rd; Socket #2 serves 1 then EOFs;
            // Socket #3 fails immediately to prove error delivery + statusRead release.
            let closeAfter: Int? = switch index {
            case 1: 2
            case 2: 1
            default: 0
            }
            let transport = PooledStatusMockTransport(closeAfterCalls: closeAfter) { method in
                methods.withLock { $0.append(method) }
            }
            return AcpmuxStatusPool.ManagedTransport(transport: transport, close: { Task { await transport.markClosed() } })
        }

        let ids = AcpmuxRequestIds()
        let url = try #require(URL(string: "ws://127.0.0.1"))
        let signalBox = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
        let socket = AcpmuxPaneSocket(request: URLRequest(url: url), limits: AgentPaneTransport.Limits(),
                                      options: AcpmuxPermissionOptions(), sessions: AcpmuxPaneSessions(),
                                      ids: ids, signal: {
            signalBox.withLock { cont in
                let c = cont; cont = nil; return c
            }?.resume()
        })
        let snap = Self.snapshot(path: "/tmp/relayed-status-pool.sock", statusPool: pool)

        func nextReply(id: Int) async -> String {
            let frame = #"{"jsonrpc":"2.0","id":\#(id),"method":"_acpmux/status","params":{}}"#
            _ = await AgentPaneTransport.analyze([frame], snap, socket: socket, ids: ids)
            for _ in 0..<200 {
                let batch = socket.take(maximumFrames: 4, maximumBytes: 1 << 20)
                if let reply = batch.frames.first { return reply }
                await withCheckedContinuation { cont in
                    if socket.queuedFrames > 0 {
                        cont.resume()
                    } else {
                        signalBox.withLock { $0 = cont }
                    }
                }
            }
            return ""
        }

        let first = await nextReply(id: 11)
        let second = await nextReply(id: 12)
        #expect(first.contains(#""id":11"#) && first.contains(#""peers""#))
        #expect(second.contains(#""id":12"#) && second.contains(#""peers""#))
        #expect(opens.withLock { $0 } == 1, "repeated relayed status reads must reuse one socket")

        // 3rd call hits EOF on socket #1 and must transparently reconnect to socket #2.
        let third = await nextReply(id: 13)
        #expect(third.contains(#""id":13"#) && third.contains(#""peers""#))
        #expect(opens.withLock { $0 } == 2, "broken socket must transparently reconnect once")

        // 4th call hits EOF on socket #2 and socket #3 also breaks -> error reply & slot released.
        let fourth = await nextReply(id: 14)
        #expect(fourth.contains(#""id":14"#) && fourth.contains("status unavailable"))
        #expect(socket.statusRead.begin(), "statusRead slot must be released after failure")
        socket.statusRead.end()

        let recorded = methods.withLock { $0 }
        #expect(recorded.filter { $0 == "initialize" }.count == 3)
        #expect(recorded.filter { $0 == "_acpmux/status" }.count == 6)
    }
}

private actor PooledStatusMockTransport: AcpmuxRPCTransport {
    let closeAfterCalls: Int?
    let onMethod: @Sendable (String) -> Void
    private var callsServed = 0
    private var closed = false
    private var outgoing: [Data] = []

    init(closeAfterCalls: Int?, onMethod: @escaping @Sendable (String) -> Void) {
        self.closeAfterCalls = closeAfterCalls
        self.onMethod = onMethod
    }

    func markClosed() { closed = true }
    func start() async throws {}

    func send(_ data: Data) async throws {
        if closed { throw AcpmuxStatusClient.Failure.closed }
        for raw in data.split(separator: 0x0A) where !raw.isEmpty {
            guard let req = try JSONSerialization.jsonObject(with: Data(raw)) as? [String: Any],
                  let id = (req["id"] as? NSNumber)?.intValue,
                  let method = req["method"] as? String else { continue }
            onMethod(method)
            if method == "initialize" {
                outgoing.append(try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": ["protocolVersion": 1]]) + Data([0x0A]))
                continue
            }
            if let limit = closeAfterCalls, callsServed >= limit {
                closed = true
                return
            }
            callsServed += 1
            let result: [String: Any] = ["pid": 42, "peers": [["name": "peer-a", "connected": true]]]
            outgoing.append(try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result]) + Data([0x0A]))
        }
    }

    func receive() async throws -> Data? {
        outgoing.isEmpty ? nil : outgoing.removeFirst()
    }
}

private extension AgentPaneTransport.Snapshot {
    var withFirstFrame: Self {
        Self(isFirst: true, localAppToken: localAppToken, socketPath: socketPath,
             modeFields: modeFields, sessions: sessions, options: options, remoteWire: remoteWire)
    }
}
