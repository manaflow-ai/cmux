/// Caller authorization and idempotency key passed from a page call to ``AgentCLIUpdateActions``.
public nonisolated struct AgentCLIUpdatePageContext: Sendable, Hashable {
    public let authorized: Bool
    public let opid: String?

    public init(authorized: Bool, opid: String? = nil) {
        self.authorized = authorized
        self.opid = opid
    }
}

/// Protocol-shaped refusal thrown by ``AgentCLIUpdateActions/runPage(_:context:registry:)`` so page hosts can map it to `PageError`.
public nonisolated struct AgentCLIUpdatePageError: Error, Sendable, Equatable {
    public let code: String
    public let message: String
    public let retryable: Bool

    public init(code: String, message: String, retryable: Bool = false) {
        self.code = code
        self.message = message
        self.retryable = retryable
    }

    public static let userOnlyCode = "cmux.app.user_only"
    static func invalidParams(_ message: String) -> Self { Self(code: "cmux.protocol.invalid_params", message: message) }
    static func userOnly(_ message: String) -> Self { Self(code: userOnlyCode, message: message) }
    static func unavailable(_ message: String) -> Self { Self(code: "cmux.protocol.unavailable", message: message, retryable: true) }
}
