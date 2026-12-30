public import CmuxNextDaemon

/// Whether any input reached a terminal since its daemon has it (`terminal.get`, `extra.typed`).
public nonisolated struct TerminalInputFact: Sendable {
    private let terminal: ResourceID
    private let connection: DaemonConnection

    public init(_ terminal: ResourceID, on connection: DaemonConnection) {
        self.terminal = terminal
        self.connection = connection
    }

    private nonisolated struct Reply: Decodable, Sendable { var extra: [String: JSONValue]? }

    /// Read now; nil when the daemon does not say.
    public func typed() async throws -> Bool? {
        let params: [String: JSONValue] = ["terminal": .string(terminal.rawValue)]
        return try await connection.resourceRequest({ id in
            ResourceRequestEnvelope(id: id, operation: "terminal.get", params: params, idempotencyKey: nil)
        }, as: Reply.self).extra?["typed"]?.boolValue
    }
}
