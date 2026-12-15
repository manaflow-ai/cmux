/// Whether a chat tab of this Mac reads as a Cloud chat in the tab strip (cmux#51000). A Cloud chat started from the New Tab
/// composer never moves to a Cloud machine's pane: this Mac's tab sends, shows the start's card, then shows the chat in place
/// (``CloudFrontedChats``, cmux#47677). Its pane's daemon is this Mac's, so the machine badge that marks a chat in a Cloud
/// machine's pane (`TabItem.setMachineBadge`) never drew; this marks it from the Send: starting, failed, and running.
/// Only the tab wears it: its workspace's sidebar row never draws a cloud (cmux#55668).
public nonisolated struct CloudChatTabMark: Equatable, Sendable {
    /// The Cloud machine the chat runs on, once it shows in place (its color pick colors the cloud); nil while it starts or after a failure.
    public var machine: String?

    public init(machine: String?) { self.machine = machine }

    /// The mark of an agent tab of this Mac: `frontedMachine`, the machine of the Cloud chat it shows in place; `sentToCloud`, its Send
    /// started a Cloud chat that is starting or failed (``AgentCloudStartTitles/sentToCloud(_:)``), from the New Tab page or a new chat's
    /// composer; `localSession`, it runs a chat of its own here (a later local Send after a failed start: a local chat, with no cloud).
    public static func mark(agent: Bool, frontedMachine: String?, sentToCloud: Bool, localSession: Bool) -> Self? {
        guard agent else { return nil }
        if let frontedMachine { return Self(machine: frontedMachine) }
        return sentToCloud && !localSession ? Self(machine: nil) : nil
    }

    /// The harness of a Cloud v2 chat (cloud-ts/apps/cmux-bridge `HARNESS_ID`): its acpmux session runs on this Mac's daemon,
    /// but the agent runs on a Cloud v2 machine, so its tab wears the cloud from the start, like a Cloud chat shown in place.
    public static let cloudV2Harness = "cloud-v2"

    /// Whether `harness` is the Cloud v2 bridge's.
    public static func isCloudV2(harness: String?) -> Bool { harness == cloudV2Harness }

    /// A Cloud v2 model id without the bridge's agent prefix (`claude/claude-opus-5-5` is `claude-opus-5-5`); others as they are.
    public static func cloudV2ModelID(_ model: String) -> String {
        guard let slash = model.firstIndex(of: "/"), ["claude", "codex"].contains(String(model[..<slash])) else { return model }
        return String(model[model.index(after: slash)...])
    }
}
