import CmuxNextSettings

/// A page call's reply as its JSON text, for Chromium's bridge, which writes the reply into a `Runtime.evaluate`
/// script (``ChromiumPageHostWire/resolveExpression(seq:reply:)``). The router answers with a ``JSONValue``;
/// before, the main actor turned it into Foundation objects and the bridge checked and serialized those again
/// with `JSONSerialization`, on the main actor, with no size limit. Now the text is written once from the value:
/// on the main actor for a reply within ``PageScriptPipeline/inlineBudget``, off it for a larger one. The page
/// view makes it inside its script gate (``PageWebView`` `receive`), so replies and pushes keep their order.
nonisolated struct PageReplyText: Sendable {
    let text: String

    /// `reply`'s text, written off the main actor when it is `large`.
    static func make(_ reply: JSONValue, large: Bool) async -> PageReplyText {
        guard large else { return text(of: reply) }
        return await render(reply)
    }

    @concurrent static func render(_ reply: JSONValue) async -> PageReplyText {
        text(of: reply)
    }

    /// `reply`'s JSON text, or the host's failure envelope (``ChromiumPageHostWire/invalidReply``) for a reply with a
    /// number JSON cannot write (NaN, an infinity), as for any reply that is not JSON: its text would hold `nan` or
    /// `inf`, which the page's script cannot read, and the page's call would never settle.
    private static func text(of reply: JSONValue) -> PageReplyText {
        PageReplyText(text: isJSON(reply) ? reply.compactText : ChromiumPageHostWire.invalidReply)
    }

    /// Whether every number in `value` is finite (one walk, as the text's own).
    private static func isJSON(_ value: JSONValue) -> Bool {
        switch value {
        case .number(let number): number.isFinite
        case .array(let items): items.allSatisfy(isJSON)
        case .object(let members): members.values.allSatisfy(isJSON)
        case .null, .bool, .string: true
        }
    }
}
