import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextCloudUI
import CmuxNextDaemon
import CmuxNextSidebar
import CmuxNextWindowRules

/// Workspace verbs that create or place workspaces and move between them
/// (REWRITE.md round 3, "Workspace verbs"). Placement goes through the
/// workspace's window sidebar (`SidebarBridge`), the path a row drag takes:
/// personal order in the home session when it serves personal state, else
/// `move-workspace-to-group` on the owning daemon.
enum WorkspaceVerbHandlers {
    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        registry.bind("workspace.newAbove", run: { try create(context, $0) { .above($0.id) } })
        // On one of several selected rows: below the last of them (Chrome's New Tab Below).
        registry.bind("workspace.newBelow", run: { invocation in
            let anchor = try WindowMembershipHandlers.rowTargets(invocation, context).last ?? context.workspace(invocation).model
            try spawn(context, anchor: anchor, cwd: nil, slot: .below(anchor.id), newTabPage: invocation.origin == .user)
        })
        registry.bind("workspace.newAtTop", run: { try create(context, $0, anchorFree: .top(anchor: nil)) })
        registry.bind("workspace.newAtBottom", run: { try create(context, $0, anchorFree: .bottom(anchor: nil)) })
        // Its directory, its place (below it, so in its group) and its first tab's kind
        // (cmuxterm-hq#1829); also what New Workspace in This Group and in Same Directory ran.
        registry.bind("workspace.newLikeThis", run: { invocation in
            let anchor = try context.workspace(invocation).model
            let cwd = directory(of: anchor, context)
            let first = firstTab(like: anchor, cwd: cwd, user: invocation.origin == .user, context)
            try spawn(context, anchor: anchor, cwd: cwd, slot: .below(anchor.id), newTabPage: first.newTabPage, firstChat: first.chat)
        })
        registry.bind("workspace.newInNewGroup", run: { invocation in
            let name = invocation["name"]?.stringValue ?? ""
            let byUser = invocation.origin == .user
            // The group forms in one write at `workspaces.newPlacement` (last only under `bottom`, else
            // first), not at the row's daemon slot first (no slide, cx-f6i7); no reorder races it.
            let index = NewWorkspacePlacements.newGroupIndex(context.services)
            try create(context, invocation, anchorFree: nil) { id, bridge in
                guard let bridge = bridge as? SidebarBridge else { return }
                bridge.groupFlow.newGroup(of: [SidebarWorkspaceID(id)], name: name, byUser: byUser, index: index)
            }
        })
        registry.bind("workspace.newOnMachine", run: { invocation in
            guard let machine = invocation["machine"]?.targetValue?.id ?? invocation["machine"]?.stringValue,
                  let daemon = context.services.machines.daemon(machine: machine) else {
                throw ActionFailure.invalidTarget(WorkspaceVerbStrings.noMachine)
            }
            if let device = context.services.machines.studio(daemon) {
                createOnDevice(context.services, device, invocation, in: context.activeWindow?.state)
                return
            }
            guard daemon.connection != nil else { throw ActionFailure.invalidTarget(WorkspaceVerbStrings.machineNotConnected) }
            newWorkspace(on: daemon, invocation, context)
        })

