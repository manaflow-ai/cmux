import CmuxNextActions
import CmuxNextAgentActivity
import CmuxNextAgentLanes
import CmuxNextBridge
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextSidebar
import CmuxNextWindowRules
import Foundation

/// `agent.openSessionWorkspace`: a new workspace whose selected tab is the
/// agent chat of an EXISTING acpmux session. The Home Chief runs each
/// subagent it spawns this way (optchat-chief `spawn`), so the user sees
/// every subagent in the sidebar, watches its chat and tool calls, and can
/// write to it. The agent tab on `session` is the workspace's first and only
/// tab, selected in every window; no terminal is made (Leo, 2026-10-28: "we
/// don't want to just be seeing these bare terminals"). Nothing takes focus or
/// switches workspaces.
/// Closing the tab or the workspace only detaches from the session; the
/// session ends only when someone ends it.
///
/// Arguments: ``AgentSessionWorkspaceRequest``.
/// A `key` that names a listed workspace opens nothing: a launcher run again finds its row.
/// A `name` that already has a row in that group (a lane
/// re-homed to another machine, whose new session has a new key) gets the
/// chat as a tab of that row, never a second row of the same name.
/// An agent's call (`callerAgentSession`) records that agent's session as
/// the opened session's lineage parent (``AgentSessionParents``), so the
/// sidebar's session tree nests the new workspace under the caller's even
/// when the session's daemon lists no lineage (a remote or older daemon).
enum AgentSessionWorkspace {
    /// How long an agent-opened workspace keeps asking for its create and first chat tab through late
    /// daemon replies (one budget for both): a Chief session may be starting on a busy host.
    static let firstTabBudget: Duration = .seconds(120)
    @MainActor private static var opening: [AgentSessionParents.Identity: ActionResultWork] = [:]

    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        registry.bind("agent.openSessionWorkspace", run: { invocation in
            try open(invocation, context: context)
        })
    }

    private static func open(_ invocation: ActionInvocation, context: AppActionContext) throws {
        let request = try AgentSessionWorkspaceRequest(invocation, sessionRequired: MiscHandlerStrings.sessionRequired)
        let parent = invocation.callerAgentSession.flatMap { caller in
            AgentSessionParents.callerIdentity(caller, in: context.services.agentTabs.listTabs().map {
                AgentSessionRef(host: $0.record.host, session: $0.record.session)
            })
        }
        let target: (session: String, host: String?)
        do {
            target = try AgentLaneStore.shared.tabSession(request.session, host: request.host, localHost: context.services.agentTabs.localHost)
        } catch { throw ActionFailure(message: error.description) }
        context.services.registry.track(result: try answering(session: target.session, name: request.name, defaultName: request.defaultName, key: request.key, cwd: request.cwd,
                                                              host: target.host, group: request.group, top: request.top, focus: invocation.allowsViewChange, parent: parent,
                                                              services: context.services, coalescesOpen: invocation["key"] == nil))
    }

    /// Starts the new workspace for `session` (see the type) and returns its
    /// work. Start Agent's Return (cx-hkat) puts its started chat in the
    /// sidebar this way too. `parent` is the session of the agent that asked
    /// (nil for a person), recorded once the chat tab opens. Throws when this
    /// build has no agent page or the daemon is offline.
    @discardableResult
    static func open(session: String, name: String?, defaultName: String? = nil, key: WorkspaceKey = .generate(), cwd: String?, host: String? = nil,
                     group: String? = nil, top: Bool = false, focus: Bool = false, parent: AgentSessionParents.Identity? = nil,
                     services: AppServices,
                     beforeFirstTab: (@MainActor @Sendable () async -> Void)? = nil) throws -> ActionWork {
        try answering(session: session, name: name, defaultName: defaultName, key: key, cwd: cwd, host: host, group: group, top: top, focus: focus, parent: parent, services: services, beforeFirstTab: beforeFirstTab).failureWork
    }

    /// ``open(session:name:defaultName:key:cwd:host:group:top:focus:parent:services:beforeFirstTab:)``, answering the chat's ids (``AgentSessionOpenAnswer``).
    static func answering(session: String, name: String?, defaultName: String? = nil, key: WorkspaceKey = .generate(), cwd: String?, host: String? = nil, group: String? = nil, top: Bool = false,
                          focus: Bool = false, parent: AgentSessionParents.Identity? = nil, services: AppServices, coalescesOpen: Bool = false,
                          beforeFirstTab: (@MainActor @Sendable () async -> Void)? = nil) throws -> ActionResultWork {
        guard services.agentTabs.canHostChat else { throw ActionFailure(message: MiscHandlerStrings.quickChatUnavailable) }
        let daemon = services.daemon
        guard let connection = daemon.connection, services.agentTabs.localHost != nil, case let repair = services.emptyWorkspaces else {
            throw ActionFailure(message: MiscHandlerStrings.daemonOffline)
        }
        let logger = daemon.logger
        let targetHost = host ?? services.agentTabs.localHost ?? ""
        let identity = AgentSessionParents.identity(host: targetHost, session: session)
        // Two launchers can both recover from a closed key before either replacement row is listed.
        if coalescesOpen, let work = opening[identity] {
            return Task { @MainActor in
                let result = await work.value
                if focus, case .success = result, let live = AgentSessionTab.liveTab(showing: session, host: host, services: services) {
                    _ = services.revealTab(live.tab.id)
                }
                return result
            }
        }
        // A caller's key that names a listed workspace already shows the session (a launcher run again), or its stand-in (the key's first run in flight);
        // a session a live tab of any workspace shows (an agent's open-tab, an open under another key) gets no second workspace either: one session, one
        // sidebar row (ask-e3ce1c3684). Nothing is opened twice: it answers that chat tab (shown when the run may change the view), else the workspace.
        let listed = services.machines.workspace(id: key.rawValue)?.0 ?? daemon.store.workspaces.first(where: { $0.key == key })
        let live = AgentSessionTab.liveTab(showing: session, host: host, services: services, in: listed == nil ? nil : key.rawValue)
        if listed != nil || live != nil {
            if focus, listed == nil, let live { _ = services.revealTab(live.tab.id) }
            let answer = AgentSessionOpenAnswer.fields(session: session, tab: live?.tab, pane: live?.pane, workspace: listed ?? live.flatMap { services.daemon(for: $0.pane).store.workspace(containing: $0.pane.handle) })
            return Task { .success(answer) }
        }
        let windows = services.windows
        let destination = windows.active.flatMap { windows.isIncognito(window: $0.state.id) ? nil : $0.state.id }
            ?? windows.registry.value.mostRecentOpen()
        // A named predecessor in this window can accept the chat without redirecting it to another window.
        if let group, let name,
           let row = SidebarEdits.predecessor(named: name, inGroup: group, inEach: windows.controllers.filter { $0.state.id == destination }.map(\.sidebar.model.sections)) {
            return reuse(row, session: session, key: key, host: host, focus: focus, parent: parent, services: services)
        }
        // A chat its tab would refuse (or, before localHost resolves, could not bind) makes no workspace: made first, its row listed and closed again (Leo, 2026-11-05).
        if let refusal = WorkspaceCreation.sessionTabRefusal(host: host, on: daemon, tabs: services.agentTabs) { throw ActionFailure(message: refusal) }
        let home = services.machines.local
        let room = destination.flatMap { windows.states[$0]?.profileID }.flatMap { home.store.profile($0)?.id }
        let placed = expectPlacement(key.rawValue, group: group, top: top, parent: parent, window: destination, windows: windows)
        if let destination {
            windows.claimNew(workspaceID: key.rawValue, window: destination)
            if let room { home.expectPinBeforeCreate(session: daemon.store.registryID, key: key, room: room) }
        }
        // The lineage parent before the row lists, so the row nests under its caller from its first frame, never moves under it later.
        SidebarSessionTreeFeed.shared.recordedParents.record(parent, of: identity)
        // A caller's `name` (`agents chat new --name`) is pinned (#56422); `defaultName` stays automatic. No group: workspace and chat show now (P4) with Cmd-N's pending row at their slot, in a window whose space lists them (never drawn elsewhere first).
        let nameSource: WorkspaceNameSource? = name == nil ? nil : .user, tabs = services.agentTabs, machine = MachineID(daemon.machineID), shownName = name ?? defaultName ?? SidebarMapping.nextWorkspaceName(in: daemon.store, reserved: PendingWorkspaceRows.shared.reservedNames(on: machine) { services.workspace(id: $0) != nil }), membership = WindowProfiles.membership(services.machines)
        let window = (group == nil && tabs.showsWorkspaceAtOnce(on: daemon) && AgentTabStore.hostRefusal(host, localHost: tabs.localHost, chiefHost: tabs.chiefHost, daemonIsLocal: daemon.isLocal) == nil ? destination : nil).flatMap { window in membership.flatMap { membership in daemon.store.registryID.map { membership.contains(.init(session: $0, key: key.rawValue), in: windows.controller(for: window)?.state.profileID ?? .defaultProfile) } } ?? true ? window : nil }
        let instant = window.flatMap { window in PendingWorkspaceRows.shared.add(creating: key.rawValue, window: window, machine: machine, name: shownName, opensPage: true, slot: placed.slot, byDefault: placed.rule, unpinned: true); return tabs.showWorkspace(key, name: shownName, nameSource: nameSource, index: nil, cwd: nil, token: nil, session: (session, host, true), firstTabKeyed: true, on: daemon, repair: repair) }
        let work = ActionResultWork { @MainActor in
            defer { if coalescesOpen { opening[identity] = nil } }
            do {
                // A Chief session may be starting on a busy host. Keep one generous deadline for
                // workspace creation and its first chat tab; abandoning the tab after the short
                // control deadline leaves the daemon's late about:blank commit as a bare row.
                let giveUp = ContinuousClock.now + Self.firstTabBudget
                // The session's chat is the workspace's first tab: a workspace store tab bound to
                // the session (agent-session-tabs-v1), saved and restored with the workspace like any
                // tab. No terminal first: one running `acpmux attach` landed as a bare "~" shell
                // whenever its start missed the deadline (Leo, 2026-10-21 and 2026-10-28).
                _ = try await home.connection?.pinWorkspaceBeforeCreate(session: daemon.store.registryID, key: key, to: room, until: giveUp)
                if let instant { _ = try await instant.confirm(giveUp) }
                let tab = if let instant { tabs.resolve(instant.tabKey) } else {
                    try await WorkspaceCreation.createWithFirstTab(key, name: name ?? defaultName, nameSource: nameSource, on: connection, repair: repair,
                                                                   giveUp: giveUp) { created in
                        await beforeFirstTab?()
                        return try await WorkspaceCreation.sessionTab(session, in: created, host: host, linked: true,
                                                                      mutationID: created.firstChatTabMutationID, until: giveUp, on: daemon, tabs: tabs)
                    }
                }
                // The workspace's first pane once the store mirrors it, found
                // by the key chosen here (as CloudHandlers finds its anchor).
                guard let pane = await daemon.store.firstPane(mirroring: key) else {
                    throw ActionWorkFailure("agent.openSessionWorkspace: the pane of workspace \(key.rawValue) did not appear")
                }
                // Selected wherever the workspace is shown later, never shown now.
                if focus {
                    for window in services.windows.controllers {
                        window.state.selection.select(tab, in: pane.id)
                    }
                }
                logger.info("agent.openSessionWorkspace: session \(session, privacy: .public) in workspace \(key.rawValue, privacy: .public) tab \(tab, privacy: .public)")
                return .success(AgentSessionOpenAnswer.fields(session: session, tab: daemon.store.tab(idOrResource: tab), tabID: tab, pane: pane, workspace: daemon.store.workspace(containing: pane.handle)))
            } catch let refusal as AgentTabRefusal {
                instant?.abandon()
                windows.forgetCreate(key.rawValue)
                _ = windows.createFailed(key.rawValue, refusal)
                return .failure(ActionWorkFailure("agent.openSessionWorkspace: \(refusal.message)"))
            } catch {
                instant?.abandon()
                windows.forgetCreate(key.rawValue)
                _ = windows.createFailed(key.rawValue, error)
                logger.error("agent.openSessionWorkspace failed: \(String(describing: error), privacy: .public)")
                return .failure(ActionWorkFailure(log: "agent.openSessionWorkspace: \(error)"))
            }
        }
        if coalescesOpen { opening[identity] = work }
        return work
    }

    /// Registers the sidebar placement of new workspace `id`: into the named `group` alone, else below the caller's
    /// grouped row, else like Cmd-N (`workspaces.newPlacement`, cx-caoh); `top` first below Home. A named group is the
    /// row's only place: Cmd-N's slot in the window's current group first, then a move across to `group`, showed every
    /// agent's session in the wrong group for a moment (Leo, 2026-11-01: "it looks really odd when they pop up into some
    /// existing group on the sidebar as a workspace and then go to wherever they're supposed to go to").
    /// Returns the slot and the default rule it registered (a stand-in's pending row takes them).
    @discardableResult
    @MainActor static func expectPlacement(_ id: String, group: String?, top: Bool, parent: AgentSessionParents.Identity?,
                                           window: String? = nil, windows: WindowManager) -> (slot: WorkspaceSlot?, rule: NewWorkspaceDefaultSlot?) {
        // The placement is cmux-window-rules `chat::agent::session_placement`; no answer places it like Cmd-N.
        let placement = WindowRules().sessionPlacement(group: group != nil, top: top)
        var join: (@MainActor @Sendable (String, any WorkspaceSpawnSidebar) -> Void)?
        if let group, placement?.joinsGroup == true {
            // The daemon lists it loose; the pass that first lists it sends the join (``GroupJoinRows``), or this
            // placement does when it runs first: one join, and the row draws in its group from its first frame.
            PendingWorkspaceRows.shared.groupJoins.hold(id, group: group)
            join = { id, sidebar in
                guard let sidebar = sidebar as? SidebarBridge, case let joins = PendingWorkspaceRows.shared.groupJoins, joins.holds(id), joins.claim(id) else { return } // released or joined: none
                AgentSessionWorkspace.join(id, group: group, sidebar: sidebar)
            }
        }
        let own = placement?.belowCaller == true
            ? AgentSessionParents.workspace(of: parent, in: windows.services.machines.allWorkspaces.map { $0.0 }) : nil
        let slot = own.flatMap { WorkspaceSlot.belowGrouped($0, in: windows.controllers.flatMap { $0.sidebar.model.sections }) }
        let defaultSlot: WindowRules.SessionPlacement.DefaultSlot? = if let placement { placement.defaultSlot } else { .newWorkspace }
        let rule: NewWorkspaceDefaultSlot? = switch defaultSlot {
        case .top?: NewWorkspaceDefaultSlot(placement: .top, current: nil, named: true)
        case .newWorkspace?: NewWorkspacePlacements.rule(for: window, in: windows)
        case nil: nil
        }
        NewWorkspacePlacements.expect(id, in: window, slot: slot, byDefault: rule, then: join, windows: windows)
        return (slot, rule)
    }

    /// The chat of a re-homed lane's new session as a tab of its predecessor's
    /// row `row`, selected there; the caller's `key` is the tab's creation key,
    /// so a launcher run again gets the same tab.
    private static func reuse(_ row: SidebarWorkspaceID, session: String, key: WorkspaceKey, host: String?, focus: Bool,
                              parent: AgentSessionParents.Identity?, services: AppServices) -> ActionResultWork {
        let daemon = services.daemon
        let logger = daemon.logger
        return Task { @MainActor in
            do {
                guard let pane = await daemon.store.firstPane(mirroring: WorkspaceKey(rawValue: row.rawValue)) else {
                    return .failure(ActionWorkFailure("agent.openSessionWorkspace: the pane of workspace \(row.rawValue) did not appear"))
                }
                let pending = try services.agentTabs.open(in: pane.handle, of: daemon, session: session, linked: true, host: host,
                                                          idempotencyKey: key.rawValue)
                let created = try await pending.value()
                if focus {
                    for window in services.windows.controllers {
                        window.state.selection.select(created.key, in: pane.id)
                    }
                }
                SidebarSessionTreeFeed.shared.recordedParents.record(parent, of: AgentSessionParents.identity(host: host ?? services.agentTabs.localHost ?? "", session: session))
                logger.info("agent.openSessionWorkspace: session \(session, privacy: .public) in its predecessor's workspace \(row.rawValue, privacy: .public)")
                return .success(AgentSessionOpenAnswer.fields(session: session, tab: daemon.store.tab(id: created.key), tabID: created.key, pane: pane, workspace: daemon.store.workspace(containing: pane.handle)))
            } catch let refusal as AgentTabRefusal {
                return .failure(ActionWorkFailure("agent.openSessionWorkspace: \(refusal.message)"))
            } catch {
                return .failure(ActionWorkFailure(log: "agent.openSessionWorkspace: \(error)"))
            }
        }
    }

    /// Moves workspace `id` into the sidebar group named `name` (`SidebarEdits.group(named:accepting:in:)`), or into a
    /// new group of that name when none can hold it: the path of a row drag and of New Group, so it is one
    /// undoable sidebar edit.
    @MainActor static func join(_ id: String, group name: String, sidebar: SidebarBridge) {
        let ids = [SidebarWorkspaceID(id)]
        let machine = sidebar.services.machines.daemon(forWorkspace: id).map { MachineID($0.machineID) } // its row is held out of the list
        if let target = SidebarEdits.group(named: name, accepting: SidebarWorkspaceID(id), in: sidebar.model.sections, machine: machine) {
            sidebar.handle(.move(ids, toGroup: target))
            return
        }
        // Outer spaces are not part of the label.
        sidebar.groupFlow.newGroup(of: ids, name: name.trimmingCharacters(in: .whitespacesAndNewlines), byUser: false)
    }
}
