import CmuxNextActions
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextLayout
import CmuxNextTabs

// Tab group intents -> daemon tab group commands. The strip
// applies nothing itself; the store echo updates it. Any rejection
// (including a daemon without tab-groups-v1) re-pushes the daemon's
// authoritative membership into the strip. A daemon with state resources
// gets the v2 `tab_group.*` operations (idempotency keys, public ids);
// moves to a split, a column or a new workspace and saved groups have no
// v2 operation and stay on the raw commands.
extension PaneController {
    /// The v2 tab group operations apply (state resources and public ids).
    var usesStateGroups: Bool { daemon.store.servesStateResources && pane.resourceID != nil }

    func handleGroup(_ intent: TabStripIntent) {
        let handle = pane.handle
        let paneResource = pane.resourceID
        switch intent {
        case .toggleGroupCollapsed(let id):
            let group = TabGroupID_(id)
            let collapsed = !(stripModel.group(id)?.isCollapsed ?? false)
            // The nearest tab still shown, as the menu's Collapse picks it: the first tab outside the
            // group could sit in another collapsed group, selected but not drawn.
            if collapsed, let next = TabGroupOrdering.selectionBeforeCollapsing(
                id, in: stripModel.orderedTabs, collapsed: Set(stripModel.groups.filter(\.isCollapsed).map(\.id)),
                selected: stripModel.selectedID) {
                select(next)
            }
            groupCommand(.collapse, intent: .setTabGroupCollapsed(group, collapsed: collapsed)) { connection, transaction, v2 in
                if v2 { return try await connection.state.updateTabGroup(group.rawValue, collapsed: collapsed) }
                _ = try await connection.updateTabGroup(group, collapsed: collapsed, transaction: transaction)
            }
        case .moveGroup(let id, let to):
            let group = TabGroupID_(id)
            groupCommand(.move) { connection, transaction, v2 in
                if v2 { return try await connection.state.moveTabGroup(group.rawValue, toPane: paneResource, index: to) }
                _ = try await connection.moveTabGroup(group, to: handle, index: to, transaction: transaction)
            }
        case .addToGroup(let tabID, let id, let index):
            guard let tab = tab(tabID) else { return }
            let index = index.map { StripOrder.groupIndex($0, moving: tabID, group: id, in: self) }
            groupCommand(.add, groupWrites.add([tab], to: TabGroupID_(id), index: index))
        case .removeFromGroup(let tabID, let index):
            guard let tab = tab(tabID) else { return }
            let afterRemove: (@MainActor () -> Void)? = index.map { StripOrder.paneIndex(forDisplayIndex: $0, moving: tabID, in: self) }.map { idx in
                { [weak self] in guard let self else { return }; TabMoves.move(tab, to: self.pane, index: idx, services: self.services, from: self) { [weak self] ok in if ok { StripOrder.settle([self]) } else { self?.resyncStrip() } } }
            }
            groupCommand(.remove, groupWrites.remove([tab]), onSuccess: afterRemove)
        case .createGroup(let item, let tabs):
            // Writes stay on the token path until the daemon takes `#RRGGBB` for tab groups (cx-wqn5).
            groupCommand(.create, groupWrites.create(tabs.compactMap { tab($0) }, name: item.name, color: item.colorToken.rawValue))
        case .group(let command):
            run(command)
        default:
            break
        }
    }

