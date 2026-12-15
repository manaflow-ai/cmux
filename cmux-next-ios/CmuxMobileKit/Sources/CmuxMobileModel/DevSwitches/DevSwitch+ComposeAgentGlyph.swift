import Foundation

extension DevSwitch {
    /// The mark on the New Workspace panel's agent rows, New Agent Chat and New Agent Workspace
    /// (CmuxMobileWorkspaces `ComposeAgentGlyph` reads it). Aziz, 2026-12-15: the agent symbol is the one
    /// he likes least; every other row keeps its glyph. It wins over New Workspace Glyphs on those rows.
    public static let composeAgentGlyph = DevSwitch("compose.agentGlyph", title: "Agent Glyph", default: "symbols", [
        "symbols": "SF Symbols (today)", "glance": "1 · Glance", "buddy": "2 · Buddy", "loop": "3 · Loop",
        "satellite": "4 · Satellite", "transcript": "5 · Transcript", "runner": "6 · Runner",
    ])
}
