import CmuxNextActions
import CmuxNextAgentActivity
import CmuxNextAgentLanes
import CmuxNextDesign
import CmuxNextSettings
import CmuxNextSidebar

/// The Priority view's wiring (the feed lives in CmuxNextAgentLanes): the settings, the Toggle
/// Priority View action and shortcut, the chat jump and the rows' actions
/// (`SidebarPriorityRowActions`), which its hover buttons run through the registry.
extension SidebarPriorityFeed {
    static let toggleAction: ActionID = "sidebar.priorityView.toggle"

    convenience init(services: AppServices) {
        self.init(settings: .app,
                  hooks: Hooks(shortcut: { [weak services] in services?.registry.shortcutDisplay(for: Self.toggleAction) },
                               open: { [weak services] lane in if let services { Self.open(lane, services: services) } },
                               rowAction: { [weak services] action in
                                   if let services { SidebarPriorityRowActions.perform(action, in: services.registry) }
                               },
                               toggleShown: { [weak services] in _ = services?.registry.perform(Self.toggleAction, invocation: ActionInvocation(origin: .user)) },
                               isOpened: { AgentPriorityChats.app.openedSessions.contains($0, machine: $1) },
                               openSession: { [weak services] id in if let services { Self.open(session: id, services: services) } }),
                  chats: .app)
    }

    /// Opens a row's chat on the machine that supplied the retained row, else a new tab here (the
    /// `cmux://session/<id>` path).
    static func open(_ lane: AgentActivityLane, services: AppServices) {
        if let machine = AgentPriorityChats.app.sourceMachine(for: lane.id) {
            if let tab = services.agentTabs.tab(showing: lane.id, where: { _, tabMachine in tabMachine == machine }),
               services.revealTab(tab, onMachine: machine) { return }
            if let tab = AgentPriorityChats.app.remoteTab(showing: lane.id, onMachine: machine),
               services.revealTab(tab, onMachine: machine) { return }
        } else {
            if let tab = services.agentTabs.tab(showing: lane.id), services.revealTab(tab) { return }
            if let tab = AgentPriorityChats.app.remoteTab(showing: lane.id), services.revealTab(tab) { return }
        }
        services.agentActivityPage.jump(to: lane)
    }

    /// Opens an archived chat no lane lists (a closed one): the tab that shows it, else the
    /// `cmux://session/<id>` path in the focused pane, as any session link opens.
    static func open(session id: String, services: AppServices) {
        if let tab = services.agentTabs.tab(showing: id), services.revealTab(tab) { return }
        do {
            try DeepLinkNavigator(services: services).open(DeepLink(.session(id, turn: nil)), background: false, asking: false)
        } catch {
            services.registry.refuse(String(describing: error))
        }
    }

    /// Toggle Priority View flips `sidebar.priorityView.shown` while the view is installed.
    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        let preferences = { @MainActor @Sendable in context.services.settings?.snapshot.sidebarSections ?? .defaults }
        registry.bind(toggleAction, unavailable: { preferences().priorityViewEnabled ? nil : SidebarPriorityPanel.unavailableReason }) { _ in
            try AppearanceHandlers.requireUnmanaged(SidebarPriorityViewSetting.shownPath, context)
            context.writeSetting("toggle priority view", SidebarPriorityViewSetting.shownPath, .bool(!preferences().priorityViewShown))
        }
        let machines = context.services.machines, services = context.services
        // The Priority view's open sessions, by session (one observation per tab, never a walk of every tab): a tab's page's session, else its record's.
        AgentPriorityChats.app.openedSessions.follow(tabs: { [weak machines] in machines?.daemons.flatMap(\.store.liveTabs) ?? [] }, opened: { [weak services] tab in
            guard let record = tab.agentSession else { return .init() }
            let machine = services?.machines.daemon(forTab: tab).machineID
            let session = services.flatMap { $0.agentTabs.sessions[$0.agentTabs.tabKey(tab.id, machine: machine ?? MachineRegistry.localID)] } ?? record.session
            return .init(machine: machine, session: session)
        })
        AgentPriorityChats.app.machines = .init(remote: { [weak machines] in machines?.priorityMachines ?? [] },
                                                peer: { [weak machines] in machines?.machineName(peer: $0) },
                                                local: { nil }, localID: { MachineRegistry.localID }) // This Mac's rows gain its name with `sidebar.showLocalMachine` (#22763).
        SidebarPriorityRowActions(chats: .app, unavailable: { preferences().priorityViewEnabled ? nil : SidebarPriorityPanel.unavailableReason }).bind(into: registry)
        AgentNeedsInputJump(chats: .app, tabs: { AgentNeedsInputJump.tabs(of: context.services.daemon.store) })
            .bind(into: registry, open: { Self.open($0, services: context.services) }, reveal: { _ = context.services.revealTab($0) })
    }
}
