/// Localized tab drop messages (Refusals table, en + ja reviewed): drops
/// that fail, and the note of a drop that keeps the tabs in place.
public nonisolated struct TabDropStrings {
    public nonisolated init() {}
    public static var otherMachine: String { RefusalStrings.text("refusal.tabDrop.otherMachine", "Tabs can't move to a pane on another machine.") }
    public static var targetGone: String { RefusalStrings.text("refusal.tabDrop.targetGone", "The drop target closed before the drop.") }
    public static var noTarget: String { RefusalStrings.text("refusal.tabDrop.noTarget", "Nothing here can take the tab.") }
    public static var failed: String { RefusalStrings.text("refusal.tabDrop.failed", "The move did not finish. The app log has the details.") }
    public static var stay: String { RefusalStrings.text("tabDrop.stay", "Already Here") }
}
