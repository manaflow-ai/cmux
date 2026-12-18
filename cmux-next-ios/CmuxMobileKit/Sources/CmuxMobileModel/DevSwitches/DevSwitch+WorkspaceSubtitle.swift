import Foundation

extension DevSwitch {
    /// The line under an open workspace's title in the bar (`WorkspaceSubtitle`): three ways to say
    /// the most important things about it in one short line, to compare by hand (Aziz, 2026-12-18, after
    /// Slack's channel header: "5 members • 3 tabs"). `plain` is the Mac and tab count it showed before.
    public static let workspaceSubtitle = DevSwitch("workspace.subtitle", title: "Workspace Subtitle", default: "status", [
        "status": "A · Agents first (default)", "place": "B · Mac and branch", "counts": "C · Counts",
        "plain": "Mac · tabs (before)",
    ])
}
