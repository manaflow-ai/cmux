import Foundation

/// A one-line note acpmux wrote into the chat where something happened outside the agent's own
/// words, drawn as the Mac's agent pane draws it (webviews `conversation/CompactionNote.tsx`,
/// `rows/NoticeRow.tsx`): a compaction of the chat's context, a move to the fallback harness after
/// a usage limit, a permission policy the harness cannot keep, or a line from the host (cmux
/// Cloud after a resize). One quiet tool-row line, an icon and its words; nothing to tap.
public struct AgentNotice: Hashable, Sendable, Codable, Identifiable {
    /// Unique in the chat: the kind and the record's seq (`compaction-12`, the Mac's row ids).
    public var id: String
    public var kind: Kind
    public var at: Date

    public enum Kind: Hashable, Sendable, Codable {
        case compaction(Compaction)
        /// acpmux moved the chat onto its fallback harness after `from` hit a usage limit.
        case failover(from: String, to: String)
        /// The chat's harness cannot keep its permission `policy` (acpmux `policy_unenforced`).
        /// `ownSettings`: OpenCode's own settings decide what it asks.
        case policyUnenforced(policy: String, ownSettings: Bool)
        /// A line from outside the chat (acpmux `host_notice`).
        case host(String)
    }

    /// acpmux's `compaction` session update (`direct/sessionUpdates.ts` `compactionOf`).
    public struct Compaction: Hashable, Sendable, Codable {
        public enum State: String, Hashable, Sendable, Codable { case running, completed, failed }
        public var state: State
        /// `auto` or `manual`.
        public var trigger: String?
        /// A wrapper's reason: `account_switch` (subrouter moved the chat to another account) or
        /// `cache_expiry` (acpmux's prompt cache timer).
        public var reason: String?
        public var error: String?
        public var preTokens: Int?
        public var postTokens: Int?
        /// The turn ended before the compaction's end was heard: neither a failure nor a
        /// completion is claimed ("Compaction ended").
        public var inferred: Bool

        public init(state: State, trigger: String? = nil, reason: String? = nil, error: String? = nil,
                    preTokens: Int? = nil, postTokens: Int? = nil, inferred: Bool = false) {
            self.state = state
            self.trigger = trigger
            self.reason = reason
            self.error = error
            self.preTokens = preTokens
            self.postTokens = postTokens
            self.inferred = inferred
        }
    }

    public init(id: String, kind: Kind, at: Date) {
        self.id = id
        self.kind = kind
        self.at = at
    }

    public var isRunningCompaction: Bool {
        if case .compaction(let compaction) = kind { return compaction.state == .running }
        return false
    }

    /// A compaction that failed and said why (or said it failed): the Mac tints its icon red. One
    /// whose end was never heard claims no failure.
    public var isFailure: Bool {
        if case .compaction(let compaction) = kind { return compaction.state == .failed && !(compaction.inferred && compaction.error == nil) }
        return false
    }

    /// Whether the note stays beside a finished turn's "Worked for" fold (turns.ts `staysOut`): a
    /// move to another harness, a policy the harness cannot keep and a host's line change what the
    /// person should know; a compaction is the turn's own work and folds with it.
    public var staysOutOfFold: Bool {
        if case .compaction = kind { return false }
        return true
    }

    /// The Mac pane's words (its en strings: `compaction.*`, `failover.continued`,
    /// `policyUnenforced.*`).
    public var text: String {
        switch kind {
        case .compaction(let compaction):
            return Self.text(compaction)
        case .failover(let from, let to):
            return "Continued on \(to) after \(from) hit a usage limit"
        case .policyUnenforced(let policy, let ownSettings):
            let name = Self.policyNames[policy] ?? policy
            return ownSettings
                ? "OpenCode's own settings decide what it asks, so \u{201C}\(name)\u{201D} has no effect"
                : "This agent never asks before a change, so \u{201C}\(name)\u{201D} has no effect"
        case .host(let line):
            return line
        }
    }

    /// The icon the Mac draws before the words (SF Symbols for its `SummaryToggle`, `ArrowRight`
    /// and `Lock`); a host's line has none.
    public var symbol: String? {
        switch kind {
        case .compaction: "rectangle.compress.vertical"
        case .failover: "arrow.right"
        case .policyUnenforced: "lock"
        case .host: nil
        }
    }

    /// The live line's words while a compaction runs (`Thinking.tsx` `idleLabel`).
    public static func runningText(_ compaction: Compaction) -> String {
        switch compaction.reason {
        case "account_switch": "Compacting the conversation to continue on another account\u{2026}"
        case "cache_expiry": "Compacting the conversation before the prompt cache expires\u{2026}"
        default: "Compacting conversation\u{2026}"
        }
    }

    static func text(_ compaction: Compaction) -> String {
        switch compaction.state {
        case .running:
            return runningText(compaction)
        case .failed:
            if compaction.inferred, compaction.error == nil { return "Compaction ended" }
            return compaction.error.map { "Compaction failed: \($0)" } ?? "Compaction failed"
        case .completed:
            let done = switch compaction.reason {
            case "account_switch": "Conversation compacted to continue on another account"
            case "cache_expiry": "Conversation compacted before the prompt cache expired"
            default: "Conversation compacted"
            }
            guard let before = compaction.preTokens, let after = compaction.postTokens else { return done }
            return "\(done) \u{00B7} context \(compactTokens(before)) \u{2192} \(compactTokens(after))"
        }
    }

    /// `compactionNoteModel.ts` `compactTokens`: 27183 → "27k", 2470 → "2.5k"; under a thousand as is.
    static func compactTokens(_ tokens: Int) -> String {
        guard tokens >= 1000 else { return String(tokens) }
        let thousands = Double(tokens) / 1000
        if thousands < 10 {
            let tenths = (thousands * 10).rounded() / 10
            return (tenths == tenths.rounded() ? String(Int(tenths)) : String(format: "%.1f", tenths)) + "k"
        }
        return "\(Int(thousands.rounded()))k"
    }

    /// The Mac's names for acpmux's permission policies (`policy.*`).
    static let policyNames: [String: String] = [
        "ask": "Ask", "approve-reads": "Approve reads", "approve-edits": "Approve edits", "deny-all": "Deny all",
    ]
}
