import AppKit
import CmuxNextAgentPane
import CmuxNextTabs

extension AgentTabStore {
    /// The agent views on screen but `isIncognito`'s, by saved-page slot, captured concurrently after flushing their HTML snapshots (`AgentPaneLaunchImages`).
    func shownPageImages(but isIncognito: (AgentTabKey) -> Bool) async -> [String: NSImage?] {
        let shown = views.compactMap { key, view -> (slot: String, view: AgentPaneView)? in guard view.window?.isVisible == true, !view.isHiddenOrHasHiddenAncestor, case let scoped = resolvedKey(key), !isIncognito(scoped) else { return nil }; return (launchImages.slot(scoped.key, machine: scoped.machine), view) }
        return await AgentPaneLaunchImages.captureShownForQuit(shown, requestSnapshots: true)
    }
}
