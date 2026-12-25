import Foundation

/// Applies one intent to the store's records and undoes it exactly
/// (DaemonStore+Intents.swift lifts and restores the overlay around every
/// daemon apply). Kept out of `DaemonStore` so the store type stays within
/// its size ratchet.
@MainActor enum IntentOverlay {
    /// Applies one intent to the records. Idempotent and conservation-safe:
    /// a tab, workspace or group that is not in the mirror, or a value
    /// already in place, changes nothing (returns nil).
    static func apply(_ intent: Intent, to store: DaemonStore) -> IntentUndo? {
        switch intent {
        case .moveTab(let surface, let toPane, let index):
            guard let target = store.panesByHandle[toPane], let source = store.pane(containing: surface),
                  let from = source.tabs.firstIndex(where: { $0.surface == surface }) else { return nil }
            let final = source === target ? min(max(index, 0), target.tabs.count - 1) : min(max(index, 0), target.tabs.count)
            if source === target, from == final { return nil }
            guard let tab = source.removeTab(surface: surface) else { return nil }
            target.insertTab(tab, at: final)
            store.index.insert(tab, in: target)
            store.index.noteTabOrderChanged()
            return .moveTab(surface: surface, fromPane: source.handle, fromIndex: from, toPane: target.handle)
        case .renameTab(let surface, let requested):
            // An empty name clears it, as the daemon stores it.
            let name = requested?.isEmpty == true ? nil : requested
            guard let tab = store.tabsBySurface[surface], tab.name != name else { return nil }
            let previous = tab.name
            tab.setName(name)
            return .tabName(surface: surface, name: previous)
        case .setTabPinned(let surface, let pinned):
            guard let tab = store.tabsBySurface[surface], tab.pinned != pinned else { return nil }
            tab.setPinned(pinned)
            return .tabPinned(surface: surface, pinned: !pinned)
        case .setTabColor(let surface, let color):
            guard let tab = store.tabsBySurface[surface], tab.color != color else { return nil }
            let previous = tab.color
            tab.color = color
            return .tabColor(surface: surface, color: previous)
        case .renamePane(let handle, let requested):
            let name = requested?.isEmpty == true ? nil : requested
            guard let pane = store.panesByHandle[handle], pane.name != name else { return nil }
            let previous = pane.name
            pane.name = name
            return .paneName(pane: handle, name: previous)
        case .renameScreen(let handle, let requested):
            let name = requested?.isEmpty == true ? nil : requested
            guard let screen = store.screensByHandle[handle], screen.name != name else { return nil }
            let previous = screen.name
            screen.name = name
            return .screenName(screen: handle, name: previous)
        case .setScreenColor(let handle, let color):
            guard let screen = store.screensByHandle[handle], screen.color != color else { return nil }
            let previous = screen.color
            screen.color = color
            return .screenColor(screen: handle, color: previous)
        case .setScreenIcon(let handle, let icon):
            guard let screen = store.screensByHandle[handle], screen.icon != icon else { return nil }
            let previous = screen.icon
            screen.icon = icon
            return .screenIcon(screen: handle, icon: previous)
        case .setScreenPinned(let handle, let pinned):
            guard let screen = store.screensByHandle[handle], screen.pinned != pinned else { return nil }
            screen.pinned = pinned
            return .screenPinned(screen: handle, pinned: !pinned)
        case .setDividerVisible(let handle, let split, let visible):
            guard let screen = store.screensByHandle[handle], screen.hiddenDividers.contains(split) == visible else { return nil }
            screen.setDivider(split, visible: visible)
            return .dividerVisible(screen: handle, split: split, visible: !visible)
        case .renameWorkspace(let key, let name):
            guard let workspace = store.workspacesByKey[key], workspace.name != name else { return nil }
            let previous = workspace.name
            workspace.setName(name)
            return .workspaceName(key: key, name: previous)
        case .setWorkspaceColor(let key, let color):
            guard let workspace = store.workspacesByKey[key], workspace.color != color else { return nil }
            let previous = workspace.color
            workspace.setColor(color)
            return .workspaceColor(key: key, color: previous)
        case .moveWorkspace(let key, let index):
            guard let from = store.workspaces.firstIndex(where: { $0.key == key }),
                  let current = store.workspaces[checked: from] else { return nil }
            return place(at: from, index: min(max(index, 0), store.workspaces.count - 1), group: current.group, in: store)
        case .setWorkspaceGroup(let key, let group):
            guard let from = store.workspaces.firstIndex(where: { $0.key == key }), group.map({ store.group($0) != nil }) ?? true else { return nil }
            return place(at: from, index: from, group: group, in: store)
        case .placeWorkspace(let key, let group, let index):
            guard let from = store.workspaces.firstIndex(where: { $0.key == key }), group.map({ store.group($0) != nil }) ?? true else { return nil }
            return place(at: from, index: sectionPlacement(from: from, group: group, index: index, in: store), group: group, in: store)
        case .setWorkspaceGroupCollapsed(let id, let collapsed):
            guard let group = store.group(id), group.collapsed != collapsed else { return nil }
            group.setCollapsed(collapsed)
            return .workspaceGroupCollapsed(id, collapsed: !collapsed)
        case .setTabGroupCollapsed(let id, let collapsed):
            guard let group = store.tabGroupsByID[id], group.collapsed != collapsed else { return nil }
            group.setCollapsed(collapsed)
            return .tabGroupCollapsed(id, collapsed: !collapsed)
        case .setRowHeights(let column, let heights):
            return setRowHeights(heights, of: column, in: store)
        case .createTab(let paneHandle, let provisional, let after):
            // A New Terminal Tab on a pending split's stand-in shows in the daemon's pane once that took it over.
            ProvisionalSplit.rememberStandInTarget(paneHandle, in: store)
            guard let shown = ProvisionalSplit.shownPane(paneHandle, in: store), let pane = store.panesByHandle[shown],
                  store.tabsBySurface[provisional.surface] == nil else { return nil }
            // The restore of a lift puts back the record that the lift took out: the stand-in keeps its one record.
            let tab = pane.takeLiftedTab(provisional.surface) ?? TabModel(provisional)
            let index = createTabInsertionIndex(after: after, in: pane, store: store, tab: tab)
            pane.insertTab(tab, at: index)
            store.index.insert(tab, in: pane)
            return .createdTab(surface: provisional.surface, pane: shown)
        case .createWorkspace(let provisional, let index):
            return ProvisionalWorkspaceOverlay.apply(provisional, index: index, to: store)
        case .closeTabs(let surfaces):
            return TabCloseOverlay(store: store).apply(surfaces)
        case .dockTab(let surface, let pane, let provisional, let dock, let standIn):
            return ProvisionalDock.apply(surface: surface, from: pane, provisional: provisional, dock: dock, standIn: standIn, to: store)
        case .splitTab(let surface, let pane, let target, let direction, let provisional):
            return ProvisionalTabSplit.apply(surface: surface, from: pane, target: target, direction: direction, provisional: provisional, to: store)
        case .closeStandInPane:
            guard let pane = CancelledCreation.closingPane(intent, in: store), let hidden = CancelledCreation.hidePane(pane, in: store) else { return nil }
            return .hiddenPane(hidden)
        case .splitPane(let target, let direction, let ratio, let provisional):
            return ProvisionalSplit.apply(target: target, direction: direction, ratio: ratio,
                                          provisional: provisional, to: store)
        case .zoomPane(let pane, let zoomed):
            return zoom(pane, zoomed: zoomed, in: store)
        case .swapPanes(let leading, let trailing):
            return swap(leading: leading, trailing: trailing, in: store)
        case .bindAgentSession(let surface, let session, let harness):
            guard let tab = store.tabsBySurface[surface], var record = tab.agentSession,
                  record.session != session || (harness != nil && record.harness != harness) else { return nil }
            let previous = tab.snapshot
            var next = previous
            record.session = session
            record.harness = harness ?? record.harness
            next.conversation = ConversationTabRef(agentSession: record)
            tab.update(next)
            if let pane = store.pane(holding: tab) { store.index.insert(tab, in: pane) }
            return .tabSnapshot(surface: surface, previous: previous)
        }
    }

