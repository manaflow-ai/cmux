public import CmuxNextAgentPane
import Foundation

/// What this Mac's acpmux says of the session an open names (`_acpmux/resolve` by exact id).
public enum AgentSessionLookup: Equatable, Sendable {
    /// acpmux holds it; `harness` is the agent it runs, as acpmux reports it.
    case known(harness: String?)
    /// acpmux answered that it holds no such session.
    case unknown
    /// No answer (no daemon yet, a timeout, another Mac's chat): nothing is refused on it.
    case unanswered

    /// The harness a new tab's record carries, so `cmux --json tab list` names it and its `agent_link`.
    public var harness: String? {
        if case .known(let harness) = self { return harness.flatMap { $0.isEmpty ? nil : $0 } }
        return nil
    }

    /// Whether an open of it is refused: only a definite "no such session".
    public var refuses: Bool { self == .unknown }

    /// Whether a chat tab bound to a session in this state is dead (its tab shows nothing): acpmux answered that it
    /// holds no such session. A tab bound to no session yet is a New Tab chat, not a dead one.
    public static func isDead(boundTo session: String?, lookup: AgentSessionLookup) -> Bool {
        session != nil && lookup == .unknown
    }
}

extension AgentSessionLookup {
    /// What this Mac's acpmux (`environment`; nil: a Chief's or another Mac's chat, not read here) says of `session`.
    @concurrent public static func read(_ session: String?, in environment: AcpmuxEnvironment?) async -> AgentSessionLookup {
        guard let session, let environment else { return .unanswered }
        do {
            guard let found = try await AcpmuxSessionPage(socketPath: environment.socketPath).session(session) else { return .unknown }
            return .known(harness: found.peer == nil ? found.chat.harness : nil)
        } catch {
            return .unanswered
        }
    }
}

/// What `agent.openSessionTab` does with `session` (feedback restored-chats-dead): refuse an id this Mac's acpmux holds
/// no session of (it made a tab that showed nothing and answered `ran: true`), record the agent acpmux says runs it (so
/// `cmux --json tab list` names its `harness` and `agent_link`), and rebind a target chat tab whose own session acpmux
/// does not hold in place (it made a second tab beside the dead one).
public struct AgentSessionTabPlan: Sendable {
    /// The refusal to answer instead of opening, if any.
    public let refusal: String?
    /// The harness the new tab records.
    public let harness: String?
    /// Whether the new tab takes the target tab's slot and the target closes.
    public let replacesTarget: Bool

    public init(refusal: String?, harness: String?, replacesTarget: Bool) {
        (self.refusal, self.harness, self.replacesTarget) = (refusal, harness, replacesTarget)
    }

    /// The plan from what acpmux says of `session` and of the target chat tab's session (`target`: nil when the
    /// target names no chat tab; its `session` nil for a New Tab chat), both read through `read`, this Mac's acpmux.
    /// A target whose chat is not this Mac's (`isLocal` false: a Chief home's or another machine's) is never judged
    /// dead by it: this Mac's acpmux not holding it says nothing of the acpmux that does.
    public static func make(session: String, target: (session: String?, isChat: Bool, isLocal: Bool)?,
                            read: @Sendable (String?) async -> AgentSessionLookup) async -> AgentSessionTabPlan {
        let known = await read(session)
        if known.refuses { return AgentSessionTabPlan(refusal: AgentSessionOpenRefusal.noSuchSession(session).description, harness: nil, replacesTarget: false) }
        guard let target, target.isChat, target.isLocal, target.session != session else { return AgentSessionTabPlan(refusal: nil, harness: known.harness, replacesTarget: false) }
        let dead = AgentSessionLookup.isDead(boundTo: target.session, lookup: await read(target.session))
        return AgentSessionTabPlan(refusal: nil, harness: known.harness, replacesTarget: dead)
    }
}
