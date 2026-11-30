public import Foundation

/// When the Chiefs in a group answer: the owner's `settings.wake_policy`
/// (plans/cmux-next/chief-group-chats-DESIGN.md section 3).
///
/// The rule (cmux-home-rules `chat::responders`, asked through ``HomeChatRules``) mirrors home-core `wakesFor`, which the owner runs: a Chief that is
/// @mentioned, or whose message is replied to, always answers; otherwise the
/// policy decides. A Chief's own message never wakes a Chief by the policy, so
/// two Chiefs cannot loop (the owner's turn budget also stops them).
///
/// ```swift
/// let who = HomeChatRules.chiefResponders(.auto, among: summary.participants, author: me, mentioned: [release])
/// ```
public enum ChiefReplyPolicy: String, Hashable, Sendable, Codable, CaseIterable {
    /// With one person and one Chief, the Chief answers every message; with more, only a mention or a reply.
    case auto
    /// Only a mention or a reply to the Chief's own message.
    case mentions
    /// Every Chief answers every person's message.
    case all

    /// The owner's default for a new group.
    public static let `default` = ChiefReplyPolicy.auto

    /// The policy a CLI or palette argument names (`auto`, `mentions`, `all`; any case, trimmed); nil otherwise.
    public init?(argument: String) {
        self.init(rawValue: argument.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }
}