    /// Matches daemon `browser_tab_create.rs` (`joined_group` / `insertion_index`): right after `after`
    /// (walking settled stand-in replacements or cancelled sibling stand-ins' anchors so rapid link
    /// opens stay in place), joining its tab group when grouped and never splitting another group's run.
    private static func createTabInsertionIndex(after: SurfaceID?, in pane: PaneModel, store: DaemonStore, tab: TabModel) -> Int {
        guard let after else { return pane.tabs.count }
        var target: SurfaceID? = after
        var hops = 0
        while let current = target, !pane.tabs.contains(where: { $0.surface == current }), hops < 32 {
            if let replaced = store.intentLog.replacement(ofStandInSurface: current), replaced != current {
                target = replaced
            } else if let parent = store.intentLog.entries.first(where: {
                if case .createTab(_, let provisional, _) = $0.kind { return provisional.surface == current }
                return false
            }).flatMap({ entry -> SurfaceID? in
                if case .createTab(_, _, let parentAfter) = entry.kind { return parentAfter }
                return nil
            }), parent != current {
                target = parent
            } else {
                target = nil
            }
            hops += 1
        }
        guard let target, let anchorIndex = pane.tabs.firstIndex(where: { $0.surface == target }),
              let anchor = pane.tabs[checked: anchorIndex] else {
            return pane.tabs.count
        }
        if let group = anchor.tabGroup {
            if tab.tabGroup == nil {
                var snap = tab.snapshot
                snap.tabGroup = group
                tab.update(snap)
            }
            return anchorIndex + 1
        }
        var slot = anchorIndex + 1
        if let group = pane.tabs[checked: slot]?.tabGroup,
           pane.tabs[checked: slot - 1]?.tabGroup == group {
            while pane.tabs[checked: slot]?.tabGroup == group { slot += 1 }
        }
        return slot
    }

