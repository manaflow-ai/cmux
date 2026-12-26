import CmuxEgress
import Foundation
import Network

/// Single-connection cursor paging for `_acpmux/sessions`: reuses one Unix socket connection and
/// one `initialize` handshake across every page instead of opening a fresh socket per cursor page.
nonisolated extension AcpmuxStatusClient {
    /// Pages `_acpmux/sessions` with the daemon's keyset cursor on one connection. The page size
    /// is deliberately small so each reply stays bounded; callers receive no single all-sessions
    /// size failure. The daemon's cursor defines the page scope while rows may still change between
    /// requests.
    @concurrent static func sessionPages(socketPath: String, params: [String: any Sendable] = [:],
                                         pageSize: Int = 64, requiredCapability: String? = nil,
                                         deadline: Duration = AcpmuxEnvironment.answerDeadline) async throws -> sending [[String: Any]] {
        let connection = CmuxEgress.connection(to: try unixEndpoint(socketPath), using: .tcp,
                                               site: "CmuxNextAgentPane.AcpmuxStatusClient")
        defer { connection.cancel() }
        let box = try await withAgentPaneDeadline(deadline, label: "acpmux _acpmux/sessions",
                                                  onTimeout: { connection.cancel() }) {
            ResultBox(["sessions": try await sessionPages(params: params, pageSize: pageSize,
                                                          requiredCapability: requiredCapability,
                                                          transport: AcpmuxSocketTransport(connection: connection))])
        }
        return box.value["sessions"] as? [[String: Any]] ?? []
    }

    /// Pages `_acpmux/sessions` over one already-selected `transport`, sending `initialize` once
    /// and advancing JSON-RPC ids (`2, 3, ...`) for each cursor page.
    static func sessionPages(params: [String: any Sendable] = [:], pageSize: Int = 64,
                             requiredCapability: String? = nil,
                             transport: any AcpmuxRPCTransport) async throws -> [[String: Any]] {
        try await transport.start()
        var pageParams = params
        pageParams["limit"] = pageSize
        let initialize: [String: Any] = [
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": 1,
                       "clientInfo": ["name": "cmux-next-agent-pane", "version": "1"],
                       "clientCapabilities": [:]],
        ]
        var buffer = Data()
        var nextID = 2
        if let requiredCapability {
            try await transport.send(try encodeLine(initialize))
            let hello = try await receiveReply(to: 1, detailed: true, buffer: &buffer, transport: transport)
            let meta = (hello["_meta"] as? [String: Any])?["acpmux"] as? [String: Any]
            guard (meta?["capabilities"] as? [String])?.contains(requiredCapability) == true else {
                throw Failure.unsupportedFeature(requiredCapability)
            }
            try Task.checkCancellation()
            try await transport.send(try encodeLine(pageRequest(id: nextID, params: pageParams)))
        } else {
            let payload = try encodeLine(initialize) + encodeLine(pageRequest(id: nextID, params: pageParams))
            try await transport.send(payload)
        }

        var seenCursors: Set<String> = []
        var seenRows: Set<String> = []
        var rows: [[String: Any]] = []
        while true { // wakeup-allow: each pass awaits one bounded socket reply; EOF, error, cursor completion, or deadline ends it
            let result = try await receiveReply(to: nextID, detailed: false, buffer: &buffer, transport: transport)
            guard let page = result["sessions"] as? [[String: Any]] else {
                throw Failure.rpc("_acpmux/sessions returned no sessions page")
            }
            for row in page {
                guard let id = row["sessionId"] as? String, !id.isEmpty else {
                    throw Failure.rpc("_acpmux/sessions returned a row without sessionId")
                }
                let peer = row["peer"] as? String ?? ""
                let qualified = row["qualifiedSessionId"] as? String ?? id
                let key = "\(peer)/\(qualified)"
                if seenRows.insert(key).inserted { rows.append(row) }
            }
            guard let next = (result["nextCursor"] as? String).flatMap({ $0.isEmpty ? nil : $0 }) else {
                return rows
            }
            guard seenCursors.insert(next).inserted else {
                throw Failure.rpc("_acpmux/sessions returned a repeated cursor")
            }
            try Task.checkCancellation()
            nextID += 1
            pageParams["cursor"] = next
            try await transport.send(try encodeLine(pageRequest(id: nextID, params: pageParams)))
        }
    }

    private static func pageRequest(id: Int, params: [String: any Sendable]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "method": "_acpmux/sessions", "params": params]
    }

    private static func encodeLine(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object) + Data([0x0A])
    }

    private static func receiveReply(to id: Int, detailed: Bool, buffer: inout Data,
                                     transport: any AcpmuxRPCTransport) async throws -> [String: Any] {
        while true { // wakeup-allow: each pass drains buffered lines or awaits socket data; EOF, error, or deadline ends it
            while let newline = buffer.firstIndex(of: 0x0A) {
                let frame = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                let parsed = detailed ? try detailedReply(to: id, in: frame) : try reply(to: id, in: frame)
                if let parsed { return parsed }
            }
            guard let chunk = try await transport.receive() else { throw Failure.closed }
            buffer += chunk
        }
    }
}
