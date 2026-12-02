public import Foundation

/// What a pending tool approval of an engine thread asks, as the engine pane shows it
/// (`derivePendingThreadRequests` in the engine's client runtime): the request's `approval_request`
/// turn item (its prompt, the tool or app, the reason) and the answers it offers.
public nonisolated struct EngineApprovalDetail: Sendable, Equatable {
    /// One answer the request offers (`ProviderApprovalOption`).
    public nonisolated struct Option: Decodable, Sendable, Equatable {
        public let decision: String
        public let label: String
        public let warning: String?
    }

    public let requestId: String
    /// `command`, `file-read`, `file-change`, `mcp-elicitation`, `permission`.
    public let kind: String
    /// The whole question in the agent's words: the command, or the files and the tool.
    public let prompt: String?
    /// Why it asks (a rule of the person's, a check the provider keeps under full access).
    public let reason: String?
    /// The tool's app, for an MCP or app tool.
    public let appName: String?
    /// The answers the provider offers; nil when it names none (the engine pane then offers its
    /// default list, ``defaultDecisions``).
    public let options: [Option]?
    /// The provider still waits on an answer (`responseCapability.type == "live"`).
    public let live: Bool

    /// The engine pane's answers for a request that names none (`DEFAULT_APPROVAL_OPTIONS`).
    public static let defaultDecisions = ["cancel", "decline", "acceptForSession", "accept"]

    public var decisions: [String] { options?.map(\.decision) ?? Self.defaultDecisions }

    /// The answer an "Always allow" gives: the request's own `acceptAlways`, else its
    /// `acceptForSession` (this chat's session only); nil when it offers neither.
    public var alwaysDecision: String? {
        let offered = decisions
        if offered.contains("acceptAlways") { return "acceptAlways" }
        if offered.contains("acceptForSession") { return "acceptForSession" }
        return nil
    }

    /// The label the provider gives ``alwaysDecision``, when it names one.
    public var alwaysLabel: String? {
        guard let decision = alwaysDecision else { return nil }
        return options?.first { $0.decision == decision }?.label
    }

    public init(requestId: String, kind: String, prompt: String? = nil, reason: String? = nil, appName: String? = nil,
                options: [Option]? = nil, live: Bool = true) {
        (self.requestId, self.kind, self.prompt, self.reason, self.appName, self.options, self.live) =
            (requestId, kind, prompt, reason, appName, options, live)
    }
}

extension EngineRPC {
    /// The pending approval `request` of `thread`, from the engine's bounded thread projection
    /// (`orchestration.getThreadProjection`); nil when the thread no longer waits on it.
    public func approvalDetail(thread: String, request: String) async throws -> EngineApprovalDetail? {
        let data = try await call("orchestration.getThreadProjection", ProjectionInput(threadId: thread))
        let projection = try JSONDecoder().decode(Projection.self, from: data)
        guard let pending = projection.runtimeRequests.compactMap(\.value).first(where: { $0.id == request }),
              pending.status == "pending" else { return nil }
        let item = projection.turnItems.compactMap(\.value)
            .last { $0.type == "approval_request" && $0.requestId == request }
        return EngineApprovalDetail(requestId: request, kind: pending.kind ?? item?.requestKind ?? "permission",
                                    prompt: item?.prompt.nonEmpty, reason: item?.reason.nonEmpty, appName: item?.appName.nonEmpty,
                                    options: item?.options, live: pending.responseCapability?.type == "live")
    }
}

private nonisolated struct ProjectionInput: Encodable, Sendable { let threadId: String }

/// The two lists of the projection an approval needs; every other field is ignored, and an entry
/// a newer engine shapes differently is skipped.
private nonisolated struct Projection: Decodable {
    nonisolated struct Request: Decodable {
        nonisolated struct Capability: Decodable { let type: String? }
        let id: String
        let kind: String?
        let status: String?
        let responseCapability: Capability?
    }

    nonisolated struct Item: Decodable {
        let type: String?
        let requestId: String?
        let requestKind: String?
        let prompt: String?
        let reason: String?
        let appName: String?
        let options: [EngineApprovalDetail.Option]?
    }

    let runtimeRequests: [Lossy<Request>]
    let turnItems: [Lossy<Item>]

    private enum CodingKeys: String, CodingKey { case runtimeRequests, turnItems }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        runtimeRequests = (try? c.decodeIfPresent([Lossy<Request>].self, forKey: .runtimeRequests)) ?? []
        turnItems = (try? c.decodeIfPresent([Lossy<Item>].self, forKey: .turnItems)) ?? []
    }
}

/// One array entry that decodes when it can, else nil (the array still decodes).
private nonisolated struct Lossy<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: any Decoder) throws { value = try? Value(from: decoder) }
}

private extension Optional where Wrapped == String {
    nonisolated var nonEmpty: String? {
        guard let self, !self.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return self
    }
}