    /// Writes `heights` onto the column's rows; nil when the column is not
    /// in the mirror, its row set differs (the daemon refuses that,
    /// `row-set-stale`) or nothing changes.
    private static func setRowHeights(_ heights: [RowHeightValue], of column: ColumnID, in store: DaemonStore) -> IntentUndo? {
        let byRow = Dictionary(heights.map { ($0.row, $0.height) }, uniquingKeysWith: { _, new in new })
        for screen in store.screensByHandle.values {
            guard let current = screen.columns.first(where: { $0.id == column }) else { continue }
            var entry = current
            guard Set(entry.rows.map(\.id)) == Set(byRow.keys), entry.rows.count == byRow.count else { return nil }
            let previous = entry.rows.map { RowHeightValue(row: $0.id, height: $0.height) }
            entry.rows = entry.rows.map { row in
                var row = row
                row.height = byRow[row.id] ?? row.height
                return row
            }
            guard entry != current else { return nil }
            screen.columns.modifyFirst(where: { $0.id == column }) { $0 = entry }
            return .rowHeights(column: column, heights: previous)
        }
        return nil
    }

    /// Applies a pending intent again after a daemon apply. A created tab the daemon already
    /// reported replaces its provisional one (``ProvisionalTab/created(_:surface:in:)``).
    static func restore(_ pending: PendingIntent, to store: DaemonStore) -> IntentUndo? {
        if pending.closeWhenCreated { return CancelledCreation.hide(pending, in: store) }
        if pending.standInClosed { return CancelledCreation.restoreClosedStandIn(pending, in: store) }
        if let created = pending.createdSurface, store.tabsBySurface[created] != nil {
            guard !pending.createdConfirmed else {
                // A split's tab is confirmed with its pane, before the layout that places the
                // pane: the split still places the daemon's pane until then (cx-ry0y), and only
                // while the records hold that pane (its tab may move out and the pane close first).
                guard case .splitPane(_, _, _, let provisional) = pending.kind,
                      ProvisionalSplit.daemonPane(provisional, in: store) != nil else { return nil }
                return apply(pending.kind, to: store)
            }
            // A guess: the daemon's tab stays out of sight and the stand-in keeps its place, so
            // a wrong guess never shows a tab under another create (tab-spam-race).
            guard let hidden = CancelledCreation.hideTab(created, in: store) else { return nil }
            return .guessedTab(hidden: hidden, provisional: apply(pending.kind, to: store))
        }
        // The daemon's pane under the split's public pane id replaces the provisional one
        // (ProvisionalSplit.apply places it until the daemon's layout does). Once that pane is
        // gone again, a split not yet due shows nothing until it settles (never its stand-in).
        if ProvisionalSplit.paneGone(pending, in: store) { return nil }
        // A tab move goes to the place of its first apply, not to its index on a list that changed (``TabMovePlace``).
        return apply(pending.movePlace?.resolved(pending.kind, in: store) ?? pending.kind, to: store)
    }

