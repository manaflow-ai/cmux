import CmuxNextAgentLanes
import Foundation
import CmuxNextAccounts
import CmuxNextActions
import CmuxNextAgentList
import CmuxNextAgentPane
import CmuxNextComputerUsePreview
import CmuxNextHome
import CmuxNextCloud
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextPages
import CmuxNextSettings
import CmuxNextSidebar
import CmuxNextTabs

/// The New Tab page's chats. The cards read the app's one Chats feed (acpmux's device chat index,
/// newest few). The All chats list (cx-n0i9; the sidebar has no All chats since 2026-10-10) pages
/// from the daemon on demand (`chats.page`): the socket read and decode run off the main actor,
/// and only one page of rows reaches it. Everything opens through the shared Open Chat path
/// (``ChatsOpenCoordinator``): one click a new workspace with the agent pane, Open in Terminal
/// from a row's right-click menu. Every page also gets the saved environments, which only a New
/// Tab page may read or edit (``AgentPaneEnvironmentRequest``).
@MainActor
final class AgentPageChats {
    private(set) var chats: [AgentPaneDeviceChat] = []
    /// The Recently Closed section's newest items (NewTabClosed).
    var closed: AgentPaneClosedList = .empty
    private(set) var open: (@MainActor (String) -> Void)?
    private(set) var openInTerminal: (@MainActor (String) -> Void)?
    /// View Only from a row's right-click menu (``ChatsOpenCoordinator/open(_:inTerminal:watch:replacing:)``).
    private(set) var watch: (@MainActor (String) -> Void)?
    /// A row of the New Tab page's All chats: the chat opens in that page's tab, which becomes the
    /// chat (`(chat key, page tab key)`, Lawrence 2026-10-11: "like a browser link").
    private(set) var openHere: (@MainActor (String, String) -> Void)?
    private(set) var page: ((AgentPaneChatsQuery) async -> AgentPaneChatsPage?)?
    /// This Mac's saved environments, one store for every page (AgentTabStore.wired); none in a
    /// run with no state folder, where New Tab pages list none.
    var environments: (any AgentPaneEnvironmentStoring)?
    /// The signed-in person's platform environment API, through the existing install mint and Rust transport.
    var cloudEnvironment: (@MainActor (AgentPaneCloudEnvironmentRequest) async -> [String: Any])?
    var cloudSignIn: (@MainActor () async -> Bool)?
    var cloudSignedIn: (@MainActor () -> Bool)?
    var cloudSetup: CloudSetup?
    var gitHub: AgentPaneGitHub? // the new chat folder picker's GitHub section (``AgentPaneGitHub``)
    /// Whether a page sits in an incognito window: nothing of its chat is kept there (its drawn copy,
    /// ``AgentPaneChatSnapshots``; its sandboxed runs). Unwired, every page reads incognito and keeps nothing.
    var isIncognito: (@MainActor (AgentPaneView) -> Bool)?

    /// Follows `feed` for every page of `tabs`; cards open through `opener`.
    static func wire(_ tabs: AgentTabStore, to feed: ChatsFeed, opener: ChatsOpenCoordinator) {
        tabs.pageChats.follow(feed, open: { [weak opener] key in opener?.open(key) }) { [weak tabs] in
            guard let tabs else { return [] }
            return Array(tabs.views.values) + tabs.standaloneViews.allObjects
        }
    }

    /// The All chats list's pages come from `environment`'s daemon; rows open through `opener`.
    static func wirePager(_ tabs: AgentTabStore, environment: AcpmuxEnvironment?, opener: ChatsOpenCoordinator) {
        let chats = tabs.pageChats
        if chats.open == nil { chats.open = { [weak opener] key in opener?.open(key) } }
        chats.openInTerminal = { [weak opener] key in opener?.openInTerminal(key) }
        chats.watch = { [weak opener] key in opener?.open(key, watch: true) }
        chats.openHere = { [weak opener] key, page in opener?.open(key, replacing: page) }
        guard let environment else { return }
        chats.page = { query in
            // One bounded page (<= AgentPaneChatsQuery.maximumLimit rows), read and decoded off the main actor.
            guard var page = try? await environment.chatsPage(query) else { return nil }
            page.design = SidebarChatsDesign.tunable.value.rawValue
            return page
        }
    }