    /// Runs a group command from the editor bubble, a menu, or the palette.
    func run(_ command: TabGroupCommand) {
        let group = TabGroupID_(command.groupID)
        let id = group.rawValue
        switch command {
        case .rename(_, let name):
            groupCommand(.rename) { c, t, v2 in
                if v2 { return try await c.state.updateTabGroup(id, name: name) }
                _ = try await c.updateTabGroup(group, name: name, transaction: t)
            }
        case .setColor(_, let tint):
            groupCommand(.setColor) { c, t, v2 in
                if v2 { return try await c.state.updateTabGroup(id, color: tint.wire) }
                _ = try await c.updateTabGroup(group, color: .set(tint.wire), transaction: t)
            }
        case .newTab(let id):
            let groupTabs = stripModel.orderedTabs.filter { $0.groupID == id }.map(\.id.rawValue)
            StripNewTab.requestInGroup(selected: stripModel.selectedID?.rawValue, groupTabs: groupTabs, pane: paneKey, machineID: daemon.machineID) {
                _ = services.registry.perform($0, invocation: $1)
            }
        case .ungroup:
            groupCommand(.ungroup) { c, t, v2 in
                if v2 { return try await c.state.ungroupTabGroup(id) }
                _ = try await c.ungroupTabGroup(group, transaction: t)
            }
        case .close:
            let closeSizing = LayoutSizingCoordinator.closePolicy(daemon: daemon, layoutModel: workspace?.layoutModel)
            groupCommand(.close) { c, t, v2 in
                if v2 { return try await c.state.closeTabGroup(id, closeSizing: closeSizing) } else { _ = try await c.closeTabGroup(group, closeSizing: closeSizing, transaction: t) }
            }
        case .moveToNewWindow:
            // The menu's Move Group to New Window: the action places the moved
            // workspace (the raw daemon move left it at the daemon's place, cx-caoh).
            services.registry.perform("tabGroup.moveToNewWindow", invocation: ActionInvocation(target: ActionTargetRef(kind: .tabGroup, id: id)))
        case .save:
            groupCommand(.save) { c, _, _ in _ = try await c.saveTabGroup(group) }
        case .unsave:
            let saved = daemon.store.savedTabGroups.first { $0.openGroup == group }?.id
            guard let saved else { return }
            groupCommand(.unsave) { c, _, _ in try await c.unsaveTabGroup(saved) }
        }
    }

    /// After a drag moved `tab` into this pane: joins `group` (at `index` when given) or leaves its group.
    /// Returns true when an async group command was started (which settles the strip on completion).
    @discardableResult
    func syncGroupMembership(of tab: TabModel, to group: String?, index: Int? = nil) -> Bool {
        switch PaneIntentRules.groupMembership(current: tab.tabGroup?.rawValue, target: group, tabGroups: daemon.supports(DaemonCapability.tabGroups.rawValue)) {
        case .keep: return false
        case .join: guard let group else { return false }; groupCommand(.add, groupWrites.add([tab], to: CmuxNextDaemon.TabGroupID(rawValue: group), index: index)); return true
        case .leave: groupCommand(.remove, groupWrites.remove([tab])); return true
        }
    }

    var groupWrites: TabGroupWrites { TabGroupWrites(pane: pane, daemon: daemon) }

    func groupCommand(_ command: PaneIntentRules.GroupCommand, intent: Intent? = nil,
                      _ body: @escaping @Sendable (DaemonConnection, ClientTransactionID, Bool) async throws -> Void) {
        let (label, v2) = PaneIntentRules.groupCommand(command, stateGroups: usesStateGroups)
        groupCommand(label, intent: intent) { try await body($0, $1, v2) }
    }

    func groupCommand(_ command: PaneIntentRules.GroupCommand, _ body: @escaping TabGroupWrites.Body, onSuccess: (@MainActor () -> Void)? = nil) {
        groupCommand(PaneIntentRules.groupCommand(command, stateGroups: usesStateGroups).label, body, onSuccess: onSuccess)
    }

    func groupCommand(_ label: String, intent: Intent? = nil,
                      _ body: @escaping @Sendable (DaemonConnection, ClientTransactionID) async throws -> Void,
                      onSuccess: (@MainActor () -> Void)? = nil) {
        Task {
            let ok = await daemon.runGroupCommand(label, intent: intent, body)
            if ok { if let onSuccess { onSuccess() } else { StripOrder.settle([self]) } } else { resyncStrip() } // one ordering source (R38)
        }
    }
}

/// Daemon tab group id from the strip's id.
func TabGroupID_(_ id: CmuxNextTabs.TabGroupID) -> CmuxNextDaemon.TabGroupID {
    CmuxNextDaemon.TabGroupID(rawValue: id.rawValue)
}