    /// A new intent's first apply: its inverse, and for a tab move the place that the apply gives the tab (read
    /// before the apply, in the daemon's order).
    static func show(_ intent: Intent, in store: DaemonStore) -> (undo: IntentUndo?, place: TabMovePlace?) {
        let place = TabMovePlace(of: intent, in: store)
        return (apply(intent, to: store), place)
    }

    /// ``restore(_:to:)`` for the log: its inverse, and a tab move's place (the one of its first apply; read now when
    /// this is its first apply: the intent was made while the overlay was lifted, or a stage held it).
    static func showAgain(_ pending: PendingIntent, in store: DaemonStore) -> (undo: IntentUndo?, place: TabMovePlace?) {
        let place = pending.movePlace ?? TabMovePlace(of: pending.kind, in: store)
        return (restore(pending, to: store), place)
    }

    static func undo(_ undo: IntentUndo, in store: DaemonStore) {
        switch undo {
        case .moveTab(let surface, let fromPane, let fromIndex, let toPane):
            guard let source = store.panesByHandle[fromPane], let target = store.panesByHandle[toPane],
                  let tab = target.removeTab(surface: surface) else {
                return store.reportMirrorViolation("intent overlay undo found surface \(surface) missing from pane \(toPane)")
            }
            source.insertTab(tab, at: fromIndex)
            store.index.insert(tab, in: source)
            store.index.noteTabOrderChanged()
        case .tabName(let surface, let name):
            store.tabsBySurface[surface]?.setName(name)
        case .tabPinned(let surface, let pinned):
            store.tabsBySurface[surface]?.setPinned(pinned)
        case .tabColor(let surface, let color):
            store.tabsBySurface[surface]?.color = color
        case .paneName(let pane, let name):
            store.panesByHandle[pane]?.name = name
        case .screenName(let screen, let name):
            store.screensByHandle[screen]?.name = name
        case .screenColor(let screen, let color):
            store.screensByHandle[screen]?.color = color
        case .screenIcon(let screen, let icon):
            store.screensByHandle[screen]?.icon = icon
        case .screenPinned(let screen, let pinned):
            store.screensByHandle[screen]?.pinned = pinned
        case .screenZoom(let screen, let pane):
            store.screensByHandle[screen]?.zoomedPane = pane
        case .swappedPanes(let screen, let first, let second):
            if let screen = store.screensByHandle[screen] { exchange(first, second, in: screen) }
        case .dividerVisible(let screen, let split, let visible):
            store.screensByHandle[screen]?.setDivider(split, visible: visible)
        case .workspaceName(let key, let name):
            store.workspacesByKey[key]?.setName(name)
        case .workspaceColor(let key, let color):
            store.workspacesByKey[key]?.setColor(color)
        case .workspacePlace(let key, let index, let group):
            guard let from = store.workspaces.firstIndex(where: { $0.key == key }) else {
                return store.reportMirrorViolation("intent overlay undo found workspace \(key) missing")
            }
            _ = place(at: from, index: index, group: group, in: store)
        case .workspaceGroupCollapsed(let id, let collapsed):
            store.group(id)?.setCollapsed(collapsed)
        case .tabGroupCollapsed(let id, let collapsed):
            store.tabGroupsByID[id]?.setCollapsed(collapsed)
        case .rowHeights(let column, let heights):
            guard setRowHeights(heights, of: column, in: store) != nil else {
                return store.reportMirrorViolation("intent overlay undo found column \(column) without its rows")
            }
        case .tabSnapshot(let surface, let previous):
            guard let tab = store.tabsBySurface[surface] else { return }
            tab.update(previous)
            if let pane = store.pane(holding: tab) { store.index.insert(tab, in: pane) }
        case .hiddenTab, .hiddenPane:
            CancelledCreation.unhide(undo, in: store)
        case .closedTabs(let hidden):
            TabCloseOverlay(store: store).undo(hidden)
        case .guessedTab(let hidden, let provisional):
            if let provisional { self.undo(provisional, in: store) }
            CancelledCreation.unhide(.hiddenTab(hidden), in: store)
        case .splitPane(let screen, let layout, let columns, let pane):
            ProvisionalSplit.undo(screen: screen, layout: layout, columns: columns, pane: pane, in: store)
        case .dockTab(let dock):
            ProvisionalDock.undo(dock, in: store)
        case .splitTab(let split, let moved):
            ProvisionalTabSplit.undo(split: split, moved: moved, in: store)
        case .closedStandIn(let overlay, let hidden):
            // Applied overlay first, then the hide: undone in reverse.
            if let hidden { CancelledCreation.unhide(.hiddenTab(hidden), in: store) }
            if let overlay { self.undo(overlay, in: store) }
        case .createdWorkspace(let key, let inserted, let hidden):
            ProvisionalWorkspaceOverlay.undo(key: key, inserted: inserted, hidden: hidden, in: store)
        case .createdTab(let surface, let pane):
            guard let tab = store.panesByHandle[pane]?.liftTab(surface: surface) else {
                if let stray = store.tabsBySurface[surface] { store.index.remove(stray) }
                return store.reportMirrorViolation("intent overlay undo found provisional surface \(surface) missing from pane \(pane)")
            }
            store.index.remove(tab)
        }
    }

