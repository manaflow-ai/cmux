import AppKit
import CmuxNextDesign

extension WorkspaceRowView {
    /// The row's callbacks for workspace `id` in `list`, set on every dequeue
    /// (`SidebarListView.wire`) so a recycled view never keeps a previous
    /// row's target.
    func wire(_ id: WorkspaceID, in list: SidebarListView) {
        let locked = list.model.isOnboardingLocked; hidesHoverControls = locked
        onClose = locked ? nil : { [weak list] in list?.model.send(.close([id])) }
        onMore = (locked || list.contextMenuProvider == nil) ? nil : { [weak list] in list.map { SidebarRowMenu(list: $0).show(for: id) } }
        onSelect = { [weak list] in list?.model.click(id) }
        // Redraw now: left to the tree's observation, the fold would wait out the calm-movement hold until pointer leaves.
        // The row's own chevron says which way it goes: a parent below the top level starts folded.
        onToggleTree = locked ? nil : { [weak list, weak self] in
            SidebarSessionTree.shared.toggle(id, folded: self?.treeFold == .collapsed)
            list?.reload(animated: true)
        }
        onToggleAudio = locked ? nil : { [weak list] in list?.model.send(.toggleWorkspaceAudio(id)) }
        agentSignatures = list.model.agentSignatures
        badgeRules = list.rowPool.badgeRules
        // The drive indicator's menu: Go to shows the agent's tab, Stop ends what it drives; each row a registered action.
        driveIndicator.makeItem = locked ? nil : { [weak list] command, title in list?.driveMenuItem?(id, command, title) }
        // An expanded row's hover pin (cx-13w3): nil while the App offers none.
        isPinned = locked ? nil : { [weak list] in list?.model.workspacePin?.isPinned(id) }
        onPin = locked ? nil : { [weak list] in list?.model.workspacePin?.toggle(id) }
        // The leading pin of a row pinned in its group only unpins, as a loose pinned row's does (`SidebarRegionView.unpin`).
        // No Unpin action from the App: the pin takes no click.
        onUnpin = (locked || (list.model.workspaceSetPinned == nil && list.model.workspacePin == nil)) ? nil : { [weak list] in
            guard let model = list?.model else { return }
            if let set = model.workspaceSetPinned { set(id, false) } else { model.workspacePin?.toggle(id) }
        }
    }

    /// Reads the agent mark, presence dot, row badge and stack size settings;
    /// one shared observation (`SidebarTunablesWatch`) redraws the live rows
    /// when one changes, not one new registration per configure.
    func observedTunables() -> SidebarTunablesWatch.Values {
        SidebarTunablesWatch.shared.values(for: self)
    }
}
