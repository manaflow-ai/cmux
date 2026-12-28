import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextAppCore
import CmuxNextBridge
import CmuxNextCloudUI
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextDesign
import CmuxNextHomeEngine
import CmuxNextIcons
import CmuxNextLayout
import CmuxNextPages
import CmuxNextSidebar
import CmuxNextTabs

/// The Cloud page as a pane tab: `palette.openCloudPane` (the palette, the Window menu,
/// `cmux pane open-cloud-as` and MCP) shows the active window's Cloud tab or opens one. A user run
/// focuses it; automation opens it without moving focus. An optional `route` (the composer's Open
/// Cloud… passes `/get`, the storefront) is the page's URL fragment.
enum CloudPageHandlers {
    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        context.services.pages.register(CloudPageService(services: context.services))
        context.services.pages.register(ClassicCloudPage(services: context.services))
        context.services.machines.classicInventory.planReply = { [weak services = context.services] in try await services?.accounts.billingClient?.request("GET", "/api/billing/plan") }
        registry.bind("palette.openCloudPane", run: { invocation in
            try context.services.settingsWindow.show(section: nil, focus: invocation.allowsViewChange, route: "#/settings/cloud")
        })
    }
}

/// The Cloud v1 pane's tab (``ClassicCloudPaneView``).
private final class ClassicCloudPage: InternalPageProvider {
    private weak var services: AppServices?
    init(services: AppServices) { self.services = services }
    var page: InternalPageID { .cloudV1 }
    var title: String { ClassicCloudController.title }
    var symbol: String { "cloud" }
    var icon: IconName? { .cloud }

    func makeView(for key: String, in window: WindowController?) -> NSView {
        services.map { ClassicCloudPaneView(controller: ClassicCloudController(services: $0, in: window?.state)) } ?? NSView()
    }
}

extension ClassicCloudController {
    /// The Classic machines' actions for the window of `state` (the active one when nil).
    init(services: AppServices, in state: WindowState?) {
        let shown: () -> WindowState? = { [weak services, weak state] in state ?? services?.windows.active?.state }
        let make: @MainActor (WorkspaceSpawn, DaemonService?) async throws -> String = { [weak services] in try await Self.live(services).windows.createWorkspace($0, on: $1, into: shown()?.id) }
        let frame: () -> WindowController? = { [weak services] in shown().flatMap { services?.windows.controller(for: $0.id) } }
        let stage: () -> WorkspaceContentController? = { frame().flatMap { ClassicCloudWindowTabs.stage($0.state.stageWorkspaceID, of: $0.mountedContents, shown: $0.content) { $0.workspace.id } } }
        let tabName: @MainActor (TabModel) -> String = { [weak services] tab in services.map { TabTitleResolver(services: $0).title(tab) } ?? tab.displayTitle }
        let windowTabs: @MainActor () -> ClassicCloudWindowTabs? = { [weak services] in
            guard let services, let state = shown() else { return nil }
            return .init(tabs: state.localBrowserTabs, page: { services.cache.existingBrowser($0).map { ($0.tab.state.title, $0.tab.state.url) } }, pane: { services.locatePane($0, onMachine: $1) }, reveal: { pane, tab in
                guard let window = frame(), let workspace = services.daemon(for: pane).store.workspace(containing: pane.handle) else { return }
                services.show(in: window, workspace: workspace, pane: pane, tab: tab)
            }, closeMounted: { pane, tab in stage()?.controller(for: pane)?.close([StripTabID(tab)]) != nil }, release: { services.cache.release($0) })
        }
        let registry = services.registry
        var host = Host(
            window: { frame()?.window }, currentMachine: { stage()?.focusedPane?.daemon.machineID ?? shown()?.machineID },
            show: { [weak services] id in shown().map { services?.windows.show(workspaceID: id, in: $0, from: .thisWindow) } },
            createWorkspace: { try await make(WorkspaceSpawn(), $0) }, errorText: { ($0 as? AgentPaneCloudMachines.ClassicRefusal)?.message ?? CloudStrings.errorText($0) },
            nextCloudOpen: { AgentPaneCloudEnvironmentsFlag.cloudReleased }, showTab: { [weak services] in if windowTabs()?.show($0, on: $1) != true { _ = services?.revealTab($0, onMachine: $1) } },
            openURL: { [weak services] url in guard let services, !PaneBrowserTabOpener.reveal(url, in: frame(), services: services) else { return }
                if LinkRouter.shared.opensInCmux(url, explicit: false), let pane = stage()?.focusedPane { services.linkOpener.openWeb(url, from: pane, background: false) } else { LinkRouter.shared.open(url) }
            },
            runLocally: { [weak services] in _ = try await make(WorkspaceSpawn(name: $1, command: $0), services?.daemon) },
            workspaceName: { [weak services] in services?.shownWorkspaceName($0) ?? $0.displayName }, tabName: tabName)
        host.team = { [weak services] in (services?.cloud.auth.activeTeam.team?.displayName, services?.cloud.auth.activeTeam.isSwitching == true) }
        host.teamMenu = { [weak services] invite, create in
            ProfileMenuBuilder(registry: registry).makeTeamMenu(signedInAs: (services?.cloud.auth.user?.primaryEmail).map(ClassicCloudController.signedInAs),
                                                                invite: ClassicCloudController.inviteItem(invite), createTeam: ClassicCloudController.createTeamItem(create))
        }
        host.manageTeam = { registry.perform("accounts.show") }
        host.createTeam = { registry.perform("accounts.createTeam", invocation: ActionInvocation(arguments: ["name": .string($0)])) }
        host.windowTabs = { windowTabs()?.listed(in: $0.id) ?? [] }
        host.fillWorkspace = { [weak services] key, machine in
            let services = try Self.live(services); return try await services.machines.emptyWorkspaceRepair(machine, local: services.emptyWorkspaces).fillFirstTerminal(key)
        }
        host.perform = { action, target, name, machine in
            if action == "closeTab", windowTabs()?.close(target.id, on: machine) == true { return }
            registry.perform(action, invocation: ClassicCloudController.invocation(of: action, on: target, name: name, machine: machine))
        }
        host.shortcut = { registry.effectiveShortcut(for: $0)?.displayString }
        host.currentTab = { stage()?.focusedPane?.stripModel.selectedID?.rawValue }
        host.currentWorkspace = { shown()?.stageWorkspaceID ?? shown()?.workspaceID }
        host.openPage = { [weak services, openURL = host.openURL] url, place in
            guard let pane = stage()?.focusedPane else { return openURL(url) }
            let opener = PaneBrowserTabOpener(controller: pane), splits = place == .pane && opener.opensInSplit
            if place == .pane, opener.makesUnmovableTab {
                return ClassicCloudWindowTabs.split(pane.pane, on: pane.daemon, mounted: { _ = services?.paneMounts.generation; return stage()?.controller(for: $0) }) { _ = ($0 ?? pane).newBrowserTab(url: url) }
            }
            _ = pane.newBrowserTab(url: url, split: splits ? BrowserTabSplitRequest(direction: .right) { _ in } : nil)
        }
        self.init(inventory: services.machines.classicInventory, host: host)
    }

