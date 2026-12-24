import Foundation
import Testing
@testable import CmuxNextAgentPane

/// ``AcpmuxStatusClient/sessionPages(params:pageSize:requiredCapability:transport:)`` reuses one
/// transport and one `initialize` handshake across every cursor page instead of opening a fresh
/// connection per page.
struct AcpmuxSessionPagesReuseTests {
    private struct RecordedRequest: Sendable, Equatable {
        let id: Int
        let method: String
        let cursor: String?
    }

    @Test func multiPageReadStartsAndInitializesOnce() async throws {
        let transport = PagedTransport(
            capabilities: [AcpmuxSessionListGate.filtersCapability, AcpmuxSessionCensus.idleFactsCapability],
            pages: [
                nil: ["sessions": [["sessionId": "s1", "status": "idle"]], "nextCursor": "c1"],
                "c1": ["sessions": [["sessionId": "s2", "status": "running"], ["sessionId": "s1", "status": "idle"]], "nextCursor": "c2"],
                "c2": ["sessions": [["sessionId": "s3", "status": "waiting"]]],
            ]
        )
        let rows = try await AcpmuxStatusClient.sessionPages(
            params: AcpmuxSessionListGate.localLiveCensus,
            pageSize: 2,
            requiredCapability: AcpmuxSessionCensus.idleFactsCapability,
            transport: transport
        )
        #expect(rows.compactMap { $0["sessionId"] as? String } == ["s1", "s2", "s3"])
        #expect(await transport.starts == 1, "all pages share one connection")
        let sent = await transport.sentRequests
        #expect(sent.map(\.method) == ["initialize", "_acpmux/sessions", "_acpmux/sessions", "_acpmux/sessions"])
        #expect(sent.map(\.id) == [1, 2, 3, 4])
        #expect(sent.dropFirst().map(\.cursor) == [nil, "c1", "c2"])
    }

    @Test func missingCapabilityStopsBeforeFirstPageRequest() async throws {
        let transport = PagedTransport(capabilities: ["acpmux-v1"], pages: [:])
        await #expect(throws: AcpmuxStatusClient.Failure.unsupportedFeature(AcpmuxSessionCensus.idleFactsCapability)) {
            _ = try await AcpmuxStatusClient.sessionPages(
                params: AcpmuxSessionListGate.localLiveCensus,
                requiredCapability: AcpmuxSessionCensus.idleFactsCapability,
                transport: transport
            )
        }
        #expect(await transport.starts == 1)
        let methods = await transport.sentRequests.map(\.method)
        #expect(methods == ["initialize"])
    }

    @Test func repeatedCursorFailsWithoutLooping() async throws {
        let transport = PagedTransport(
            capabilities: [],
            pages: [
                nil: ["sessions": [["sessionId": "s1"]], "nextCursor": "loop"],
                "loop": ["sessions": [["sessionId": "s2"]], "nextCursor": "loop"],
            ]
        )
        await #expect(throws: AcpmuxStatusClient.Failure.rpc("_acpmux/sessions returned a repeated cursor")) {
            _ = try await AcpmuxStatusClient.sessionPages(transport: transport)
        }
        #expect(await transport.starts == 1)
    }

    private actor PagedTransport: AcpmuxRPCTransport {
        let capabilities: [String]
        let pages: [String?: [String: Any]]
        private(set) var starts = 0
        private(set) var sentRequests: [RecordedRequest] = []
        private var outgoing: [Data] = []

        init(capabilities: [String], pages: [String?: [String: Any]]) {
            self.capabilities = capabilities
            self.pages = pages
        }

        func start() async throws {
            starts += 1
        }

        func send(_ data: Data) async throws {
            for raw in data.split(separator: 0x0A) where !raw.isEmpty {
                guard let req = try JSONSerialization.jsonObject(with: Data(raw)) as? [String: Any] else { continue }
                let id = (req["id"] as? NSNumber)?.intValue ?? 0
                let method = req["method"] as? String ?? ""
                let cursor = (req["params"] as? [String: Any])?["cursor"] as? String
                sentRequests.append(RecordedRequest(id: id, method: method, cursor: cursor))
                let reply: [String: Any]
                if method == "initialize" {
                    reply = ["jsonrpc": "2.0", "id": id, "result": ["_meta": ["acpmux": ["capabilities": capabilities]]]]
                } else {
                    let page = pages[cursor] ?? ["sessions": []]
                    reply = ["jsonrpc": "2.0", "id": id, "result": page]
                }
                outgoing.append(try JSONSerialization.data(withJSONObject: reply) + Data([0x0A]))
            }
        }

        func receive() async throws -> Data? {
            guard !outgoing.isEmpty else { return nil }
            return outgoing.removeFirst()
        }
    }
}
