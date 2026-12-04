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
        guard large else { return PageReplyText(text: reply.compactText) }
        return await render(reply)
    }

    @concurrent static func render(_ reply: JSONValue) async -> PageReplyText {
        PageReplyText(text: reply.compactText)
    }
}
