public import CmuxNextActions
public import CmuxNextBridge
import CmuxNextWindowRules
import os

private let closeKeyLog = Logger(subsystem: "com.cmuxterm.app.next", category: "close-key")

// Cmd-W and Shift-Cmd-W naming no object in a main window: the one close-key rule (cmux-window-rules `close_key`,
// plans/cmux-next/close-keys.md). The key window table asks it before the action's handler (`WindowKeyTable.install`),
// so the keys, the menu bar, the palette and an untargeted CLI or MCP run get one answer.
extension WindowDockFrame {
    /// The route of close action `id` in this window: hide the Chief panel, close the window as its close button
    /// does (`closeWindow`), or nil to run the handler (also for any other action).
    ///
    /// - Parameters:
    ///   - person: A person's run (only a person's keys can be in the Chief panel).
    ///   - counts: What the window holds (``CloseKeyCounts``).
    ///   - topPage: A top page shows over the workspace.
    ///   - settling: A creation or close the key may act on is still under way: the handler decides.
    public func closeKeyRoute(_ id: ActionID, person: Bool, counts: CloseKeyCounts, shownIsHome: Bool, topPage: Bool, settling: Bool,
                              closeWindow: @escaping @MainActor () -> Void) -> KeyWindowRoute? {
        guard var facts = WindowRules.CloseKeyFacts(action: id.rawValue) else { return nil }
        facts.chiefPanelHasKeys = person && frameChiefPanelHasKeys
        (facts.settling, facts.topPage, facts.shownIsHome) = (settling, topPage, shownIsHome)
        (facts.shownTabs, facts.tabsThisKeyCloses) = (counts.shownTabs, counts.tabsThisKeyCloses)
        (facts.otherWorkspaces, facts.otherHomeTabs) = (counts.otherWorkspaces, counts.otherHomeTabs)
        let decision = WindowRules().closeKey(facts)
        closeKeyLog.debug("close key \(id.rawValue, privacy: .public): \(String(describing: facts), privacy: .public) -> \(decision.rawValue, privacy: .public)")
        switch decision {
        case .run: return nil
        case .hideChiefPanel: return .run { [weak self] in self?.hideChiefPanel() }
        case .closeWindow: return .run(closeWindow)
        }
    }
}
