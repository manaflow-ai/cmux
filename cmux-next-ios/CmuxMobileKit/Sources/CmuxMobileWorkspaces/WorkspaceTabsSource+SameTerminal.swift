#if os(iOS)
import CmuxMobileModel
import Foundation

/// The same terminal under another tab id (pair runs, 2026-12-14: the first `kill -9` of a Mac's
/// terminal daemon gave the terminal on screen surface 6428 where it had been 7).
///
/// A tab's id is its surface's number, and a Mac daemon that restarted numbers its surfaces again.
/// The list then held tab `s7` no longer and a tab `s6428` it had not held: to this screen one tab
/// closed and another opened. The selected tab was kept for its grace and then let go, the new
/// tab got a page and a session of its own, never first responder, and keys typed on a hardware
/// keyboard reached nothing. The Mac says which terminal a tab shows (`WorkspaceTab.terminalID`):
/// a listed terminal tab whose terminal this screen shows under a tab that is no longer listed is
/// that tab, and takes its place and its views as they are.
extension WorkspaceTabsSource {
    /// Moves each terminal tab this screen shows, and `published` lists under another id, to that id.
    func followMovedTerminals(in published: Workspace?) {
        guard let published, let shown = workspaceSnapshot else { return }
        let listed = Set(published.tabs.map(\.id))
        let known = Set(shown.tabs.map(\.id))
        for old in shown.tabs where old.kind == .terminal && !listed.contains(old.id) && !removedHere.contains(old.id) {
            guard let terminal = old.terminalID,
                  let now = published.tabs.first(where: { $0.kind == .terminal && $0.terminalID == terminal }),
                  !known.contains(now.id) else { continue }
            moveTerminal(from: old.id, to: now, in: published)
        }
    }

    /// Tab `oldID`'s terminal is `tab` now: its page, key row, composer and draft, its SwiftUI
    /// identity (so nothing is rebuilt and the first responder stays) and the selection.
    private func moveTerminal(from oldID: String, to tab: WorkspaceTab, in workspace: Workspace) {
        newTabViewIDs[tab.id] = newTabViewIDs.removeValue(forKey: oldID) ?? oldID
        if let pane = newTabPanes.removeValue(forKey: oldID) { newTabPanes[tab.id] = pane }
        // The page's own state on this screen (its composer's focus) goes with it.
        moveSurface(from: oldID, to: tab.id)
        terminal.sameTerminal(from: oldID, to: tab, in: workspace)
        if selectedTabID == oldID { selectedTabID = tab.id }
        if addressEditingRequest == oldID { addressEditingRequest = tab.id }
        tabsLog.notice("terminal tab \(oldID, privacy: .public) is now \(tab.id, privacy: .public): the same terminal")
    }
}
#endif
