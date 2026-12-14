public import CmuxNextActions
public import CmuxNextDaemon

/// The daemon writes that change tab group membership, one path for every entrypoint: the
/// strip's gestures (`PaneController.handleGroup`, a drag into a group, a dragged selection)
/// and every action (`TabGroupHandlers`: the tab menu, the palette, shortcuts, the CLI, MCP).
/// A pane on a daemon with state resources writes through `connection.state`; otherwise the
/// surface commands. Each method returns the request body the caller's runner sends.
///
/// ```swift
/// let writes = TabGroupWrites(pane: pane, daemon: daemon)
/// _ = await daemon.runGroupCommand("create-tab-group", intent: nil, writes.create(tabs, name: nil, color: "blue"))
/// ```
public struct TabGroupWrites: Sendable {
    /// A request the caller's group command runner sends on the pane's connection.
    public typealias Body = @Sendable (DaemonConnection, ClientTransactionID) async throws -> Void

    /// Whether `pane`'s daemon takes group writes as state resources.
    public let usesStateResources: Bool
    /// The pane the writes act in (surface commands only).
    public let paneHandle: PaneID

    /// Default color order for a new tab group when none is specified: blue first so the group reads
    /// clearly in the tab bar, then high-contrast non-grey colors so adjacent groups stay distinct.
    public static let defaultNewGroupColorOrder: [String] = ["blue", "orange", "purple", "green", "pink", "cyan", "red", "yellow"]

    /// Least-used wire color in ``defaultNewGroupColorOrder`` among `existing` (blue first on a tie).
    public static func defaultNewGroupColor(existing: [String?]) -> String {
        var counts: [String: Int] = [:]
        for raw in existing {
            if let raw, defaultNewGroupColorOrder.contains(raw) { counts[raw, default: 0] += 1 }
        }
        return defaultNewGroupColorOrder.min { counts[$0, default: 0] < counts[$1, default: 0] } ?? "blue"
    }

    /// Least-used default wire color for a new group in `pane`.
    @MainActor public static func defaultNewGroupColor(in pane: PaneModel) -> String {
        defaultNewGroupColor(existing: pane.tabGroups.map(\.color))
    }

    /// Whether a `tabGroup.create` invocation should pop open the group editor bubble after creation.
    /// Interactive user runs without an explicit name open the editor; scripted/CLI/named runs stay quiet.
    public static func opensEditorOnCreate(invocation: ActionInvocation, name: String?) -> Bool {
        invocation.isPersonsOwnRun && (name?.isEmpty ?? true)
    }

    /// Creates a tab group of `tabs` in `pane` through `daemon`, picking a non-grey default color when
    /// `invocation` specifies none and calling `onOpenEditor` once created for interactive unnamed runs.
    @MainActor public static func create(_ tabs: [TabModel], in pane: PaneModel, invocation: ActionInvocation, daemon: DaemonService,
                                         onFailure: @escaping @MainActor () -> Void,
                                         onOpenEditor: @escaping @MainActor (TabGroupID) -> Void) {
        let name = invocation["name"]?.stringValue
        let color = invocation["color"]?.stringValue ?? defaultNewGroupColor(in: pane)
        let opensEditor = opensEditorOnCreate(invocation: invocation, name: name)
        let surfaces = Set(tabs.map(\.surface))
        let writes = TabGroupWrites(pane: pane, daemon: daemon)
        Task {
            let result = await daemon.request("create-tab-group", writes.createReturningID(tabs, name: name, color: color))
            guard let created = result else {
                onFailure()
                return
            }
            guard opensEditor, let groupID = created ?? pane.tabs.first(where: { surfaces.contains($0.surface) })?.tabGroup else { return }
            onOpenEditor(groupID)
        }
    }

    /// A saved tab group in `store` matching `id` by saved id or open group id.
    @MainActor public static func savedGroup(id: String, in store: DaemonStore) -> SavedTabGroupModel? {
        store.savedTabGroups.first { $0.id.rawValue == id || $0.openGroup?.rawValue == id }
    }

