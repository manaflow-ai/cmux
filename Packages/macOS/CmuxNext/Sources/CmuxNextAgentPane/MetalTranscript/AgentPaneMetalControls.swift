import AppKit
#if DEBUG || CMUX_BENCH_HOOKS
import CmuxMetalTranscript
import CmuxMetalTranscriptCore

/// What a control the Metal side draws does (DEBUG prototype, `CMUX_METAL_TRANSCRIPT=1`): the same thing as the React
/// pane's control, through the same path.
///
/// | action | React | here |
/// | --- | --- | --- |
/// | `toggle` (a fold, a tool row, an edit card, Details) | local disclosure state | the feed opens or closes the row in place |
/// | `copy-code:<offset>` | `copyTextResult(code)` | the body of the fence opening at `offset` on the pasteboard |
/// | `wrap` | the block's Wrap lines (`useState`, per block) | the message's fences wrap (per message, not per block) |
/// | `copy:<item>` | the turn's markdown (`text/plain` and `text/html`) | the reply's markdown as plain text (no HTML flavour) |
/// | `copy-shell` | a Shell card's Copy: its output | the row's output |
/// | `copy-turn`, `timeline` | a reply-less turn's Copy (`turnCopy`), the Timeline toggle (its panel opens on the page) | a click on the page's newest such button |
/// | `retry:user-<seq>` | page action `chat.retryPrompt {rowId}` | the same page action, the press as the gesture |
/// | `fork:<seq>` | page action `chat.fork {throughSeq}` | the same page action |
/// | `compact` | `chat.send {text: "/compact"}` | the same page action |
/// | `sign-in`, `api-key`, `switch-model`, `dismiss`, `retry-model`, `undo`, `speak`, `more` | page-local handlers (a login terminal, an inline key field, the model picker, the card's ×, the retry model menu, Undo's confirm, Read aloud, the message menu) | a click on the page's own button, so its handler runs (the newest such button: an older turn's card or row the page has not mounted does nothing) |
///
/// The press counts as the person's gesture first (`AgentPanePersonInput`), as a menu choice does.
@MainActor
struct AgentPaneMetalControls {
    let pane: AgentPaneView
    let view: MetalTranscriptNSView
    let feed: AgentPaneMetalFeed?

    func run(_ action: String, item: String) {
        let (verb, argument) = Self.split(action)
        switch verb {
        case "toggle":
            feed?.toggle(item)
        case "wrap":
            feed?.toggle("wrap:" + item)
        case "dismiss":
            feed?.toggle("dismissed:" + item)
            clickPage(".cv-turn-error__dismiss", text: nil)
        case "copy-code":
            if let text = codeText(item: item, offset: Int(argument) ?? 0) { copy(text) }
        case "copy-shell":
            if let row = view.surface.document.items.first(where: { $0.id == item }) { copy(String(decoding: row.text, as: UTF8.self)) }
        case "copy-turn": clickPage(".cv-message-footer-row .cv-iconbtn", text: "Copy")
        case "timeline": clickPage(".cv-waterfall-toggle", text: nil)
        case "copy":
            if let reply = view.surface.document.items.first(where: { $0.id == argument }) {
                copy(String(decoding: reply.text, as: UTF8.self))
            }
        case "retry":
            pageAction("chat.retryPrompt", argument.isEmpty ? [:] : ["rowId": argument])
        case "fork":
            pageAction("chat.fork", ["throughSeq": argument])
        case "compact":
            pageAction("chat.send", ["text": "/compact"])
        case "sign-in": clickPage(".cv-turn-error .cv-turn-auth-action", text: "Sign in again")
        case "api-key": clickPage(".cv-turn-error .cv-turn-auth-action", text: "Use an API key")
        case "switch-model": clickPage(".cv-turn-error .cv-turn-auth-action", text: "Switch model")
        case "retry-model": clickPage(".cv-turn-retry-menu", text: nil)
        case "undo": clickPage("button", text: "Undo")
        case "speak": clickPage(".cv-message-footer-row .cv-iconbtn", text: "Read aloud")
        case "more": clickPage(".cv-message-footer-row .cv-iconbtn", text: "More")
        default: break
        }
    }

    private static func split(_ action: String) -> (String, String) {
        guard let colon = action.firstIndex(of: ":") else { return (action, "") }
        return (String(action[..<colon]), String(action[action.index(after: colon)...]))
    }

    /// The body of the fence that opens at `offset` in `item`'s text (its ``` line), up to its closing fence.
    private func codeText(item: String, offset: Int) -> String? {
        guard let found = view.surface.document.items.first(where: { $0.id == item }), offset < found.text.count else { return nil }
        let lines = String(decoding: found.text[offset...], as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
        guard let opening = lines.first?.trimmingCharacters(in: .whitespaces), opening.hasPrefix("```") || opening.hasPrefix("~~~")
        else { return nil }
        let fence = String(opening.prefix { $0 == "`" || $0 == "~" })
        var body: [Substring] = []
        for line in lines.dropFirst() {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix(fence) { break }
            body.append(line)
        }
        return body.joined(separator: "\n")
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// One of the page's own actions (`window.cmuxAcpmuxActions`), the press as the person's gesture
    /// (AgentPaneView+ContextMenu.swift `runMessageAction`).
    private func pageAction(_ name: String, _ params: [String: String]) {
        guard let data = try? JSONSerialization.data(withJSONObject: params) else { return }
        AgentPanePersonInput.record(pane.model.transport.gestures, sources: pane.eventSources)
        pane.evaluateScript("window.cmuxAcpmuxActions?.['\(name)']?.(\(String(decoding: data, as: UTF8.self)));")
    }

    /// A click on the page's newest button matching `selector` (and, when given, whose text or label is `text`).
    private func clickPage(_ selector: String, text: String?) {
        guard let selectorJSON = Self.json(selector) else { return }
        let textJSON = text.flatMap(Self.json) ?? "null"
        AgentPanePersonInput.record(pane.model.transport.gestures, sources: pane.eventSources)
        pane.evaluateScript("""
            (() => { const want = \(textJSON); const all = [...document.querySelectorAll(\(selectorJSON))].filter((e) =>
              want === null || e.textContent.trim() === want || e.getAttribute('aria-label') === want);
              all[all.length - 1]?.click(); })();
            """)
    }

    private static func json(_ string: String) -> String? {
        (try? JSONSerialization.data(withJSONObject: [string])).map { String(decoding: $0, as: UTF8.self).dropFirst().dropLast() }
            .map(String.init)
    }
}
#endif
