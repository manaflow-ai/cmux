import Foundation

/// The prior chat's launch columns (CMUX-119), on the launch marks' clock. Leo, 2026-11-16: "when i
/// restart/re-launch... im expecting my prior workspace and the probable agent chat session that i had
/// running. so THAT's the importtnt one". The marks are the ones the quit-reopen harness reads
/// (scripts/ci/quit_gamut_check.py): `agent_pane.painted`, the chat's page drawn with its recent messages, and
/// `agent_pane.transport_open`, its stream connected; ``frontMark`` says the chat was the tab in front.
public nonisolated struct LaunchPriorChat {
    public nonisolated init() {}
    /// An agent chat (not a new tab's page) went on screen before the launch's pane region was ready: the
    /// restored front tab is a chat (`AgentPaneView.viewDidMoveToWindow`).
    public static let frontMark = "launch.front_chat_shown"
    /// The marks both columns need.
    public static let marks: Set<String> = [frontMark, "agent_pane.painted", "agent_pane.transport_open"]

    /// (the chat in front and drawn, the same chat live: drawn and its stream open); nil unless every one of
    /// ``marks`` is in `marks`.
    public static func times(_ marks: [String: Double]) -> (painted: Double, live: Double)? {
        guard let front = marks[frontMark], let painted = marks["agent_pane.painted"],
              let open = marks["agent_pane.transport_open"] else { return nil }
        let shown = max(front, painted)
        return (shown, max(shown, open))
    }
}