    /// The open groups `tab` can join: every group of its machine's `store` but its own. Add Tab
    /// to Group… lists them; with none it says why, instead of asking for a group from an empty list.
    ///
    /// - Parameters:
    ///   - tab: The tab that would join.
    ///   - store: The store of `tab`'s own machine.
    /// - Returns: The groups, in workspace, pane and strip order.
    @MainActor public static func joinable(by tab: TabModel, in store: DaemonStore) -> [TabGroupModel] {
        store.workspaces.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabGroups).filter { $0.id != tab.tabGroup }
    }

    /// Why Add Tab to Group… cannot ask `tab` for a group: no group of its machine's `store` to
    /// join (``joinable(by:in:)``). Nil when there is one.
    @MainActor public static func joinRefusal(for tab: TabModel, in store: DaemonStore) -> String? {
        joinable(by: tab, in: store).isEmpty ? RefusalStrings.noTabGroupToJoin : nil
    }

    /// The final index of a new tab put right after `anchor` among `others` (the pane's tabs but the new one): never among
    /// the pinned tabs, and after the anchor's tab group, which the new tab does not join (a duplicate joins it with
    /// ``join(_:beside:in:daemon:)``). Nil when the anchor left. `NewTabSlot` places new tabs with it.
    @MainActor public static func slot(after anchor: TabModel, in others: [TabModel]) -> Int? {
        guard var index = others.firstIndex(where: { $0 === anchor }) else { return nil }
        if let group = others[index].tabGroup {
            while index + 1 < others.count, others[index + 1].tabGroup == group { index += 1 }
        }
        return max(index + 1, others.prefix { $0.pinned }.count)
    }

    /// Why `tabs` cannot join a group: every one is pinned (the daemon refuses a pinned tab; a selection groups its others).
    @MainActor public static func pinnedRefusal(for tabs: [TabModel]) -> String? {
        tabs.allSatisfy(\.pinned) ? RefusalStrings.pinnedCannotGroup : nil
    }

    /// `tab` (a duplicate) joins `original`'s tab group right after it, which also puts it there in the strip.
    ///
    /// - Parameters:
    ///   - tab: The new tab.
    ///   - original: The tab it goes right after.
    ///   - pane: The pane both are in.
    ///   - daemon: `pane`'s own daemon.
    /// - Returns: Nil when there is no group to join beside `original` (it has none or left it, or the daemon has no tab
    ///   groups), else whether `tab` is in it (it was already, or the daemon took the join).
    @MainActor public static func join(_ tab: TabModel, beside original: TabModel, in pane: PaneModel, daemon: DaemonService) async -> Bool? {
        guard let group = original.tabGroup, daemon.supports(DaemonCapability.tabGroups.rawValue) else { return nil }
        guard tab.tabGroup != group else { return true }
        // The original left the group or the pane: no slot beside it, so the caller places the tab as any new tab.
        guard let index = pane.tabs.filter({ $0 !== tab && $0.tabGroup == group }).firstIndex(where: { $0 === original }) else { return nil }
        let writes = TabGroupWrites(pane: pane, daemon: daemon)
        return await daemon.runGroupCommand("add-tabs-to-group", intent: nil, writes.add([tab], to: group, index: index + 1))
    }

    /// - Parameters:
    ///   - pane: The pane the tabs and the group are in.
    ///   - daemon: `pane`'s own daemon.
    @MainActor public init(pane: PaneModel, daemon: DaemonService) {
        usesStateResources = daemon.store.servesStateResources && pane.resourceID != nil
        paneHandle = pane.handle
    }

    /// A new group of `tabs` (pinned tabs left out by the caller).
    ///
    /// - Parameters:
    ///   - tabs: The tabs, in display order.
    ///   - name: The group's name; nil leaves it unnamed.
    ///   - color: The group's color token.
    /// - Returns: The request that creates the group.
    public func create(_ tabs: [TabModel], name: String?, color: String) -> Body {
        let work = createReturningID(tabs, name: name, color: color)
        return { connection, transaction in
            _ = try await work(connection, transaction)
        }
    }

    /// A new group of `tabs` (pinned tabs left out by the caller), returning the daemon id of the created group.
    ///
    /// - Parameters:
    ///   - tabs: The tabs, in display order.
    ///   - name: The group's name; nil leaves it unnamed.
    ///   - color: The group's color token.
    ///   - requestedID: An app-assigned ID for a group that must be recognized after relaunch.
    ///     Only the tab-groups-v1 create command accepts an explicit group ID.
    /// - Returns: The request that creates the group and resolves its id.
    public func createReturningID(_ tabs: [TabModel], name: String?, color: String, requestedID: TabGroupID? = nil)
        -> @Sendable (DaemonConnection, ClientTransactionID) async throws -> TabGroupID? {
        let surfaces = tabs.map(\.surface), resources = tabs.compactMap(\.resourceID)
        let state = usesStateResources && resources.count == surfaces.count && !resources.isEmpty, handle = paneHandle
        return { connection, transaction in
            if state, requestedID == nil {
                let created = try await connection.state.createTabGroup(tabs: resources, name: name, color: color)
                return TabGroupID(rawValue: created.id)
            }
            return try await connection.createTabGroup(in: handle, tabs: surfaces, id: requestedID, name: name, color: color, transaction: transaction).groupID
        }
    }

    /// `tabs` join `group` at `index` (a group position; nil appends).
    ///
    /// - Parameters:
    ///   - tabs: The tabs that join, in order.
    ///   - group: The group they join.
    ///   - index: Their position among the group's tabs; nil appends.
    /// - Returns: The request that adds the tabs.
    public func add(_ tabs: [TabModel], to group: TabGroupID, index: Int? = nil) -> Body {
        let surfaces = tabs.map(\.surface), resources = tabs.compactMap(\.resourceID)
        let state = usesStateResources && resources.count == surfaces.count && !resources.isEmpty
        return { connection, transaction in
            if state { return try await connection.state.addTabs(resources, toTabGroup: group.rawValue, index: index) }
            _ = try await connection.addTabs(surfaces, toGroup: group, index: index, transaction: transaction)
        }
    }

    /// `tabs` leave their groups.
    ///
    /// - Parameter tabs: The tabs that leave.
    /// - Returns: The request that removes the tabs from their groups.
    public func remove(_ tabs: [TabModel]) -> Body {
        let surfaces = tabs.map(\.surface), resources = tabs.compactMap(\.resourceID)
        let state = usesStateResources && resources.count == surfaces.count && !resources.isEmpty
        return { connection, transaction in
            if state { return try await connection.state.removeTabsFromTabGroup(resources) }
            _ = try await connection.removeTabsFromGroup(surfaces, transaction: transaction)
        }
    }
}
