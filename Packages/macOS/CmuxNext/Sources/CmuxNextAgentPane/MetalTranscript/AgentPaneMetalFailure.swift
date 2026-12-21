import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import Foundation

/// A failed turn's card and action row as the React pane draws them (TurnRows.tsx `TurnFailure`, `TurnFooter`;
/// `failureCopy.ts`), as Mac presenter cards (``MacAgentPaneMarks``): DEBUG prototype, `CMUX_METAL_TRANSCRIPT=1`.
///
/// The sentence follows `failureKind` for the kinds a local chat meets most: a refused credential (401/403,
/// unauthorized, forbidden, authentication, OAuth: `auth`), rate limits and capacity, an unreachable server and a full
/// context; anything else is the generic sentence. The rest of the classifier (Cloud sign-in, proxies, credits, trust,
/// team caps, typed error codes) is not ported: those draw the generic card.
///
/// The way out is TurnFailure's rule, from the same inputs React reads: the kind's `failureRecovery`, whether the
/// kind offers Switch model, whether the chat has a login to run (the harness catalog's or health row's login
/// command, `chatLoginCommand`: ``AgentPaneMetalRecords/logins``), and whether its agent is a built-in one whose
/// CLI reads an API key (`apiKeySignIn`). In order: Switch model when it leads, Compact, Sign in again, Use an API
/// key, Retry, then Switch model when it follows; one of them filled.
nonisolated enum AgentPaneMetalFailure {
    enum Kind: Equatable { case contextFull, rateLimited, unreachable, auth, other }
    enum Recovery: Equatable { case retry, switchModel, compact, signIn }

    /// failureCopy.ts `failureRecovery` for the ported kinds.
    static func recovery(_ kind: Kind) -> Recovery {
        switch kind {
        case .contextFull: .compact
        case .auth: .signIn
        case .rateLimited, .unreachable, .other: .retry
        }
    }

    /// TurnFailure's buttons for a failed turn the reader can retry: (id, label, filled), in React's order.
    static func actions(_ kind: Kind, canLogin: Bool, apiKey: Bool) -> [(id: String, label: String, primary: Bool)] {
        let recovery = recovery(kind)
        let offersSwitch = [.rateLimited, .unreachable, .auth].contains(kind)
        let signInFirst = recovery == .signIn && canLogin
        let localKey = recovery == .signIn && apiKey
        let offersRetry = recovery != .signIn || signInFirst
        let compactFirst = recovery == .compact
        let switchFirst = offersSwitch && kind != .unreachable && !signInFirst && (recovery == .switchModel || !offersRetry)
        var out: [(id: String, label: String, primary: Bool)] = []
        if switchFirst { out.append(("switch-model", "Switch model", true)) }
        if compactFirst { out.append(("compact", "Compact", true)) }
        if signInFirst { out.append(("sign-in", "Sign in again", true)) }
        if localKey { out.append(("api-key", "Use an API key", false)) }
        if offersRetry { out.append(("retry", "Retry", !(switchFirst || compactFirst || signInFirst))) }
        if offersSwitch, !switchFirst { out.append(("switch-model", "Switch model", false)) }
        return out
    }

    /// The card and the row under it for a failed `turn_result` (`result`: its `msg`). `prompt` is the failed
    /// prompt's seq (Retry resends it), `turn` the result's seq (Fork forks through it); `canLogin` whether the
    /// chat's harness has a login command.
    static func items(_ result: [String: Any], prompt: Int?, turn: String, harness id: String?, canLogin: Bool = false)
        -> [TranscriptItem] {
        let harness = harnessName(id)
        let builtIn = id.map { $0.lowercased().hasPrefix("claude") || $0.lowercased().hasPrefix("codex") } ?? false
        let text = result["errorText"] as? String ?? ""
        let code = (result["errorCode"] as? String ?? "").lowercased()
        let lower = text.lowercased()
        let status = text.range(of: #"\b40[13]\b"#, options: .regularExpression).map { String(text[$0]) }
        let auth = status != nil || lower.range(of: #"unauthori[sz]ed|forbidden|authenticat|\boauth\b"#,
                                                options: .regularExpression) != nil
        let kind: Kind
        let sentence: String
        if code.range(of: "context|too_long", options: .regularExpression) != nil || lower.contains("context window") {
            kind = .contextFull
            sentence = "This chat is too long for \(harness)’s context window. Compact it, then retry."
        } else if code.range(of: "rate|quota|capacity", options: .regularExpression) != nil
                    || lower.range(of: "rate limit|overloaded|capacity", options: .regularExpression) != nil {
            kind = .rateLimited
            sentence = "\(harness) is rate limited or out of capacity. Try again in a moment, or switch model."
        } else if code.range(of: "peer|unreachable|connect|network", options: .regularExpression) != nil {
            kind = .unreachable
            sentence = "\(harness) could not reach its server."
        } else if auth {
            kind = .auth
            sentence = "The provider refused \(harness)’s credentials (\(status ?? "401"))."
        } else {
            kind = .other
            sentence = text.isEmpty ? "The turn failed" : "\(harness) ran into a problem and stopped."
        }
        // cloudAgentLogin.ts `localApiKeyLogin`: only the built-in `claude` and `codex` (a route signs in its own way).
        let apiKey = ["claude", "codex"].contains(id.map { ($0 as NSString).lastPathComponent } ?? "")
        let actions = Self.actions(kind, canLogin: canLogin, apiKey: apiKey)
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

    /// The chat went on past these failed turns (a turn completed, or the agent answered): their cards are history
    /// (turns.ts `markRecovered`) and go, their "Failed after" rows stay. A turn that showed only its prompt keeps no
    /// footer buttons, only the room React keeps under its row (`quiet`: 57 from its line to the next prompt, Metal drew
    /// 41; verify on ea00197 fail-older-gap); one with work keeps its Fork, shown on hover like any older turn's
    /// (TurnRows.tsx `liveFailure`).
    static func recover(_ failures: [(card: String, footer: String, quiet: Bool)],
                        in items: inout [TranscriptItem]) -> [AgentPaneMetalRecords.Op] {
        var ops: [AgentPaneMetalRecords.Op] = []
        let mark = MacAgentPaneMarks.card, field = MacAgentPaneMarks.field
        func hide(_ index: Int) {
            items[index] = TranscriptItem(id: items[index].id, role: .assistant, kind: .tool, title: MacAgentPaneMarks.hidden,
                                          text: [])
        }
        for failure in failures {
            if let index = items.firstIndex(where: { $0.id == failure.card }) {
                hide(index)
                ops.append(.replace(index, items[index]))
            }
            guard let index = items.firstIndex(where: { $0.id == failure.footer }) else { continue }
            if failure.quiet {
                items[index].title = mark + ["footer-rest", "quiet"].joined(separator: field)
            } else {
                let fork = items[index].title.components(separatedBy: field).filter { $0.hasPrefix("fork:") }
                items[index].title = mark + (["footer-rest"] + fork).joined(separator: field)
            }
            ops.append(.replace(index, items[index]))
        }
        return ops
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
