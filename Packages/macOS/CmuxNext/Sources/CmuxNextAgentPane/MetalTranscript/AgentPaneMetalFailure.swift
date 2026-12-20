import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import Foundation

/// A failed turn's card and action row as the React pane draws them (TurnRows.tsx `TurnFailure`, `TurnFooter`;
/// `failureCopy.ts`), as Mac presenter cards (``MacAgentPaneMarks``): DEBUG prototype, `CMUX_METAL_TRANSCRIPT=1`.
///
/// The sentence and the way out follow `failureKind` and `failureRecovery` for the kinds a local chat meets most:
/// a refused credential (401/403, unauthorized, forbidden, authentication, OAuth: Switch model, Use an API key; the
/// page's Sign in again and Retry come with a login command the records do not name), rate limits and capacity (Retry, Switch model), an unreachable server and a full context
/// (Compact, Retry); anything else is the generic sentence with Retry. The rest of the classifier (Cloud sign-in,
/// proxies, credits, trust, team caps, typed error codes) is not ported: those draw the generic card.
nonisolated enum AgentPaneMetalFailure {
    /// The card and the row under it for a failed `turn_result` (`result`: its `msg`). `prompt` is the failed
    /// prompt's seq (Retry resends it), `turn` the result's seq (Fork forks through it).
    static func items(_ result: [String: Any], prompt: Int?, turn: String, harness id: String?) -> [TranscriptItem] {
        let harness = harnessName(id)
        let builtIn = id.map { $0.lowercased().hasPrefix("claude") || $0.lowercased().hasPrefix("codex") } ?? false
        let text = result["errorText"] as? String ?? ""
        let code = (result["errorCode"] as? String ?? "").lowercased()
        let lower = text.lowercased()
        let status = text.range(of: #"\b40[13]\b"#, options: .regularExpression).map { String(text[$0]) }
        let auth = status != nil || lower.range(of: #"unauthori[sz]ed|forbidden|authenticat|\boauth\b"#,
                                                options: .regularExpression) != nil
        let sentence: String
        var actions: [(id: String, label: String, primary: Bool)]
        if code.range(of: "context|too_long", options: .regularExpression) != nil || lower.contains("context window") {
            sentence = "This chat is too long for \(harness)’s context window. Compact it, then retry."
            actions = [("compact", "Compact", true), ("retry", "Retry", false)]
        } else if code.range(of: "rate|quota|capacity", options: .regularExpression) != nil
                    || lower.range(of: "rate limit|overloaded|capacity", options: .regularExpression) != nil {
            sentence = "\(harness) is rate limited or out of capacity. Try again in a moment, or switch model."
            actions = [("retry", "Retry", true), ("switch-model", "Switch model", false)]
        } else if code.range(of: "peer|unreachable|connect|network", options: .regularExpression) != nil {
            sentence = "\(harness) could not reach its server."
            actions = [("retry", "Retry", true), ("switch-model", "Switch model", false)]
        } else if auth {
            sentence = "The provider refused \(harness)’s credentials (\(status ?? "401"))."
            // TurnRows.tsx: with no login to run (`reauthenticate`, from the harness catalog's login command, which
            // no record carries) Switch model leads, Use an API key beside it, and no Retry (it would fail the same).
            // Use an API key only for the built-in agents whose CLIs read one (`apiKeySignIn`: the parity harness
            // gets Switch model alone).
            actions = [("switch-model", "Switch model", true)] + (builtIn ? [("api-key", "Use an API key", false)] : [])
        } else {
            sentence = text.isEmpty ? "The turn failed" : "\(harness) ran into a problem and stopped."
            actions = [("retry", "Retry", true)]
        }
        let retry = prompt.map { "retry:user-\($0)" } ?? "retry"
        let spec = actions.map { action in
            let id = action.id == "retry" ? retry : action.id
            return "\(id)=\(action.label)=\(action.primary ? 1 : 0)"
        }.joined(separator: "\t")
        let mark = MacAgentPaneMarks.card, field = MacAgentPaneMarks.field
        let card = TranscriptItem(id: "failure-\(turn)", role: .assistant, kind: .tool,
                                  title: mark + ["error", sentence, spec, text].joined(separator: field), text: [])
        // The footer of a failed turn stays shown (conversation.css): Retry, its model menu, Fork.
        let row = TranscriptItem(id: "footer-\(turn)", role: .assistant, kind: .tool,
                                 title: mark + (["footer", "\(retry)=action.retry"]
                                                + (builtIn ? ["retry-model=disclosure.expanded"] : []) // its models' menu
                                                + ["fork:\(turn)=agent.fork"]).joined(separator: field), text: [])
        return [card, row]
    }

    /// A harness's name as the pane writes it in a failure (NativeNewTabAgentRows' names).
    static func harnessName(_ id: String?) -> String {
        switch id?.lowercased() {
        case let id? where id.hasPrefix("claude"): "Claude Code"
        case let id? where id.hasPrefix("codex"): "Codex"
        case "opencode": "OpenCode"
        case "gemini": "Gemini CLI"
        case let other?: other.prefix(1).uppercased() + other.dropFirst()
        case nil: "The agent"
        }
    }
}