    /// Moves the workspace at `from` to daemon-order `index` in `group`;
    /// returns the inverse, or nil when it was there already.
    private static func place(at from: Int, index: Int, group: WorkspaceGroupID?, in store: DaemonStore) -> IntentUndo? {
        guard let model = store.workspaces[checked: from],
              index != from || model.group != group, let key = model.key else { return nil }
        let undo = IntentUndo.workspacePlace(key: key, index: from, group: model.group)
        model.setGroup(group)
        if index != from {
            store.workspaces.remove(at: from)
            store.workspaces.insert(model, at: index)
            store.index.noteTabOrderChanged()
        }
        store.sidebarNeedsRecompute = true
        return undo
    }

    /// cmux-tui's `move-workspace-to-group` placement (presentation.rs
    /// `move_workspace_to_group`) on the records: a section is the daemon
    /// order filtered by group, so the workspace goes before the member now
    /// at `index`, after the last member, or stays put in an empty section.
    /// Kept here because the intent names a section index, which only this
    /// rule turns into a daemon-order index on the current mirror.
    private static func sectionPlacement(from old: Int, group: WorkspaceGroupID?, index: Int, in store: DaemonStore) -> Int {
        let remaining = store.workspaces.indices.filter { $0 != old }
        let members = store.workspaces.enumerated().filter { $0.offset != old && $0.element.group == group }.map(\.offset)
        let position = { (target: Int) in remaining.firstIndex(of: target) ?? old }
        var new = old
        if let last = members.last {
            // A negative section index means the front, as a negative move index does.
            new = members[checked: max(index, 0)].map(position) ?? position(last) + 1
        }
        return min(new, store.workspaces.count - 1)
    }
}
