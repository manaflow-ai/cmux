import AppKit
import CmuxNextDesign

// The session tree's needs-you tray (`SidebarNeedsYou`, SidebarNeedsYouTrayView): docked at the
// bottom of the list and recomputed whenever rows change, a row patches in place, or the tree
// passes again. It never moves a row: the list's scroll range grows by its height.
extension SidebarView {
    func buildNeedsYou() {
        addSubview(needsYouTray)
        needsYouTray.onOpen = { [weak self] id in
            guard let self else { return }
            SidebarSessionTree.shared.reveal(id, lists: self.model.listsHolding(id))
            self.model.click(id)
        }
        // Keep the list's row patch handler first: it updates the realized row in place. The tray gets
        // the old/new values separately and refreshes only when the row crosses a needs-you state.
        let listPatch = model.onRowsPatched
        model.onRowsPatched = { rows in
            listPatch?(rows)
        }
        let previousPatch = model.onRowsPatchedWithPrevious
        model.onRowsPatchedWithPrevious = { [weak self] changes in
            previousPatch?(changes)
            guard let self, SidebarNeedsYou.shouldRefresh(for: changes, tree: SidebarSessionTree.shared.drawn) else { return }
            self.needsYouRefresh.scheduleIfIdle(after: .milliseconds(100)) { @MainActor [weak self] in self?.refreshNeedsYou() }
        }
    }

    /// The workspaces whose waiting session's one pending tool permission the App can answer: their
    /// tray items get Allow and Deny, and y and n while focused, for that request (its id) only. The App
    /// reads them (cmuxterm-hq#7794).
    public func showAnswerable(_ workspaces: [WorkspaceID: String]) {
        needsYouTray.setAnswerable(workspaces)
    }

    /// A tray item's Allow (true) or Deny of the request (its id) the item showed. Nil drops them.
    public var onAnswer: ((WorkspaceID, String, Bool) -> Void)? {
        get { needsYouTray.onAnswer }
        set { needsYouTray.onAnswer = newValue }
    }

    func refreshNeedsYou() {
        let before = needsYouTray.preferredHeight
        let tree = SidebarNeedsYou.trayTree(SidebarSessionTree.shared.drawn, sessionTree: DesignSettings.shared.sidebarSections.sessionTree)
        needsYouTray.show(SidebarNeedsYou.make(model.sections, tree: tree))
        if needsYouTray.preferredHeight != before { needsLayout = true }
    }

    /// Over the bottom of `listFrame`; the list scrolls past it. Edit mode's bar takes that place, so
    /// the tray steps aside while it shows (the bar's own layout, SidebarView+EditItems).
    func layoutNeedsYou(over listFrame: NSRect) {
        // The tray lies over the list: it steps out while the Priority page has the list's place.
        let height = isEditingItems || showsPriorityPage ? 0 : needsYouTray.preferredHeight, inset = Metrics.space2
        needsYouTray.frame = NSRect(x: listFrame.minX + inset, y: listFrame.maxY - height - (height > 0 ? inset : 0),
                                    width: max(0, listFrame.width - 2 * inset), height: height)
        let bottom = height > 0 ? height + 2 * inset : 0
        if scrollView.contentInsets.bottom != bottom { scrollView.contentInsets.bottom = bottom }
    }
}