    /// The sidebar's machines from elsewhere. A Classic VM's header is its entry point, even before its daemon lists a workspace.
    static func sidebarRemotes(of machines: MachineRegistry) -> [(DaemonService, SidebarMachine, Bool, String?)] {
        machines.classic.map { ($0.daemon, SidebarBridge.machine(for: $0.daemon, name: $0.name, kind: .cloud).classicHeader(status: $0.headerStatus), true, Strings.untitledTerminal) }
            + machines.ssh.map { ($0.daemon, SidebarBridge.sshMachine($0, machines: machines), true, nil) }
    }

    /// What `bridge`'s sidebar presses do: a Classic header opens its machine, everything else is the bridge's own.
    static func sidebarHandler(for bridge: SidebarBridge) -> (SidebarIntent) -> Void {
        ClassicCloudSidebarActions(model: bridge.model).classicIntentHandler(fallback: { [weak bridge] in bridge?.handle($0) }) { [weak bridge] id, create in
            guard let services = bridge?.services, let state = bridge?.state else { return }
            await ClassicCloudController(services: services, in: state).openReporting(id, create: create)
        }
    }
}

extension DockEmptyView {
    /// The empty right dock (`isMain`) of `window` also offers Chief, and Cloud v1 to a paid Classic account.
    func configure(in window: WindowController, isMain: Bool, openChief: @escaping @MainActor (String) -> Void) {
        let services = window.services
        configureChief(title: isMain ? HomeStrings.chiefName : nil, conversation: { [weak services] in services.flatMap { TopHomePageView.chief($0.home) } }, open: openChief)
        configureCloud(title: isMain ? ClassicCloudController.title : nil, isAvailable: { [weak services] in services?.machines.classicInventory.isClassicEntitled == true },
                       open: { [weak window] in window?.sidebar.container.sidebarView.cloudV1.onPress?() })
    }
}

extension SidebarCloudButton {
    /// `window`'s cloud button: there only for a paid Classic account, and it toggles the right dock's Cloud v1 tab.
    func install(in window: WindowController) {
        let services = window.services
        // A docked workspace draws while another one is the window's content.
        let pane: @MainActor (PaneModel) -> PaneController? = { [weak window] model in
            window?.mountedContents.lazy.compactMap { $0.controller(for: model) }.first
        }
        let dock = ClassicCloudDock(daemon: services.daemon, host: .init(
            frame: { [weak window] in window }, workspace: { [weak services] in services?.workspace(id: $0) },
            selectedTab: { pane($0)?.selectedTab }, isMounted: { [weak services] in _ = services?.paneMounts.generation; return pane($0) != nil },
            select: { [weak services] tab, model in pane(model).map { services?.pages.reveal(tab, in: $0) } },
            openTab: { [weak services, weak window] model in
                guard let services, let window else { return }
                _ = services.pages.openStoreTab(.cloudV1, in: model, of: services.daemon(for: model), services: services, controller: pane(model), window: window, focus: true)
            },
            fillFirstTab: { [weak services] in try await services?.emptyWorkspaces.fillFirstTab($0, $1) },
            showPage: { [weak services, weak window] in _ = services?.pages.show(.cloudV1, in: window, focus: true) }))
        offer(while: { [inventory = services.machines.classicInventory] in inventory.isClassicEntitled }, onPress: { dock.toggle() })
    }
}