    /// The cards follow their window (acpmux sorts and pages; only that window's changes push).
    func follow(_ feed: ChatsFeed, open: @escaping @MainActor (String) -> Void, views: @escaping @MainActor () -> [AgentPaneView]) {
        self.open = open
        let window = feed.windows.window(AcpmuxChatWindows.Spec.newTabCards.window)
        window.follow(self) { [weak self] rows in
            guard let self, AgentPaneDeviceChat.replace(&chats, with: Self.deviceChats(rows)) else { return }
            for view in views() { view.deviceChats = chats }
        }
        feed.windows.open(.newTabCards)
        chats = Self.deviceChats(window.rows)
    }

    /// A new page starts with the current chats and closed items.
    func seed(_ view: AgentPaneView) {
        view.deviceChats = chats
        view.recentlyClosed = closed
        view.model.startFolders.environments = environments
        view.model.sendIsIncognito = { [weak self, weak view] in view.flatMap { self?.isIncognito?($0) } ?? true }
        view.model.onCloudEnvironment = cloudEnvironment
        view.model.onCloudSignIn = cloudSignIn
        view.model.onCloudSignedIn = cloudSignedIn
        view.model.useCloudSetup(cloudSetup)
        view.useGitHub(gitHub)
    }

    /// Wires New Tab page Cloud v2 / GitHub / environment / setup pickers.
    static func wireSandbox(_ tabs: AgentTabStore, services: AppServices) {
        tabs.cloudMachines.defaultMachineSize = { [weak services] in services?.settings.map { CloudNewWorkspaceSetting().defaultMachineSize(in: $0.snapshot.root).rawValue } }
        tabs.pageChats.cloudSignIn = { [weak services] in await services?.cloud.auth.signInEndedOnCancel() ?? false }
        tabs.pageChats.cloudSignedIn = { [weak services] in services?.cloud.auth.isSignedIn ?? false }
        // A page's chat keeps its drawn copy only outside incognito (#76577 dropped this with Cloud v1's run
        // notices, and every page then read incognito: no chat kept a copy, so none opened from one).
        tabs.pageChats.isIncognito = { [weak services] view in
            guard let services, let entry = services.agentTabs.views.first(where: { $0.value === view }) else { return true }
            return services.cache.browserTabs.isIncognitoTab(services.agentTabs.resolve(entry.key.key))
        }
        let setup = services.cloud.setup
        setup.read = { [weak services] in
            guard let services else { return .init(personal: nil, organization: nil) }
            let personal = await (services.agentTabs.host as? AcpmuxHost)?.readyCloudConnections()
            let keys = services.accounts.agentKeys
            if !keys.scopeIsSignedOut && !keys.isPersonal && !keys.loaded { await keys.refresh() }
            if keys.scopeIsSignedOut || keys.isPersonal { return .init(personal: personal, organization: []) }
            let rows = keys.currentAgents.compactMap { row in row["agent"]?.stringValue.map { (agent: $0, set: row["set"]?.boolValue == true) } }
            return .init(personal: personal, organization: keys.loaded ? CloudSetup.Snapshot.organization(keys: rows) : nil)
        }
        setup.accountScope = { [weak services] in services?.cloud.account ?? [] }
        setup.openConnectionSettings = { [weak services] family, machine, fromSend, environment, recoverySession in
            try? services?.settingsWindow.show(section: nil, route: DeepLink.cloudModelConnectionsRoute(family: family, fromSend: fromSend, machine: machine, environment: environment, recoverySession: recoverySession))
        }
        let connector = SettingsModels.cloudSetup(
            environment: { [weak services] in services.flatMap(QuitAgents.environment) },
            openSignInPage: { [weak services] url in DefaultBrowserSignIn.open(url) { services?.windows.active?.focusedPane == nil ? nil : services?.linkOpener.openSignInPage(url, beside: nil) } })
        connector.onConnections = { [weak services] in services?.cloud.setup.connectionsChanged() }
        connector.onSignInFailed = { [weak services] family, code in services?.cloud.setup.signInFailed(code, family: family) }
        setup.connectInPlace = { action in await connector.connectInPlace(action.rawValue) }
        tabs.pageChats.cloudSetup = setup
        tabs.pageChats.gitHub = .live(CloudGitHubPicker(auth: services.cloud.auth, identity: services.cloud.installIdentity), settings: services.settings) { LinkRouter.shared.openGitHubConnect($0) }
        tabs.pageChats.cloudEnvironment = { [weak services] request in
            guard let services else { return AgentPaneReply.failure(code: "cloud_disabled", message: "cloud_disabled") }
            return await services.cloudPlatformAccess.run(request)
        }
    }

