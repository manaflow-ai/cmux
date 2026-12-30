import AppKit

/// The sidebar's half of hover prefetch (HQ#5914, finding 2): which chat the person is likely to
/// open next, as the tab its row stands for. The pointer resting on a workspace row, or an arrow key
/// step heading for the row after the one it just showed. The app forwards it to the agent chat on
/// screen, whose page decides whether and when to read it (hoverPrefetch.ts); nothing here waits,
/// times or counts. O(1) per hovered row: the row's workspace comes from `workspaces`.
extension SidebarListView {
    /// Hover after a pointer event (`windowPoint`), or after rows moved or
    /// scrolled under a possibly still pointer (no point: the coordinator's
    /// pointer location, and the card re-hit-tests as a geometry change).
    func updateHover(_ windowPoint: NSPoint? = nil) {
        let resolvedWindowPoint = window.map { windowPoint ?? $0.convertPoint(fromScreen: hoverCards.currentPointer()) }
        if let resolvedWindowPoint, let hoverOccluded, hoverOccluded(resolvedWindowPoint) {
            setHovered(nil)
            // Off the rows, as the pointer leaving the list: a shown row card closes on its grace.
            hoverCards.pointerMoved(to: nil)
            return
        }
        defer {
            if let windowPoint, let window {
                hoverCards.pointerMoved(to: window.convertPoint(toScreen: windowPoint))
            } else if !hoverFollowsScroll || hoverCards.machine.activeTarget != nil {
                hoverCards.geometryChanged(in: window)
            }
        }
        guard drag == nil, let resolvedWindowPoint else { return setHovered(nil) }
        let point = convert(resolvedWindowPoint, from: nil)
        guard visibleRect.contains(point) else { return setHovered(nil) }
        let key = hoverHit(at: point)?.key
        let blockWorkspace: WorkspaceID? = if case .block? = key { self.blockWorkspace(at: point) } else { nil }
        setHovered(key, blockWorkspace: blockWorkspace)
    }

    func setHovered(_ key: SidebarRowKey?, blockWorkspace: WorkspaceID? = nil) {
        let nextBlock: WorkspaceID? = if case .block? = key { blockWorkspace } else { nil }
        let wasSuppressed = scrollTick.hoverControlsSuppressed
        let keyChanged = key != hoveredKey
        if !keyChanged && nextBlock == hoveredBlockWorkspace {
            if !hoverFollowsScroll && wasSuppressed {
                scrollTick.hoverControlsSuppressed = false
                if let key {
                    if case .group = key { groupEditor.prepareSurface() }
                    rowViews[key]?.revealScrollHoverControls()
                }
            }
            return
        }
        scrollTick.hoverControlsSuppressed = hoverFollowsScroll
        if keyChanged, let hoveredKey, let view = rowViews[hoveredKey] { setHover(false, on: view) }
        hoveredKey = key
        hoveredBlockWorkspace = nextBlock
        if keyChanged, let key, let view = rowViews[key] { setHover(true, on: view) }
        // A pointer over a group header may open its editor next: defer warming while rows fly under a scroll.
        if keyChanged, !hoverFollowsScroll, case .group? = key { groupEditor.prepareSurface() }
        scrollHoverGeneration &+= 1
        guard hoverFollowsScroll else {
            scrollHoverForward.cancel()
            return forwardHover(key)
        }
        // A scroll moved this row under a still pointer: forward and reveal hover controls once it rests (`scrollHoverSettle`).
        let generation = scrollHoverGeneration
        scrollHoverForward.schedule(after: scrollHoverSettle) { @MainActor [weak self] in
            guard let self, self.scrollHoverGeneration == generation else { return }
            self.scrollTick.hoverControlsSuppressed = false
            if let rested = self.hoveredKey {
                if case .group = rested { self.groupEditor.prepareSurface() }
                self.rowViews[rested]?.revealScrollHoverControls()
            }
            self.forwardHover(self.hoveredKey)
        }
    }
    private func setHover(_ hovered: Bool, on view: SidebarRowView) {
        if hoverFollowsScroll { view.fadesNextFill = false; view.fadesNextHover = false }
        view.isHovered = hovered
        if hoverFollowsScroll { view.fadesNextFill = false; view.fadesNextHover = false }
    }

    func clearHovered(_ view: SidebarRowView) {
        scrollHoverGeneration &+= 1; scrollHoverForward.cancel(); hoveredKey = nil; hoveredBlockWorkspace = nil; view.clearHoverImmediately(); forwardHover(nil)
    }

    func forwardHover(_ key: SidebarRowKey?) {
        let workspace: WorkspaceID? = switch key {
        case .workspace(let id)?: id
        case .block?: hoveredBlockWorkspace
        default: nil
        }
        forwardWorkspaceHover(workspace)
    }

    /// Forwards a hovered workspace target (from a list row, pinned block item, Needs You tray, or minimal rail)
    /// to both `onHoverWorkspace` and `onHoverTab` (resolving focused tab across list, pinned blocks, and model).
    func forwardWorkspaceHover(_ workspace: WorkspaceID?) {
        onHoverWorkspace?(workspace)
        guard let onHoverTab else { return }
        let tab = workspace.flatMap { workspaces[$0]?.focusedTab ?? hoverCardRow($0)?.focusedTab ?? model.workspace($0)?.focusedTab }
        hoverTabSent = tab
        onHoverTab(tab)
    }

    /// Forwards a hovered or keyboard-highlighted tab inside a workspace hover card so non-focused
    /// tabs prewarm before click/Return, restoring the hovered sidebar row (or clearing) on leave.
    func forwardHoverCardTab(_ tab: TabID?, workspace: WorkspaceID) {
        if let tab {
            onHoverWorkspace?(workspace)
            hoverTabSent = tab
            onHoverTab?(tab)
        } else if hoveredKey != nil {
            forwardHover(hoveredKey)
        } else {
            forwardWorkspaceHover(nil)
        }
    }

    /// After a reload: the hovered row's workspace (listed or pinned) may have disappeared or switched
    /// its focused tab in place; clear a vanished pinned workspace or re-report the changed tab.
    func refreshHoverTab() {
        let hoveredWorkspace: WorkspaceID? = switch hoveredKey {
        case .workspace(let id)?: id
        case .block?: hoveredBlockWorkspace
        default: nil
        }
        guard let hoveredWorkspace else { return }
        let current = workspaces[hoveredWorkspace] ?? hoverCardRow(hoveredWorkspace)
        if current == nil {
            if case .block? = hoveredKey { hoveredBlockWorkspace = nil }
            forwardWorkspaceHover(nil)
            return
        }
        guard onHoverTab != nil, current?.focusedTab != hoverTabSent else { return }
        forwardHover(hoveredKey)
    }

    /// An Up or Down step shows the row it lands on at once, so the row one further in its direction
    /// is the likely next one (a held arrow key reads ahead of itself). Not the pointer's row, so it
    /// leaves `hoverTabSent` alone.
    func forwardStepAhead(_ delta: Int, in order: [WorkspaceID]) {
        guard let active = model.activeWorkspaceID, let at = order.firstIndex(of: active) else { return }
        let next = at + delta
        let ahead = order.indices.contains(next) ? order[next] : nil
        onHoverWorkspace?(ahead) // the row it heads for warms as a resting pointer's does (workspace-prewarm-DESIGN.md); nil clears at list end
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

    /// Forwards a hovered workspace target from an external sidebar view (such as the minimal rail).
    func forwardExternalWorkspaceHover(_ workspace: WorkspaceID?) {
        list.forwardWorkspaceHover(workspace)
    }
}
