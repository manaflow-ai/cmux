/// One decision of `cmux-phone-core`'s `iphone_use_decide`.
public enum IPhoneUseDecision: Sendable, Hashable {
    case allow
    /// Ask the person; `remember`: whether Always and Never are offered.
    case ask(remember: Bool)
    /// Refused: `code` for agents and tools, `message` one sentence for the agent.
    case deny(code: String, message: String)
}