        // Top or bottom of the row's container: its group, else the loose rows. A grouped row's
        // menu says so ("Move to Top of Group", u2418); a multi-selection moves as one block.
        registry.bind("palette.moveWorkspaceToTop", run: { try place(context, $0) { .top(anchor: $0.id) } })
        registry.bind("workspace.moveToBottom", run: { try place(context, $0) { .bottom(anchor: $0.id) } })
        ActionTargetTitles.set("palette.moveWorkspaceToTop", in: registry) { isGrouped($0, context) ? WorkspaceVerbStrings.moveToTopOfGroup : nil }
        ActionTargetTitles.set("workspace.moveToBottom", in: registry) { isGrouped($0, context) ? WorkspaceVerbStrings.moveToBottomOfGroup : nil }
        // Move Workspace Above/Below: next to the anchor row, in its group or loose, by the `.reorder` a row drag sends.
        for (id, below) in [("workspace.moveAbove", false), ("workspace.moveBelow", true)] as [(ActionID, Bool)] {
            registry.bindEffect(id, requires: nil) { invocation in
                let workspace = try context.workspace(invocation).model, ref = invocation["anchor"]?.targetValue
                guard let anchor = ref.flatMap({ context.services.workspace(id: $0.id) }) else { throw ActionFailure.notFound(RefusalStrings.noWorkspace(ref?.id ?? "")) }
                let bridge = try? sidebar(showing: anchor, context)
                let beside = bridge.map { WorkspaceSlot.beside(anchor.id, below: below, moving: workspace.id, in: $0.model.sections, onDocument: context.services.sidebarDoc.isActive) } ?? .failure(.elsewhere)
                if case .success(let position) = beside { bridge?.handle(.reorder([SidebarWorkspaceID(workspace.id)], to: position)); return .done }
                if workspace.id != anchor.id, try AppActions.moveBandWorkspace(workspace, context.services, origin: invocation.origin, { $0(anchor.id).map { below ? .below($0) : .above($0) } }) { return .done } // both pinned
                switch beside {
                case .success: return .done
                case .failure(.needsDocument): throw ActionFailure.invalidTarget(context.services.sidebarLayout.unavailableReason ?? RefusalStrings.workspaceNotInSidebar)
                case .failure(.elsewhere): _ = try sidebar(showing: anchor, context); throw ActionFailure.invalidTarget(WorkspaceVerbStrings.anchorElsewhere)
                }
            }
        }
        registry.bind("workspace.moveToNewGroup", run: { invocation in
            let workspace = try context.workspace(invocation).model
            let ids = try WindowMembershipHandlers.workspaces(invocation, context).map(SidebarWorkspaceID.init)
            try sidebar(showing: workspace, context).groupFlow.newGroup(of: ids, name: invocation["name"]?.stringValue ?? "",
                                                              byUser: invocation.origin == .user)
        })