    /// The newest chats, as the page cards take them.
    static func deviceChats(_ chats: [AcpmuxChat]) -> [AgentPaneDeviceChat] {
        chats.prefix(AgentPaneDeviceChat.maximumPushed).map {
            AgentPaneDeviceChat(key: $0.id, harness: $0.harness, title: $0.title, updatedAt: $0.updatedAt)
        }
    }
}

extension AppServices {
    /// The signed-in team's platform calls (``CloudPlatformAccess``) for the composer's and Settings' Cloud environments
    /// and vault: refused, with nothing sent, while Cloud is off or not signed in.
    @MainActor var cloudPlatformAccess: CloudPlatformAccess { CloudPlatformAccess(allowed: { [weak self] in self.map { !$0.registry.disabledFeatures.contains(.cloud) && $0.cloud.mayCallCloud && $0.cloud.isSignedIn } ?? false }, connection: { [weak self] in self?.machines.local.connection }, platform: { [weak self] in self?.cloud.configuration.artifactsAPIBaseURL() }, accessToken: { [weak self] in guard let cloud = self?.cloud else { throw DaemonError.notConnected }; return try await cloud.installIdentity.accessToken(team: try await cloud.auth.accessTokenTeam(requested: nil)).accessToken }) }
}

private nonisolated struct AcpmuxChatRowsAdapter: AgentPaneChatRowsHosting {
    let host: AcpmuxChatRowsHost
    private static func unwrap<T>(_ r: Result<T, AcpmuxChatRowsHost.Refusal>) throws -> T { try r.mapError { AgentPaneChatRows.refusal($0.rawValue) }.get() }
    func open(sid: String, request: Data) async throws -> String { try Self.unwrap(await host.open(sid: sid, request: request)) }
    func close(sid: String) async throws { try Self.unwrap(await host.close(sid: sid)) }
    func page(sid: String, request: Data) async throws { try Self.unwrap(await host.page(sid: sid, request: request)) }
    func blob(sid: String, id: String, request: Data) async throws -> String { try Self.unwrap(await host.blob(sid: sid, id: id, request: request)) }
    func taken(batch number: Int) { host.taken(batch: number) }
    func setHidden(_ hidden: Bool) { host.setHidden(hidden) }
    func pageGone() { host.pageGone() }
}

extension AgentPageChats {
    static var chatRowsHostFactory: AgentPaneChatRows.HostFactory { .init(receiveBody: AcpmuxChatRowsHost.receiveBody) { AcpmuxChatRowsAdapter(host: AcpmuxChatRowsHost(socketPath: $0, deliver: $1)) } }
    static func showComputerUsePreview(chat: String, card: ComputerUsePreviewRouter.ChatCard?, tabs: AgentTabStore?, onAction: @escaping @MainActor (String, ComputerUsePreviewRouter.Action) -> Void) -> Bool {
        guard let tabs, let view = tabs.views.entries.first(where: { tabs.session(of: $0.key.key, machine: $0.key.machine) == chat })?.value else { return false }
        let preview = card.map { AgentPaneComputerUsePreview(session: $0.session, app: $0.app, done: $0.done, frame: $0.frame, pointer: $0.pointer.map { .init(x: $0.x, y: $0.y, click: $0.click, windowWidth: $0.windowWidth) }, place: $0.place.map { .init(x: $0.x, y: $0.y, size: .init(rawValue: $0.size.rawValue) ?? .small) }, hidden: $0.hidden) }
        AgentPaneComputerUsePreview.show(preview, on: view) { s, a in onAction(s, { switch a { case .open: .open; case .close: .close; case .show: .show; case .place(let m): .place(.init(x: m.x, y: m.y, size: m.size.flatMap { .init(rawValue: $0.rawValue) })) } }()) }
        return true
    }
}

extension OndineMermaidRenderer {
    static func appBundled() -> OndineMermaidRenderer? { bundled(exists: { PackedResource.app.exists($0) }, loadData: { PackedResource.app.data($0) }) }
}
