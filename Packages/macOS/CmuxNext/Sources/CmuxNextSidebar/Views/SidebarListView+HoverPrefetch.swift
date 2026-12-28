import AppKit

/// The sidebar's half of hover prefetch (HQ#5914, finding 2): which chat the person is likely to
/// open next, as the tab its row stands for. The pointer resting on a workspace row, or an arrow key
/// step heading for the row after the one it just showed. The app forwards it to the agent chat on
/// screen, whose page decides whether and when to read it (hoverPrefetch.ts); nothing here waits,
/// times or counts. O(1) per hovered row: the row's workspace comes from `workspaces`.
extension SidebarListView {
    func clearHovered(_ view: SidebarRowView) {
        scrollHoverGeneration &+= 1; scrollHoverForward.cancel(); hoveredKey = nil; view.clearHoverImmediately(); forwardHover(nil)
    }

    func forwardHover(_ key: SidebarRowKey?) {
        var workspace: WorkspaceID?
        if case let .workspace(id)? = key { workspace = id }
        onHoverWorkspace?(workspace)
        guard let onHoverTab else { return }
        let tab = workspace.flatMap { workspaces[$0]?.focusedTab }
        hoverTabSent = tab
        onHoverTab(tab)
    }

    /// After a reload: the hovered row's workspace may show another tab now (a tab switched or
    /// opened in it), which is the chat its click opens; report it when it changed.
    func refreshHoverTab() {
        guard onHoverTab != nil, case let .workspace(id)? = hoveredKey, workspaces[id]?.focusedTab != hoverTabSent else { return }
        forwardHover(hoveredKey)
    }

    /// An Up or Down step shows the row it lands on at once, so the row one further in its direction
    /// is the likely next one (a held arrow key reads ahead of itself). Not the pointer's row, so it
    /// leaves `hoverTabSent` alone.
    func forwardStepAhead(_ delta: Int, in order: [WorkspaceID]) {
        guard let active = model.activeWorkspaceID, let at = order.firstIndex(of: active) else { return }
        let next = at + delta
        let ahead = order.indices.contains(next) ? order[next] : nil
        if let ahead { onHoverWorkspace?(ahead) } // the row it heads for warms as a resting pointer's does (workspace-prewarm-DESIGN.md)
        onHoverTab?(ahead.flatMap { workspaces[$0]?.focusedTab })
    }
}

extension SidebarViewComponents {
    /// The workspace of the row under the pointer (``SidebarListView/onHoverWorkspace``).
    public var onHoverWorkspace: ((WorkspaceID?) -> Void)? {
        get { list.onHoverWorkspace }
        set { list.onHoverWorkspace = newValue }
    }

    /// The listed workspaces in the order the sidebar shows them (pinned first). O(rows): read it once per warm-up
    /// intent, never per pointer move.
    public var workspaceListOrder: [WorkspaceID] { list.selectionOrder }

    /// The tab of the row the person is likely to open next (``SidebarListView/onHoverTab``).
    public var onHoverTab: ((TabID?) -> Void)? {
        get { list.onHoverTab }
        set { list.onHoverTab = newValue }
    }
}