        registry.bind("workspace.selectFirst", run: { _ in try select(context) { $0.first } })
        registry.bind("workspace.selectLast", run: { _ in try select(context) { $0.last } })
        registry.bind("workspace.selectLastUsed", run: { _ in
            guard let window = context.activeWindow else { throw ActionFailure.invalidTarget(RefusalStrings.noWindowOpen) }
            let listed = Set(window.sidebar.model.allWorkspaces.map(\.id.rawValue))
            window.state.pruneRecency(keeping: listed)
            guard let previous = window.state.lastUsedWorkspace else { throw ActionFailure.invalidTarget(WorkspaceVerbStrings.noLastUsed) }
            context.services.windows.show(workspaceID: previous, in: window.state)
        })
        for key in WorkspaceSortKey.allCases {
            let suffix = key.rawValue.prefix(1).uppercased() + key.rawValue.dropFirst()
            registry.bind(ActionID(rawValue: "workspace.sortBy" + suffix), run: { _ in try sort(by: key, context) })
            // The same sort, on the targeted group's members only.
            registry.bind(ActionID(rawValue: "workspaceGroup.sortBy" + suffix), run: { invocation in
                try sort(by: key, only: context.sidebar().model.groupID(personal: context.group(invocation).id.rawValue), context)
            })
        }
        registry.bind("workspaceGroup.collapseAll", run: { _ in try setAllCollapsed(true, context) })
        registry.bind("workspaceGroup.expandAll", run: { _ in try setAllCollapsed(false, context) })
    }

    // MARK: Create

    /// New workspace (on the New Tab page for a person, else one terminal)
    /// next to the target workspace: in its window and on its machine,
    /// placed at `slot` once the daemon reports it.
    private static func create(_ context: AppActionContext, _ invocation: ActionInvocation, cwd: String? = nil,
                               _ slot: (WorkspaceModel) throws -> WorkspaceSlot) throws {
        let anchor = try context.workspace(invocation).model
        try spawn(context, anchor: anchor, cwd: cwd, slot: try slot(anchor), newTabPage: invocation.origin == .user)
    }

    /// New workspace in the target workspace's window (else the active
    /// one) at an anchor-free `slot`; `then` runs once it is listed.
    /// `fromCurrent` false: with no `slot`, `workspaces.newPlacement` places it as if the window
    /// showed no workspace (`WorkspaceSpawn.placesFromCurrent`).
    static func create(_ context: AppActionContext, _ invocation: ActionInvocation, anchorFree slot: WorkspaceSlot?,
                       fromCurrent: Bool = true, then: (@MainActor @Sendable (String, any WorkspaceSpawnSidebar) -> Void)? = nil) throws {
        try spawn(context, anchor: try? context.workspace(invocation).model, cwd: nil, slot: slot, newTabPage: invocation.origin == .user,
                  fromCurrent: fromCurrent, then: then)
    }

    /// The window a new workspace next to `anchor` opens in: the anchor's window, else the active one. A Home anchor
    /// is no window's place of its own: a Chief turn names the store's Home (in whichever window holds it) as its
    /// caller workspace, and a workspace the person started from another window went there (cmux#37366). It goes to
    /// the window the person acts in.
    static func window(for anchor: WorkspaceModel?, _ context: AppActionContext) -> String? {
        anchor.flatMap { $0.isAnyHome ? nil : context.services.windows.actingWindow(for: $0.id) } ?? context.activeWindow?.state.id
    }

    private static func spawn(_ context: AppActionContext, anchor: WorkspaceModel?, cwd: String?, slot: WorkspaceSlot?,
                              newTabPage: Bool, firstChat: AgentPaneSeed? = nil, fromCurrent: Bool = true,
                              then: (@MainActor @Sendable (String, any WorkspaceSpawnSidebar) -> Void)? = nil) throws {
        let windows = context.services.windows
        let target = windows.targetWindow(preferring: window(for: anchor, context))
        if let anchor, let daemon = context.services.machines.daemon(forWorkspace: anchor.id),
           let device = context.services.machines.studio(daemon) {
            let mode: StudioMode? = firstChat != nil ? .chat : (cwd == nil ? nil : .terminal)
            let window = windows.controller(for: target)
            guard let item = device.create(in: window?.state.id, mode: mode),
                  let bridge = window?.sidebar else { return }
            if let then { then(item, bridge) }
            else if let slot, let work = daemon.store.workspace(id: item) {
                _ = place(work, slot, in: bridge, services: context.services)
            }
            return
        }
        var spawn = WorkspaceSpawn(cwd: cwd)
        spawn.slot = slot
        spawn.onListed = then
        // `then` places it itself (New Workspace in New Group): no second write.
        spawn.placesBySetting = then == nil
        spawn.placesFromCurrent = fromCurrent
        spawn.opensNewTabPage = newTabPage
        spawn.firstChat = firstChat
        let daemon = anchor.flatMap { context.services.machines.daemon(forWorkspace: $0.id) }
        context.services.registry.track(Task {
            do {
                _ = try await windows.createWorkspace(spawn, on: daemon, into: target)
                return nil
            } catch {
                return ActionWorkFailure("new workspace", error)
            }
        })
    }

    static func createOnDevice(_ services: AppServices, _ device: StudioDevice, _ invocation: ActionInvocation, in window: WindowState?) {
        guard let daemon = services.machines.studioDaemon else { return }
        guard invocation["command"] == nil, invocation["script"] == nil, invocation["cwd"] == nil else {
            services.registry.refuse("Open a cloud terminal before running commands or choosing a folder.")
            return
        }
        let focus = invocation.allowsViewChange && invocation["focus"]?.boolValue != false
        guard let item = device.create(in: window?.id, mode: invocation.origin == .user ? nil : .terminal,
            timestamp: invocation.inputTimestamp, focus: focus, name: invocation["name"]?.stringValue ?? "") else { return }
        let fields = createdFields(item, on: daemon, services: services)
        services.registry.track(result: Task { .success(fields) })
    }

    /// New Workspace on Machine: a new workspace on `daemon` in the active window, born in that
    /// window's room so it shows even when the room does not follow the machine's session
    /// (data-model.md 3.2). A person gets the New Tab page; a CLI, MCP or script run gets a
    /// terminal and waits for the create, so `action.run` answers with what it made
    /// (``createdFields``) and lists it in `created`.
    static func newWorkspace(on daemon: DaemonService, _ invocation: ActionInvocation, _ context: AppActionContext) {
        let services = context.services, windows = services.windows
        let target = windows.targetWindow(preferring: context.activeWindow?.state.id)
        let command = invocation["command"]?.stringValue, spawn = WorkspaceSpawn(name: invocation["name"]?.stringValue, command: command, keep: command != nil, newTabPage: command == nil && invocation.origin == .user) // `command`: Screen Sharing's Run Command runs it and keeps its output
        services.registry.track(result: Task {
            do {
                let id = try await windows.createWorkspace(spawn, on: daemon, into: target)
                // The store lists it (its `ws_` id and name) once it applied the create's events.
                if let connection = daemon.connection { await daemon.appliedThroughReply(on: connection, after: "new workspace on machine") }
                return .success(createdFields(id, on: daemon, services: services))
            } catch {
                daemon.logger.error("create workspace failed: \(String(describing: error), privacy: .public)")
                return .failure(ActionWorkFailure("new workspace on machine", error))
            }
        })
    }

    /// `action.run`'s `result` for a workspace made on `daemon`: its public id (`ws_…` on
    /// registry daemons, else its key), its name once the store lists it, and the machine.
    static func createdFields(_ id: String, on daemon: DaemonService, services: AppServices) -> [String: ActionResultValue] {
        let workspace = services.workspace(id: id)
        var fields: [String: ActionResultValue] = [
            "workspace_id": .string(workspace?.resourceID?.rawValue ?? id),
            "machine_id": .string(daemon.machineID),
        ]
        if let workspace { fields["name"] = .string(workspace.displayName) }
        return fields
    }

    /// The first tab of a workspace like `anchor`, by the kind of its first tab: a terminal, the
    /// New Tab page or a new agent chat in `cwd`. A browser tab has no first-tab spawn: the
    /// New Tab page for a person, else a terminal, as for an empty workspace.
    private static func firstTab(like anchor: WorkspaceModel, cwd: String?, user: Bool,
                                 _ context: AppActionContext) -> (newTabPage: Bool, chat: AgentPaneSeed?) {
        guard let tab = anchor.screens.first?.panes.first?.tabs.first else { return (user, nil) }
        switch NewTabKind.of(tab.id, tab: tab, services: context.services) {
        case .terminal: return (false, nil)
        case .page: return (true, nil)
        case .agent: return (false, AgentPaneSeed(cwd: cwd))
        case .browser: return (user, nil)
        }
    }

    // MARK: Place

    /// Moves the target workspace, or the multi-selection it belongs to, to
    /// `slot` in its window's sidebar, with the sidebar's optimistic update (pinned, no list row: Pinned's top, under Home, or bottom).
    private static func place(_ context: AppActionContext, _ invocation: ActionInvocation, _ slot: (WorkspaceModel) -> WorkspaceSlot) throws {
        let workspace = try context.workspace(invocation).model, to = slot(workspace), bridge = Result { try sidebar(showing: workspace, context) }
        if let shown = try? bridge.get(), place(try WindowMembershipHandlers.workspaces(invocation, context), anchor: workspace, to, in: shown, services: context.services) { return }
        let edge: SidebarBandPlacement? = if case .top = to { .top } else if case .bottom = to { .bottom } else { nil }
        guard let edge, try AppActions.moveBandWorkspace(workspace, context.services, origin: invocation.origin, { _ in edge }) else { _ = try bridge.get(); throw ActionFailure.invalidTarget(RefusalStrings.workspaceNotInSidebar) }
    }

    /// Moves `workspace` to `slot` in `bridge`'s sidebar, as the Move
    /// Workspace verbs do; false when that sidebar does not list it.
    @discardableResult
    static func place(_ workspace: WorkspaceModel, _ slot: WorkspaceSlot, in bridge: SidebarBridge, services: AppServices) -> Bool {
        place([workspace.id], anchor: workspace, slot, in: bridge, services: services)
    }

    /// Moves `ids` (rows of `anchor`'s section; others stay) to `slot`, which names
    /// `anchor`'s container, as one block in sidebar order. False when `bridge`'s
    /// sidebar does not list `anchor`: the move would land it loose, out of its group.
    @discardableResult
    static func place(_ ids: [String], anchor workspace: WorkspaceModel, _ slot: WorkspaceSlot, in bridge: SidebarBridge,
                      services: AppServices) -> Bool {
        guard services.machines.daemon(forWorkspace: workspace.id) != nil,
              let (moving, position) = slot.reorder(ids, anchor: workspace.id, in: bridge.model.sections, onDocument: services.sidebarDoc.isActive)
        else { return false }
        bridge.handle(.reorder(moving, to: position))
        return true
    }

    /// Whether the targeted workspace sits in a group of its window's sidebar.
    private static func isGrouped(_ invocation: ActionInvocation, _ context: AppActionContext) -> Bool {
        guard let workspace = try? context.workspace(invocation).model else { return false }
        return (try? group(of: workspace, context)) != nil
    }

    /// The sidebar of the window that lists `workspace`, else the active one.
    static func sidebar(showing workspace: WorkspaceModel, _ context: AppActionContext) throws -> SidebarBridge {
        let windows = context.services.windows
        if let owner = windows.actingWindow(for: workspace.id), let controller = windows.controller(for: owner) { return controller.sidebar }
        return try context.sidebar()
    }

    /// The sidebar group listing `workspace` in its window, if any.
    static func group(of workspace: WorkspaceModel, _ context: AppActionContext) throws -> SidebarGroup? {
        WorkspaceSlot.group(listing: workspace.id, in: try sidebar(showing: workspace, context).model.sections)
    }

    /// The directory of the workspace's focused terminal, else its first one.
    static func directory(of workspace: WorkspaceModel, _ context: AppActionContext, terminalsOnly: Bool = true) -> String? {
        let tabs = workspace.screens.flatMap(\.panes).flatMap(\.tabs).map { WindowRules.DirectoryTab(id: $0.id, cwd: $0.cwd, terminal: $0.kind == .pty) }
        let window = context.activeWindow
        let selected = window?.state.workspaceID == workspace.id ? window?.focusedPane?.stripModel.selectedID?.rawValue : nil
        return WindowRules().directory(tabs, selected: selected, terminalsOnly: terminalsOnly)
    }

    // MARK: Close, select, sort, collapse

    private static func select(_ context: AppActionContext, _ pick: ([SidebarWorkspaceID]) -> SidebarWorkspaceID?) throws {
        guard let window = context.activeWindow else { throw ActionFailure.invalidTarget(RefusalStrings.noWindowOpen) }
        guard let id = pick(window.sidebar.model.selectableWorkspaces.map(\.id)) else { throw ActionFailure.invalidTarget(RefusalStrings.noWorkspaceToActOn) }
        context.services.windows.show(workspaceID: id.rawValue, in: window.state)
    }

    /// Sorts every container (the loose rows, each group) of the active
    /// window's sidebar, or only group `only`; groups keep their place and members.
    private static func sort(by key: WorkspaceSortKey, only: GroupID? = nil, _ context: AppActionContext) throws {
        guard let window = context.activeWindow else { throw ActionFailure.invalidTarget(RefusalStrings.noWindowOpen) }
        let bridge = window.sidebar
        let before = bridge.model.sections
        var names: [String: String] = [:], directories: [String: String] = [:]
        for workspace in bridge.model.allWorkspaces {
            let id = workspace.id.rawValue
            names[id] = workspace.title
            if let model = context.services.workspace(id: id) { directories[id] = directory(of: model, context) }
        }
        for section in before where section.machine != nil {
            for (group, ids) in WorkspaceSortKey.containers(of: section, only: only) where ids.count > 1 {
                let sorted = key.sorted(ids, names: names, directories: directories, recency: window.state.workspaceRecency)
                guard sorted != ids else { continue }
                let moving = sorted.map(SidebarWorkspaceID.init)
                // Optimistic: one row at a time, so the preview is sorted too.
                for (index, id) in moving.enumerated() {
                    bridge.model.apply(.reorder([id], to: DropPosition(section: section.id, group: group, index: index)))
                }
                bridge.place(moving, at: DropPosition(section: section.id, group: group, index: 0), in: before)
                bridge.rows.show() // the optimistic order leaves also when the placement changed no row (a sorted group, a refused move)
            }
        }
    }

    private static func setAllCollapsed(_ collapsed: Bool, _ context: AppActionContext) throws {
        let bridge = try context.sidebar()
        for case let .group(group) in bridge.model.sections.flatMap(\.nodes) where group.isCollapsed != collapsed {
            bridge.handle(.toggleCollapse(.group(group.id)))
        }
    }
}
