#if os(iOS)
import CmuxDeviceHub
import CmuxMobileAgentChat
import CmuxMobileArtifacts
import CmuxMobileAuth
import CmuxMobileBrowserStream
import CmuxMobileChief
import CmuxMobileDesign
import CmuxMobileFeed
import CmuxMobileLive
import CmuxMobileModel
import CmuxMobileNotifications
import CmuxMobileScreenSharing
import CmuxMobileSettings
import CmuxMobileTerminal
import CmuxMobileVoice
import CmuxMobileWorkspaces
import OSLog
import Observation
import SwiftUI
import UIKit

private let theme = CmuxMobileTheme.standard
private let shellLog = Logger(subsystem: "dev.cmux.mobile", category: "shell")

/// Root tabs: Chief, Workspaces, Feed, Settings; there is no Search tab. The Feed shows only
/// while ``FeedGate`` allows it (a DEV build's `features.feed` switch); otherwise the other three.
/// Chief is the conversation with the person's main Chief, the tab's root (Aziz, 2026-12-06:
/// "home tab on iOS will turn into Chief and it will simply be a single conversation of the main
/// chief"); it was Home, a list of the Mac's conversations.
enum RootTab: String, Hashable, CaseIterable {
    /// `search` is the bar's separate search tab (a `UISearchTab`, drawn apart at the bar's
    /// trailing end). It is a button, never the selected tab: a tap opens the Workspaces list's
    /// search (``ShellModel/openWorkspacesSearch()``, `ShellTabBarController`).
    /// `teams` is a PROTOTYPE (`duo.teams` = tab): only on a wide window (``WideTeams``).
    case chief, workspaces, feed, teams, settings, search

    /// The tab a launch argument names (`-cmux-mobile-tab`). `home`, the Chief tab's name before it
    /// became Chief's conversation, still opens it: older scripts and capture scenes say it.
    init?(launchName: String) {
        self.init(rawValue: launchName == "home" ? RootTab.chief.rawValue : launchName)
    }

    /// The tabs the bar shows, in order.
    static func shown(feedEnabled: Bool, teams: Bool = false) -> [RootTab] {
        allCases.filter { ($0 != .feed || feedEnabled) && ($0 != .teams || teams) }
    }

    /// `tab`, or Chief (the first tab) where the bar has no such tab: a saved or requested Feed
    /// while it is hidden.
    static func available(_ tab: RootTab, feedEnabled: Bool) -> RootTab {
        tab == .feed && !feedEnabled ? .chief : tab
    }
}

/// Shell-level state and actions shared by the tabs and the sidebar.
@MainActor
@Observable
final class ShellModel {
    let store: AppStore
    let auth: CmuxMobileAuthModel
    let settings: SettingsStore
    @ObservationIgnored let terminalTabs = GhosttyTerminalTabContent()
    /// The Mac filter Workspaces and Chief's Mac choice share (remembered per team).
    @ObservationIgnored let macFilter = MacFilter()
    let sidebar: SidebarModel
    /// New workspaces: the linked Mac's daemon once live data starts; before
    /// that nothing can be created (the mock only in DEBUG mock mode).
    let creator: WorkspaceCreator
    #if DEBUG
    /// The mock backend (DEBUG demos make it refuse once).
    let mockCreation: MockWorkspaceCreationBackend
    /// Mock mode's Mac terminals on the live attach path (`-cmux-mobile-mock-mac-terminals`).
    @ObservationIgnored private var mockMacTerminals: MockMacTerminals?
    #endif
    /// The backend with no live data.
    private let offlineCreation: any WorkspaceCreationBackend

    /// Whether the Feed tab shows (``FeedGate``; `ShellTabs` follows the DEV switch live, a test
    /// names it). Turned off while on the Feed: Chief, and no chat is kept on the Feed's stack.
    var feedEnabled: Bool {
        didSet {
            guard !feedEnabled else { return }
            feedPath.removeAll()
            if tab == .feed { tab = .chief }
        }
    }

    /// Counts the Search tab's taps (``openWorkspacesSearch()``): each one opens the Workspaces
    /// list's search field with the keyboard up (`WorkspacesList`'s `searchRequest`).
    var workspacesSearchRequest = 0

    /// PROTOTYPE (`duo.teams`): where team switching lives now (``WideTeams``); `ShellTabs` sets it
    /// from the DEV switch and the layout class.
    var wideTeams: WideTeams = .drawer

    /// The bar's Search tab was tapped: the Workspaces tab (as it was, when it is the one showing)
    /// with its list's search field focused. From another tab, a workspace page left open on
    /// Workspaces goes back to the list first, so the field is there to focus.
    func openWorkspacesSearch() {
        if tab != .workspaces, !workspacesSplit, !workspacesPath.isEmpty { workspacesPath.removeAll() }
        tab = .workspaces
        workspacesSearchRequest &+= 1
    }

    /// The selected tab's item was tapped again: what is pushed on its stack closes, back to its
    /// root, as a tab bar's navigation stack does. A workspace open beside the list stays.
    /// How many pages are pushed on a tab's stack (none on the wide split's Workspaces).
    func depth(of tab: RootTab) -> Int {
        switch tab {
        case .chief: chiefPath.count
        case .workspaces: workspacesSplit ? 0 : workspacesPath.count
        case .feed: feedPath.count
        case .settings: Self.settingsDepth(settingsPath, split: workspacesSplit)
        case .teams, .search: 0
        }
    }

    /// Settings' pushed pages. In the wide layout (``workspacesSplit`` follows it) the path's first
    /// route is the page beside the list (`SettingsScreen`'s split), not a push.
    static func settingsDepth(_ path: [SettingsRoute], split: Bool) -> Int {
        split ? max(path.count - 1, 0) : path.count
    }

    /// Settings' path once its tab is tapped again: back to the root, or in the wide layout back to
    /// the page beside the list, which stays chosen.
    static func settingsRoot(_ path: [SettingsRoute], split: Bool) -> [SettingsRoute] {
        split ? Array(path.prefix(1)) : []
    }

    func popToRoot(of tab: RootTab) {
        switch tab {
        case .chief: if !chiefPath.isEmpty { chiefPath = NavigationPath() }
        case .workspaces: if !workspacesSplit, !workspacesPath.isEmpty { workspacesPath.removeAll() }
        case .feed: if !feedPath.isEmpty { feedPath.removeAll() }
        case .settings:
            let root = Self.settingsRoot(settingsPath, split: workspacesSplit)
            if settingsPath != root { settingsPath = root }
        case .teams, .search: break
        }
    }

    var tab: RootTab = .chief {
        didSet {
            // With the Feed hidden it is never selected, whoever asks (a notification, a demo,
            // a saved or launch tab): Chief instead, so the screen is never blank.
            if !feedEnabled, tab == .feed { tab = .chief; return }
            updateInteractiveOpen()
            updateShownMacs()
        }
    }
    /// What is pushed over the main Chief's conversation (Chief's tab root): another Chief's
    /// conversation, an agent chat a link or New Message opened.
    var chiefPath = NavigationPath() { didSet { updateInteractiveOpen() } }
    /// Typed: a workspace page must not nest a SwiftUI NavigationStack (the
    /// terminal tab hosts its own page), or SwiftUI traps with
    /// `comparisonTypeMismatch` when the nested stack joins this path.
    var workspacesPath: [Workspace] = [] {
        didSet {
            updateInteractiveOpen()
            updateShownMacs()
        }
    }
    /// The Workspaces tab shows the list beside the open workspace (a regular-width window:
    /// iPhone Duo's inner display) instead of pushing it over the list. `ShellTabs` sets it from
    /// the layout class, an update after the layout changes. The list stays on screen there, so
    /// the drawer pan stays too. The tab bar reads the layout itself (``showsTabBar(on:layout:)``),
    /// in the update that swaps the container.
    var workspacesSplit = false {
        didSet {
            guard workspacesSplit != oldValue else { return }
            // A fold: the stack takes over with the open workspace pushed (workspacesStackWrote).
            workspacesStackSettling = workspacesSplit || workspacesPath.isEmpty
                ? nil : ContinuousClock.now + workspacesStackSettleTime
            updateInteractiveOpen()
        }
    }
    /// From a fold until the stack's top page comes on screen, at most
    /// ``workspacesStackSettleTime``: the stack's writes that drop the page are refused
    /// (``workspacesStackWrote(_:)``).
    @ObservationIgnored private var workspacesStackSettling: ContinuousClock.Instant?
    /// How long a fold holds the stack at most. Stacks that settled showed their page 0.18 to
    /// 0.47 s after the fold (28 dumped folds).
    @ObservationIgnored var workspacesStackSettleTime: Duration = .seconds(2)
    /// The stack reads it, so a write it refuses (``workspacesStackWrote(_:)``) hands it the path
    /// again.
    private(set) var workspacesStackSync = 0
    /// Which build of the workspace page is up: the page's identity (`WorkspacesScreen`), bumped
    /// when code shows a workspace over a page (`navigate`'s `.workspaces` step), so that page is
    /// built again in place.
    var workspacePage = 0
    var feedPath: [AgentChatDestination] = [] { didSet { updateInteractiveOpen() } }
    var settingsPath: [SettingsRoute] = [] { didSet { updateInteractiveOpen() } }
    /// The tab bar's badges, at most one change a second (``TabBadges``).
    @ObservationIgnored let tabBadges: TabBadges
    /// The moves code makes (links, notifications, the launch restore), one step at a time (`navigate`).
    @ObservationIgnored let navigator = ShellNavigator()

    var toast: CmuxMobileToast?
    var editingTeam: Team? { didSet { updateTerminalsCovered() } }
    /// Live data (signed in for real with a `cmux-mobile-api` base URL); nil in mock mode.
    /// The same load is retried from Workspaces; mock recovery reloads its fixture.
    func retryWorkspaces() async {
        if let live { live.retry(); return }
        if reviewDemo { store.loadReviewDemo(); return }
        #if DEBUG
        if mockMode {
            let loaded = AppStore.mock()
            store.teams = loaded.teams
            store.workspaces = loaded.workspaces
            store.teamDataState = .loaded
        }
        #endif
    }

    var live: LiveCoordinator?
    /// Settings → Connection's device list and account deletion (live mode).
    private(set) var deviceDirectory: (any SettingsDeviceDirectory)?
    /// The Macs' terminal sizing policies (Settings and Connected Devices).
    var sizingService: (any TerminalSizingService)? { live }
    /// Screen Sharing with the account's Macs while signed in (Settings → Screen Sharing).
    private(set) var screenSharing: ScreenSharingService?
    /// Whether Screen Sharing would run for the account (signed in, or DEBUG mock mode); the
    /// feature's gate decides whether it does (`refreshScreenSharing`).
    @ObservationIgnored var screenSharingSignedIn = false
    /// DEBUG mock mode (Settings → Developer → Mock): sample content only.
    let mockMode: Bool
    /// The App Review demo account (server-flagged, any build): demo terminals
    /// and pages on its demo Mac, no live link (`AppStore.loadReviewDemo`).
    let reviewDemo: Bool
    /// The team an email invite is being written for (live mode).
    var invitingTeam: Team? { didSet { updateTerminalsCovered() } }
    /// The Mac's folder trust question for a start it refused, up as an alert
    /// (ShellModel+FolderTrust.swift). One dropped or replaced unanswered is Not Now.
    var folderTrust: PendingFolderTrust? {
        didSet {
            if let oldValue, oldValue !== folderTrust { oldValue.answer(.notNow) }
            updateTerminalsCovered()
        }
    }
    /// Questions waiting for the one up to be answered.
    @ObservationIgnored var folderTrustQueue: [PendingFolderTrust] = []
    /// Bumped when the question up moves on to its next step (a home folder's Use Home Folder, then
    /// its trust question), so its window shows that step in a fresh alert.
    var folderTrustStep = 0
    var isFetchingInvite = false
    var shareURL: ShareItem? { didSet { updateTerminalsCovered() } }
    /// A machine invite's sheet is up (RootView's `.sheet(item: $machineInvite)`).
    var machineInviteShown = false { didSet { updateTerminalsCovered() } }
    /// Connected Devices for the terminal on screen (its title menu).
    var connectedDevices: ConnectedDevicesItem?
    var cloudChats: CloudChatsPresentation? {
        didSet {
            // No Cloud on the iPhone for now (CloudGate): no route presents the Cloud sheet.
            if cloudChats != nil, !CloudGate.enabled { cloudChats = nil }
            if cloudChats == nil { cloudMacID = nil }
            updateTerminalsCovered()
        }
    }
    var cloudMacID: String? { didSet { updateShownMacs() } }

    /// A sheet or alert of the shell over every page gives the terminals' sizes back to their
    /// Macs (PROTOCOL.md, "Terminal size claims"). Connected Devices is the one sheet that keeps
    /// it: it shows this terminal's sizes, and the phone's own claim is one of them.
    private func updateTerminalsCovered() {
        terminalTabs.shellCovered = shareURL != nil || invitingTeam != nil || editingTeam != nil
            || cloudChats != nil || machineInviteShown || folderTrust != nil
    }

    struct CloudChatsPresentation: Identifiable {
        let id = UUID()
        let attention: CloudChatAttention?
    }
    /// Debug-driven scroll target for the Settings list.
    var settingsScrollTarget: String?
    /// Where the user was, kept across launches (design/terminal P10).
    @ObservationIgnored let lastOpen: LastOpenMemory
    /// A launch restore still waiting for its workspace to be listed.
    @ObservationIgnored private var pendingRestore: LastOpenLocation?
    /// One launch restore per model.
    @ObservationIgnored private var restoreAttempted = false
    /// A restored workspace whose Mac was not online yet: linked once it is (R1-0).
    @ObservationIgnored private var restoreLinkMac: String?

    struct ShareItem: Identifiable {
        let id = UUID()
        let url: URL
    }

    /// One terminal's Connected Devices sheet.
    struct ConnectedDevicesItem: Identifiable {
        let id = UUID()
        let live: TerminalSizingLive
        let macID: String
        let surface: Int
    }

    init(store: AppStore, auth: CmuxMobileAuthModel, settings: SettingsStore, sidebar: SidebarModel, lastOpen: LastOpenMemory = .standard,
         feedEnabled: Bool = FeedGate.isEnabled()) {
        self.feedEnabled = feedEnabled
        self.lastOpen = lastOpen
        self.store = store
        tabBadges = TabBadges(store: store)
        self.auth = auth
        // New Message names this account and its team by the Cloud's own ids, derived from the project.
        ChiefSources.shared.stackProjectID = auth.stackProjectID
        self.settings = settings
        self.sidebar = sidebar
        terminalTabs.accountUserIDProvider = { [weak auth] in auth?.user?.id }
        // Browser cards' pictures are kept on disk per account.
        StreamedBrowserDirectory.shared.cards.accountID = { [weak auth] in auth?.user?.id }
        // Card previews only from a Mac whose `version` says it stops a preview's host itself.
        StreamedBrowserDirectory.shared.cards.macTakesPreviews = { [store] macID in
            macID.flatMap { store.macCapabilities[$0] }?.contains(BrowserCardPictures.previewCapability) ?? false
        }
        // Mock content only in DEBUG mock mode (mock auth); a live account
        // never falls back to it.
        // The review demo (a DEBUG test forces it on the mock account too) has its own content.
        let mockMode = TerminalSessionChoice.mockCompiledIn && auth.isMock && !auth.isReviewDemo
        self.mockMode = mockMode
        reviewDemo = auth.isReviewDemo
        #if DEBUG
        // `-cmux-mobile-mock-create-delay <seconds>` holds mock creations open, so
        // the list's pending row can be seen (verify/record-wsdesign.sh).
        let delay = UserDefaults.standard.double(forKey: "cmux-mobile-mock-create-delay")
        let mock = delay > 0 ? MockWorkspaceCreationBackend(latency: .seconds(delay)) : MockWorkspaceCreationBackend()
        // `-cmux-mobile-mock-tab-fail <words>`: the next new tab is refused (a new tab's Try Again).
        mock.failNextTab = UserDefaults.standard.string(forKey: "cmux-mobile-mock-tab-fail")
        mockCreation = mock
        // `CMUX_MOBILE_DEMO_MAC_CATALOG` (a real Mac's `_acpmux/harnesses` and `_acpmux/models`):
        // mock chats and pickers offer that Mac's agents and models (MockMacCatalog).
        if mockMode, let catalog = MockMacCatalog.catalog() { MockMacCatalog.install(catalog, on: mock) }
        // `CMUX_MOBILE_MOCK_FORK_FAIL=<words>`: the next Fork Conversation is refused in those words.
        // The environment, not a launch argument: the arguments' defaults domain parses a value as
        // a property list, so an apostrophe in a refusal arrived as "cant\ copy\ it" (2026-12-05).
        // The same words refuse a message that switches the chat to another agent.
        mock.failNextFork = ProcessInfo.processInfo.environment["CMUX_MOBILE_MOCK_FORK_FAIL"]
        // Mock mode, as the live coordinator does: a chat of a workspace still being created is
        // starting; once made, it is rebuilt as a new session, which then gets the task.
        if mockMode {
            mock.onSwitched = { [weak store] tab, start, workspace in
                store?.updateTab(tab.id, in: workspace.id) { $0.harness = start.harness }
            }
            let base = AgentSessionDirectory.shared.makeSource
            AgentSessionDirectory.shared.makeSource = { [weak store] summary in
                if let store, store.pendingWorkspaceIDs.contains(where: { store.workspace(id: $0)?.tabStubs.contains { $0.id == summary.id } == true }) {
                    return StartingAgentSource(summary: summary)
                }
                return base(summary)
            }
            mock.onCreated = { workspace in
                for tab in workspace.tabs where tab.isAgent {
                    AgentSessionDirectory.shared.invalidate(id: tab.id, macID: workspace.macID)
                }
            }
        }
        // Mock mode keeps Toggle Terminal and Chat's pairings and faces in the file a signed-in
        // account keeps, under the mock account, so a relaunch reads them as a live one does.
        if mockMode {
            mock.keeping = AccountKeptTerminalChats(kept: AgentTranscriptCache.standard.terminalChats,
                                                    account: auth.user?.id ?? "mock")
        }
        // Mock mode: a New Task's task goes to its workspace's mock chat, as the Mac's agent gets it.
        if mockMode { mock.onTaskSent = { [weak store] task, workspace in
            guard let store, let ws = store.workspace(id: workspace.id) ?? Optional(workspace),
                  let tab = ws.tabs.first(where: \.isAgent) else { return }
            let mac = store.teams.flatMap(\.macs).first { $0.id == ws.macID }?.name ?? "Mac"
            let chat = AgentSessionDirectory.shared.store(workspace: ws, tab: tab, macName: mac)
            let attachments = task.images.map { AgentAttachment(kind: .image, name: "Photo.jpg", data: $0.data) }
                + task.files.map { AgentAttachment(kind: .file, name: $0.name, data: $0.data) }
            chat.send(prompt: task.prompt, attachments: attachments)
        } }
        // `-cmux-mobile-mock-trust-pending`: the Mac's acpmux has no folder trusted yet, so an agent
        // chat's start asks the folder trust question (FolderTrustUITests).
        if CommandLine.arguments.contains("-cmux-mobile-mock-trust-pending") { mock.refusesUntrustedFolders = true }
        // `-cmux-mobile-mock-trust-home`: and every agent start goes to the Mac's home folder, which
        // asks to start there first.
        if CommandLine.arguments.contains("-cmux-mobile-mock-trust-home") { mock.startsInHomeFolder = true }
        // `-cmux-mobile-task-catalog empty|failed|slow`: New Task's agent list states, for its captures.
        if let mode = UserDefaults.standard.string(forKey: "cmux-mobile-task-catalog").flatMap(MockWorkspaceCreationBackend.CatalogMode.init) {
            mock.catalogMode = mode
        }
        // `-cmux-mobile-no-agents`: the Mac starts no agents from the phone (New Task is not offered).
        if CommandLine.arguments.contains("-cmux-mobile-no-agents") { mock.offersAgents = false }
        // `-cmux-mobile-agent-chats`: the Mac also starts agent chats in its folders, as a live
        // Mac does (New Workspace's New Agent Chat ▸, for its captures).
        if CommandLine.arguments.contains("-cmux-mobile-agent-chats") { mock.offersAgentChats = true }
        // `-cmux-mobile-refuse-next-create`: the next workspace the phone makes is refused in the
        // live Mac's words for a chat folder it has no workspace in (New Workspace's error capture).
        if CommandLine.arguments.contains("-cmux-mobile-refuse-next-create") {
            mock.failNext = "Agent chats start in a folder that's open on the Mac. Open a workspace there first (New Workspace › Open Folder…), then start the chat."
            mock.failNextForPerson = true
        }
        // Mock mode: each Mac says what it says about its folders in `version` (Settings > Folders on
        // Macs reads it), as `-cmux-mobile-folders-off|older` set the mock Macs' side (MockMacFolders.swift).
        if mockMode {
            let folders: Set<String> = switch mock.folderHost.support {
            case .serves: [MacFolderSupport.capability, MacFolderSupport.switchCapability]
            case .switchedOff: [MacFolderSupport.switchCapability]
            case .older: []
            }
            for mac in AppStore.mock().teams.flatMap(\.macs) { store.macCapabilities[mac.id, default: []].formUnion(folders) }
        }
        // `-cmux-mobile-lose-next-create`: the next workspace's link drops before the Mac answers
        // and doesn't come back in time, as a live keyed create ends (its toast offers Retry);
        // `-cmux-mobile-busy-next-create`: the Mac was busy; `-cmux-mobile-unreachable-next-create`:
        // no link to the Mac came in the creation's wait.
        if CommandLine.arguments.contains("-cmux-mobile-lose-next-create") { mock.failNextKind = .lostConnection }
        if CommandLine.arguments.contains("-cmux-mobile-busy-next-create") { mock.failNextKind = .macBusy }
        if CommandLine.arguments.contains("-cmux-mobile-unreachable-next-create") { mock.failNextKind = .notConnected }
        // `-cmux-mobile-task-delivery not-sent|uncertain|refused`: the next task doesn't reach its agent.
        switch UserDefaults.standard.string(forKey: "cmux-mobile-task-delivery") {
        case "not-sent": mock.taskFailure = .notSent("Not connected to the Mac")
        case "uncertain": mock.taskFailure = .uncertain("The connection dropped")
        case "refused": mock.taskFailure = .refused("The prompt is too large for this agent")
        default: break
        }
        // `-cmux-mobile-mock-second-mac`: the team's other Mac is online too (New Task's Mac picker).
        if CommandLine.arguments.contains("-cmux-mobile-mock-second-mac") {
            store.teams = store.teams.map { team in
                var team = team
                team.macs = team.macs.map { mac in var mac = mac; if mac.id == "mbp" { mac.isOnline = true }; return mac }
                return team
            }
        }
        // `-cmux-mobile-mock-one-mac`: the team has the one online Mac (the composer's device picker).
        if CommandLine.arguments.contains("-cmux-mobile-mock-one-mac") {
            store.teams = store.teams.map { team in
                var team = team
                team.macs = team.macs.filter { $0.id != "mbp" }
                return team
            }
        }
        // `-cmux-mobile-mock-macs-offline YES`: every Mac of every team is offline (Workspaces'
        // "Your Macs are offline"); `-cmux-mobile-mock-no-workspaces YES`: no row is kept, so the
        // list has nothing to show (WorkspacesOfflineOnceUITests).
        if UserDefaults.standard.bool(forKey: "cmux-mobile-mock-macs-offline") {
            store.teams = store.teams.map { team in
                var team = team
                team.macs = team.macs.map { mac in var mac = mac; mac.isOnline = false; return mac }
                return team
            }
        }
        if UserDefaults.standard.bool(forKey: "cmux-mobile-mock-no-workspaces") { store.workspaces = [] }
        // `CMUX_MOBILE_MOCK_EMPTY_GROUPS=1` (with `CMUX_MOBILE_MOCK_GROUPS=1`): the mock Mac Studio also
        // lists two groups no workspace is in, one open and one folded (EmptyGroupFoldUITests).
        let environment = ProcessInfo.processInfo.environment
        if environment["CMUX_MOBILE_MOCK_GROUPS"] == "1", environment["CMUX_MOBILE_MOCK_EMPTY_GROUPS"] == "1" {
            mock.listedGroups = AppStore.mockListedGroups
        }
        offlineCreation = mockMode ? mock : UnavailableWorkspaceCreationBackend()
        #else
        offlineCreation = UnavailableWorkspaceCreationBackend()
        #endif
        // New Task's drafts: on disk for a signed-in account, in memory on sample data.
        #if DEBUG
        // `CMUX_MOBILE_TASK_DRAFTS_ON_DISK=N`: N saved drafts in a folder (the drafts list's
        // captures and memory checks with thousands of drafts; at most a window of them in memory).
        // `CMUX_MOBILE_MOCK_TASK_DRAFTS=NAME`: sample data's drafts on disk too, in a folder of their
        // own (a UI test relaunches the app while a task waits on its folder trust question).
        let draftEnvironment = ProcessInfo.processInfo.environment
        let sampleDrafts: URL? = draftEnvironment["CMUX_MOBILE_TASK_DRAFTS_ON_DISK"].flatMap(Int.init)
            .flatMap { $0 > 0 ? TaskDraftStore.sampleFolder(drafts: $0) : nil }
        let mockDrafts: URL? = draftEnvironment["CMUX_MOBILE_MOCK_TASK_DRAFTS"].flatMap { Self.taskDraftsFolder(account: "mock-\($0)") }
        let accountDrafts: URL? = mockMode ? nil : Self.taskDraftsFolder(account: auth.user?.id)
        let draftsFolder = sampleDrafts ?? mockDrafts ?? accountDrafts
        #else
        let draftsFolder = mockMode ? nil : Self.taskDraftsFolder(account: auth.user?.id)
        #endif
        creator = WorkspaceCreator(store: store, backend: offlineCreation, taskDrafts: TaskDraftStore(directory: draftsFolder))
        #if DEBUG
        // `-cmux-mobile-mock-picked-mac-drops SECONDS`: the Mac picked in the composer goes to sleep
        // that long after the pick (DevicePickerUITests).
        if mockMode, let seconds = UserDefaults.standard.string(forKey: "cmux-mobile-mock-picked-mac-drops").flatMap(Double.init) {
            // task-owner: one mock launch's own drop.
            Task { @MainActor [creator, store] in
                _ = await ObservationWait({ creator.taskDraft.macPicked }, budget: .seconds(120)).value
                guard let picked = creator.taskDraft.macID else { return }
                try? await Task.sleep(for: .seconds(seconds))
                store.teams = store.teams.map { team in
                    var team = team
                    team.macs = team.macs.map { mac in
                        var mac = mac
                        if mac.id == picked { mac.isOnline = false; mac.offlineReason = .sleep }
                        return mac
                    }
                    return team
                }
            }
        }
        #endif
        // A new chat's folder chip lists what the inline composer's does (recent folders, Browse Folders…).
        creator.installChatFolderChoices()
        #if DEBUG
        // `-cmux-mobile-folders-open` (with `-cmux-mobile-folders-choice`, `-cmux-mobile-folders-autoanswer`):
        // Browse Folders… on the mock Mac Studio by itself, for the captures and the What's New clip.
        if mockMode { MacFolderDemo.startIfRequested(creator.folders) }
        #endif
        terminalTabs.mockDataEnabled = mockMode || reviewDemo
        terminalTabs.reviewDemo = reviewDemo
        terminalTabs.macName = { [weak store] workspace in
            store?.teams.flatMap(\.macs).first { $0.id == workspace.macID }?.name
        }
        // Voice mode on a terminal while an agent runs in it (it replaced the dictation
        // mic): the agent's Feed events are read aloud; the user's words are typed in.
        terminalTabs.voiceSourceProvider = { [weak store, weak terminalTabs] tab, workspace, _ in
            let workspaceID = workspace.id, tabID = tab.id
            return TerminalVoiceSource(
                macID: workspace.macID, workspaceID: workspaceID, tabID: tabID, feed: .shared,
                currentTab: { store?.workspace(id: workspaceID)?.tabs.first { $0.id == tabID } },
                currentModel: { terminalTabs?.model(forTabID: tabID) })
        }
        #if DEBUG
        // `CMUX_MOBILE_TASK_DRAFT_IMAGES=N`: New Task opens with N photos attached (its captures;
        // the system photo picker runs out of the app's process).
        if let count = ProcessInfo.processInfo.environment["CMUX_MOBILE_TASK_DRAFT_IMAGES"].flatMap(Int.init), count > 0 {
            creator.taskDraft.images = (0..<min(count, TaskDraft.imageLimit)).map { Self.demoTaskImage($0) }
        }
        // `CMUX_MOBILE_TASK_DRAFT_FILES=N`: New Task opens with N files attached (the system file
        // picker runs outside the app's process).
        if let count = ProcessInfo.processInfo.environment["CMUX_MOBILE_TASK_DRAFT_FILES"].flatMap(Int.init), count > 0 {
            let names = ["design-spec.pdf", "screen-recording.mov", "crash-log.txt", "schema.sql", "metrics.csv", "assets.zip", "build.log"]
            creator.taskDraft.files = names.prefix(min(count, TaskDraft.fileLimit)).map { TaskFile(name: $0, data: Data("sample \($0)".utf8)) }
        }
        // `CMUX_MOBILE_TASK_DRAFTS=N`: N saved New Task drafts (Drafts' captures).
        if let count = ProcessInfo.processInfo.environment["CMUX_MOBILE_TASK_DRAFTS"].flatMap(Int.init), count > 0 {
            let samples: [(String, [TaskAgentPick], String, Int)] = [
                ("Add a dark mode toggle to settings", [TaskAgentPick(harness: "claude", name: "Claude Code")], "~/Development/cmux", 0),
                ("Match this design", [TaskAgentPick(harness: "claude", name: "Claude Code"),
                                       TaskAgentPick(harness: "codex", name: "Codex")], "~/Development/web", 2),
                ("Profile the list scroll and fix any hitch over 8 ms", [], "~/Development/cmux/cmux-next-ios", 0),
                ("", [], "~/fleet", 1),
            ]
            for (index, sample) in samples.prefix(count).enumerated() {
                let draft = TaskDraft(prompt: sample.0, images: (0..<sample.3).map { Self.demoTaskImage(index + $0) }, picks: sample.1,
                                      macID: "mac-studio", directory: sample.2, name: sample.0.isEmpty ? "fleet cleanup" : "")
                creator.taskDrafts.save(draft, now: Date().addingTimeInterval(Double(-600 * (index + 1))))
            }
        }
        #endif
        creator.onFailure = { [weak self] placeholder, message in
            self?.workspaceCreationFailed(placeholder, message: message)
        }
        creator.askTrust = { [weak self] ask in
            await self?.askFolderTrust(ask) ?? .notAsked
        }
        creator.onTaskNotDelivered = { [weak self] workspace, task, failure in
            self?.taskNotDelivered(workspace, task: task, failure: failure)
        }
        creator.onManageFailure = { [weak self] _, what, message in
            self?.toast = CmuxMobileToast(symbol: ToastSymbol.warning, text: what)
            theme.haptics.error()
            shellLog.error("\(what, privacy: .public): \(message, privacy: .public)")
        }
        // The compose button's + takes its tap with no Mac to make a workspace on, and says why.
        creator.onNewWorkspaceUnavailable = { [weak self] reason in
            self?.toast = CmuxMobileToast(symbol: ToastSymbol.warning, text: reason)
            theme.haptics.error()
        }
        creator.onGroupFailure = { [weak self] _, what, message in
            self?.toast = CmuxMobileToast(symbol: ToastSymbol.warning, text: what)
            theme.haptics.error()
            shellLog.error("\(what, privacy: .public): \(message, privacy: .public)")
        }
    }

    /// Where New Task keeps an account's saved drafts (Application Support, one folder per
    /// account, so another account signed in on this phone never sees them). Nil with no account.
    static func taskDraftsFolder(account: String?) -> URL? {
        guard let account, !account.isEmpty, account.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else {
            return nil
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("cmux-mobile/task-drafts/\(account)", isDirectory: true)
    }

    #if DEBUG
    /// A screenshot-like picture for New Task's captures: a colored gradient with bars.
    static func demoTaskImage(_ index: Int) -> TaskImage {
        let colors: [(UIColor, UIColor)] = [(.systemBlue, .systemTeal), (.systemOrange, .systemPink), (.systemGreen, .systemMint),
                                            (.systemPurple, .systemIndigo), (.systemRed, .systemYellow), (.systemGray, .systemBrown)]
        let (top, bottom) = colors[index % colors.count]
        // width-allow: a bitmap's pixel size (a fake screenshot attachment), never a layout frame
        let size = CGSize(width: 390, height: 844)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let data = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.8) { context in
            let cg = context.cgContext
            let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [top.cgColor, bottom.cgColor] as CFArray, locations: [0, 1])
            if let gradient { cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: size.height), options: []) }
            UIColor.white.withAlphaComponent(0.85).setFill()
            for row in 0..<8 {
                cg.fill(CGRect(x: 32, y: 120 + CGFloat(row) * 64, width: CGFloat(200 + (row * 37 + index * 23) % 130), height: 22))
            }
        }
        return TaskImage(id: "demo-\(index)", data: data)
    }
    #endif

    /// New Task started (the floating button on Workspaces or Feed): one workspace opens at once
    /// on Workspaces; several stay in the list, each row spinning until its Mac answers.
    func startedTask(_ made: [Workspace]) {
        guard made.count == 1, let workspace = made.first else { return }
        show(workspace: workspace)
    }

    /// Shows `workspace` in place of the one on screen (the Chats list's Open in New Workspace).
    /// A page on screen is replaced in place and built again (`route(toWorkspace:)`).
    func show(workspace: Workspace) {
        route(toWorkspace: workspace)
    }

    /// New Agent Chat from Shortcuts, Siri or Spotlight (``AgentChatLauncher``): as the
    /// Workspaces menu's New Agent Chat, a workspace whose only tab is the Mac's default agent,
    /// in the most recent folder on the Mac new workspaces go to, opened with its composer up and
    /// `prompt` in it (sent when the person taps Send, as the Mac's quick composer's text is).
    func startAgentChat(prompt: String?) {
        tab = .workspaces
        // task-owner: one wait for a Mac and its agents (after a cold launch the account's Macs and
        // their links come a moment later), then the start
        Task { @MainActor [weak self] in
            // After a cold launch the live session, the account's Macs and their links come a moment
            // later: Observation wakes this when they do.
            if self?.creator.targetMac == nil {
                _ = await ObservationWait({ [weak self] in self?.live != nil && self?.creator.targetMac != nil }, budget: .seconds(20)).value
            }
            guard let self else { return }
            guard let mac = self.creator.targetMac else {
                self.toast = CmuxMobileToast(symbol: "desktopcomputer", text: "Connect a Mac to start an agent chat")
                return
            }
            if let live = self.live, !self.creator.options(on: mac.id).agents.contains("") {
                _ = await live.agentsReady(on: mac.id)
            }
            self.createAgentChat(on: mac, prompt: prompt)
        }
    }

    private func createAgentChat(on mac: MacDevice, prompt: String?) {
        guard creator.options(on: mac.id).agents.contains(""),
              let workspace = creator.create(start: .agent(""), directory: creator.recentDirectories(on: mac.id).first, macID: mac.id) else {
            toast = CmuxMobileToast(symbol: ToastSymbol.warning, text: "\(mac.name) can't start an agent chat from here")
            return
        }
        AgentSessionDirectory.shared.newChatDraft = prompt.map {
            AgentSessionDirectory.NewChatDraft(workspaceID: workspace.id, text: $0, expiresAt: Date().addingTimeInterval(120))
        }
        show(workspace: workspace)
    }

    /// A terminal agent's Feed event: its workspace on Workspaces, at that
    /// terminal tab (as a tap on the workspace row with that tab does).
    func openTerminal(_ item: FeedItem) {
        guard let workspace = store.workspace(id: item.workspaceID) else {
            toast = CmuxMobileToast(symbol: ToastSymbol.warning, text: "That workspace is no longer open")
            return
        }
        store.markSeen(workspace.id)
        // Its page already up selects the tab in place (ShellModel+NotificationRoute.swift).
        showWorkspacePage(workspace, tabID: item.tabID)
        if let live, store.teams.flatMap(\.macs).contains(where: { $0.id == workspace.macID && $0.isOnline }) {
            live.select(macID: workspace.macID)
        }
    }

    /// ``attach(live:)`` when `live` is not the coordinator this shell already has: each new
    /// ShellView (the kept model outlives it) hands its coordinator over on appearing, and the
    /// same one is never wired twice.
    func follow(live: LiveCoordinator?) {
        guard self.live !== live else { return }
        attach(live: live)
    }

    /// Points terminal tabs and new workspaces at `live`, or back at the
    /// offline fallbacks when it is nil (the mocks only in DEBUG mock mode). RootView creates the coordinator when the account
    /// resolves, which can be after this shell was built (a restored session,
    /// a DEBUG auto sign-in), so this runs on every change, not once.
    func attach(live: LiveCoordinator?) {
        if self.live !== live, self.live != nil { terminalTabs.reset() }
        self.live = live
        deviceDirectory = live.map(LiveDeviceDirectory.init(live:))
        #if DEBUG
        if live == nil, mockMode { deviceDirectory = MockDeviceDirectory(store: store) }
        #endif
        live?.onMacRemoved = { [weak self] macID in self?.macRemoved(macID) }
        #if DEBUG
        // Mock mode shows Screen Sharing's entries too (its hub can't be reached there).
        screenSharingSignedIn = live != nil || mockMode
        #else
        screenSharingSignedIn = live != nil
        #endif
        refreshScreenSharing()
        updateShownMacs()
        if let live {
            // Tab ids repeat across Macs: every call names the tab's Mac, and
            // its session uses that Mac's link only.
            terminalTabs.reconnect = { [weak live] macID in live?.retry(macID: macID) }
            // A chat's connection toast takes the same Retry (AgentChatStore.reconnect).
            AgentSessionDirectory.shared.reconnect = { [weak live] macID in live?.retry(macID: macID) }
            terminalTabs.sessionProvider = { [weak live] tab, macID in
                live?.terminalSession(tabID: tab.id, programName: tab.title, macID: macID)
            }
            terminalTabs.previewSessionProvider = { [weak live] tab, macID in
                live?.terminalSession(tabID: tab.id, programName: tab.title, macID: macID, preview: true)
            }
            terminalTabs.showConnectedDevices = { [weak self] session, macID in
                self?.connectedDevices = ConnectedDevicesItem(live: session.sizing, macID: macID, surface: session.surface)
            }
            terminalTabs.hasLiveSession = { [weak live] id, macID in live?.hasLiveSession(tabID: id, macID: macID) ?? false }
            terminalTabs.workspaceLookup = { [weak store] id in store?.workspace(id: id) }
            terminalTabs.macLinkUp = { [weak store] macID in store?.macConnection[macID].map { $0 == .connected } ?? true }
            terminalTabs.artifactSourceProvider = { [weak live] tab, macID in live?.terminalArtifactSource(tabID: tab.id, macID: macID) }
            terminalTabs.uploaderProvider = { [weak live] tab, macID in live?.terminalUploader(tabID: tab.id, macID: macID) }
            terminalTabs.screenTextProvider = { [weak live] tab, macID in await live?.terminalScreenText(tabID: tab.id, macID: macID) }
            // Grid cards and the close prompt's programs follow the Mac's output, not a timer.
            live.onTerminalOutput = { [weak terminalTabs] tab, macID in terminalTabs?.macOutput(tabID: tab, macID: macID) }
            // Each change goes to its workspace's Mac over that Mac's own link.
            let backend = MultiMacWorkspaceBackend(coordinator: live)
            creator.backend = backend
            FeedRouting.shared.clearAllNotifications = { [weak live, weak backend] in
                // The Feed holds every linked Mac's terminal events: each clears its own.
                let macs = (live?.linkedMacIDs ?? []).filter { backend?.canClearNotifications(on: $0) == true }
                guard let backend, !macs.isEmpty else { throw WorkspaceCreationError("Not connected to a Mac") }
                for macID in macs { try await backend.clearAllNotifications(on: macID) }
            }
            FeedRouting.shared.markAllNotificationsRead = { [weak live, weak backend] in
                // Each linked Mac reads its own unread tabs, as its Mark All Notifications as Read; a
                // Mac reconnecting takes them too, and reads them once it is back.
                let macs = (live?.linkedMacIDs ?? []).filter { backend?.canMarkAllNotificationsRead(on: $0) == true }
                guard let backend, !macs.isEmpty else { return 0 }
                var read = 0
                for macID in macs { read += try await backend.markAllNotificationsRead(on: macID) }
                return read
            }
            // A Feed reply to a terminal agent goes to its own Mac's link, into that terminal.
            FeedRouting.shared.replyToTerminal = { [weak live] item, text in
                guard let feed = live?.terminalFeed(macID: item.macID) else { return "Not connected to that Mac." }
                return await feed.reply(itemID: item.id, text: text)
            }
            StreamedBrowserDirectory.shared.opener = { [weak live] in await live?.browserLink() }
            StreamedBrowserDirectory.shared.macOpener = { [weak live] macID in await live?.browserLink(macID: macID) }
            // Chief info's Computer card reads the connected Mac's Cloud directory.
            ChiefComputer.shared.source = live
            creator.onTabResolved = { from, to in StreamedBrowserDirectory.shared.rename(tab: from, to: to) }
            // Browser tabs opened on this iPhone follow the Macs' tab lists.
            StreamedBrowserDirectory.shared.tabsRetained = { NativeBrowserTabs.shared.retain(tabs: $0) }
            StreamedBrowserDirectory.shared.tabRenamed = { NativeBrowserTabs.shared.rename(tab: $0, to: $1) }
            // Browser tabs open on the phone or stream (Settings → Browser → Open New Pages),
            // and an HTML file on the Mac reads over its link to show here.
            StreamedBrowserDirectory.shared.browserTabsListed = { NativeBrowserTabs.shared.listed(macID: $0, browserTabs: $1, resources: $2) }
            NativeBrowserTabs.shared.macFiles = LinkMacFileReader(macName: { [store] macID in
                await MainActor.run {
                    store.teams.lazy.flatMap(\.macs).first { $0.id == macID }?.name ?? String(localized: "the Mac")
                }
            }, link: { macID in await StreamedBrowserDirectory.shared.fileLink(macID: macID) })
            // Their `localhost:<port>` pages, forwarded to the Mac when it serves `localhost`.
            NativeBrowserTabs.shared.forwarder = StreamedBrowserDirectory.shared.localhost
            // Nil until the Mac's `version` answers on this launch's link.
            NativeBrowserTabs.shared.macForwardsLocalhost = { [store] macID in
                macID.flatMap { store.macCapabilities[$0] }.map { $0.contains(NativeBrowserTabs.forwardCapability) }
            }
            // A tab Automatic put on the phone whose page can't load here shows its Mac's page.
            NativeBrowserTabs.shared.mirrorAvailable = { _ in StreamedBrowserDirectory.shared.isLive }
            // A Mac's sign-in for a page that opens here (`site-data`), asked only after the person
            // allowed it (the page's alert, or Always Allow for that Mac in Settings → Browser).
            NativeBrowserTabs.shared.siteData = { macID, tab, url, trigger in
                await StreamedBrowserDirectory.shared.siteData(macID: macID, tab: tab, url: url, trigger: trigger.rawValue)
            }
            NativeBrowserTabs.shared.macHandsSiteData = { [store] macID in
                macID.flatMap { store.macCapabilities[$0] }?.contains(NativeBrowserTabs.siteDataCapability) ?? false
            }
            NativeBrowserTabs.shared.macHasSiteDataSwitch = { [store] macID in
                macID.flatMap { store.macCapabilities[$0] }?.contains(NativeBrowserTabs.siteDataSwitchCapability) ?? false
            }
            NativeBrowserTabs.shared.macName = { [store] macID in
                store.teams.lazy.flatMap(\.macs).first { $0.id == macID }?.name ?? String(localized: "the Mac")
            }
        } else {
            StreamedBrowserDirectory.shared.opener = nil
            StreamedBrowserDirectory.shared.macOpener = nil
            StreamedBrowserDirectory.shared.browserTabsListed = nil
            NativeBrowserTabs.shared.macFiles = nil
            NativeBrowserTabs.shared.siteData = nil
            NativeBrowserTabs.shared.macHandsSiteData = { _ in false }
            NativeBrowserTabs.shared.macHasSiteDataSwitch = { _ in false }
            ChiefComputer.shared.source = nil
            FeedRouting.shared.clearAllNotifications = nil
            FeedRouting.shared.markAllNotificationsRead = nil
            FeedRouting.shared.replyToTerminal = nil
            terminalTabs.reconnect = nil
            AgentSessionDirectory.shared.reconnect = nil
            terminalTabs.sessionProvider = nil
            terminalTabs.previewSessionProvider = nil
            terminalTabs.showConnectedDevices = nil
            terminalTabs.hasLiveSession = nil
            terminalTabs.macLinkUp = nil
            terminalTabs.artifactSourceProvider = nil
            terminalTabs.uploaderProvider = nil
            terminalTabs.screenTextProvider = nil
            creator.backend = offlineCreation
            #if DEBUG
            // `-cmux-mobile-mock-mac-terminals answers|silent` (mock mode): terminals attach to an
            // in-process Mac through the live attach path, so a UI test sees New Tab's takeover
            // attach and Retry start an attach (MockMacTerminals, cmux#74169).
            if mockMode, let link = UserDefaults.standard.string(forKey: "cmux-mobile-mock-mac-terminals").flatMap(MockMacTerminals.Link.init) {
                let mac = mockMacTerminals ?? MockMacTerminals(link: link)
                mockMacTerminals = mac
                terminalTabs.sessionProvider = { tab, _ in mac.session(tabID: tab.id, programName: tab.title) }
                terminalTabs.hasLiveSession = { _, _ in true }
            }
            #endif
        }
    }

    /// Tells the coordinator which Macs' data is on screen: one workspace's
    /// Mac inside it, every Mac on the Workspaces list and the Feed, none on
    /// Chief and Settings (their links close after `MacLinkPolicy.idleAfter`).
    func updateShownMacs() {
        if cloudChats != nil {
            // The Cloud sheet may be opened while Workspaces or the Feed has
            // links to other Macs. Keep the full directory shown while the
            // sheet is up; narrowing this to the selected Cloud Mac makes the
            // link policy evict the other Macs from its bounded set.
            live?.showing(macIDs: nil)
            return
        }
        guard let live else { return }
        switch tab {
        case .workspaces:
            if let shown = workspacesPath.last {
                live.showing(macIDs: [shown.macID])
            } else {
                live.showing(macIDs: nil)
            }
        case .feed, .search:
            live.showing(macIDs: nil)
        case .chief, .settings, .teams:
            live.showing(macIDs: [])
        }
    }

    /// A Mac left the account: a workspace page of it (and anything pushed
    /// on top) closes, back to the list.
    func macRemoved(_ macID: String) {
        if let index = workspacesPath.firstIndex(where: { $0.macID == macID }) {
            workspacesPath.removeSubrange(index...)
        }
        // Its pages' web data on this iPhone (the sign-ins it handed over) and its choice go with it.
        // task-owner: one removal per removed Mac; nothing waits on it
        Task { await MacSignIns.shared.forget(macID: macID) }
        // Its Folders on Macs choice too: a Mac paired again asks again.
        MacFolderAccess.shared.forget(macID: macID)
    }

    /// Opens a tapped notification: Chief's reply on the Chief tab, an agent's event in
    /// its chat. Returns false while the tab is not known yet (the Mac's tree
    /// has not arrived), so the shell tries again when it does.
    @discardableResult
    func open(_ route: NotificationRoute) -> Bool {
        openRoute(route) // ShellModel+NotificationRoute.swift
    }

    /// Whether the route's chat is on screen now (its notification shows no banner).
    func isShowing(_ route: NotificationRoute) -> Bool {
        // Chief lives on the Chief tab: its conversation on screen there shows the message itself.
        if route.kind == "chief" {
            guard UIApplication.shared.applicationState == .active, tab == .chief, let id = route.conversationID else { return false }
            return ChiefSession.conversationOnScreen == id
        }
        guard UIApplication.shared.applicationState == .active, tab == .feed, let shown = feedPath.last,
              let destination = live?.destination(sessionID: route.sessionID, workspaceID: route.workspaceID, tabID: route.tabID, macID: route.mac) else { return false }
        return destination == shown
    }

    /// The Mac refused a new workspace: its row is already gone; leave its
    /// screen if it is open, and say so.
    private func workspaceCreationFailed(_ placeholder: Workspace, message: String) {
        if let index = workspacesPath.firstIndex(where: { $0.id == placeholder.id }) {
            workspacesPath.removeSubrange(index...)
        }
        let mac = store.teams.flatMap(\.macs).first { $0.id == placeholder.macID }?.name ?? "the Mac"
        // Why, in plain words (WorkspaceCreationNotice), and Retry when a second try can work
        // and can't make a second workspace.
        let notice = creator.failureNotice(placeholder.id, macName: mac)
            ?? WorkspaceCreationNotice(title: WorkspaceCreationNotice.failedTitle(mac: mac))
        // retry-prompt-ok: the create already sent itself again for up to a minute; a Retry makes a workspace and
        // starts a chat on the Mac, which the person may no longer want, so it is theirs to choose.
        let retry = notice.offersRetry ? CmuxMobileToast.Action(String(localized: "Retry")) { [weak self] in
            self?.retryWorkspaceCreation(placeholder.id)
        } : nil
        toast = CmuxMobileToast(symbol: ToastSymbol.warning, text: notice.title, detail: notice.detail, action: retry)
        theme.haptics.error()
        shellLog.error("new workspace on \(mac, privacy: .public) refused: \(message, privacy: .public)")
    }

    /// Retry from a failed new workspace's toast: the same creation again (its keys too, so the
    /// Mac answers with the workspace a first try made), its row back and opened.
    private func retryWorkspaceCreation(_ placeholderID: String) {
        guard let placeholder = creator.retry(placeholderID) else {
            toast = CmuxMobileToast(symbol: ToastSymbol.warning, text: WorkspaceCreationNotice.retryUnavailable)
            return
        }
        show(workspace: placeholder)
    }

    /// New Task's workspace stands but its task didn't get to the agent. Never sent: the task,
    /// photos included, waits in that chat's composer. Maybe sent or refused: the toast says
    /// so, and nothing is put back that could run it twice.
    private func taskNotDelivered(_ workspace: Workspace, task: AgentTask, failure: TaskDeliveryFailure) {
        let agent = workspace.tabs.first(where: \.isAgent)?.agentName ?? "The agent"
        let text: String
        switch failure {
        case .notSent:
            // Into that chat's composer, photos too, as a prompt that couldn't be sent comes back.
            if let tab = workspace.tabs.first(where: \.isAgent) {
                let mac = store.teams.flatMap(\.macs).first { $0.id == workspace.macID }?.name ?? "Mac"
                let chat = AgentSessionDirectory.shared.store(workspace: workspace, tab: tab, macName: mac)
                let attachments = task.images.map { AgentAttachment(id: $0.id, kind: .image, name: "Photo.jpg", data: $0.data) }
                    + task.files.map { AgentAttachment(id: $0.id, kind: .file, name: $0.name, data: $0.data) }
                chat.returnedDraft = AgentChatStore.ReturnedDraft(text: task.prompt, attachments: attachments, promptID: nil)
            }
            text = "Your task didn't reach \(agent). It's in the chat, ready to send."
        case .uncertain:
            text = "The connection dropped while sending your task. Open \(workspace.title) to check that \(agent) got it."
        case .refused(let reason):
            // The agent's answer to the task (its turn may have run): said as its words, not a refusal.
            text = "\(agent) reported a problem with your task: \(reason)"
        }
        toast = CmuxMobileToast(symbol: ToastSymbol.warning, text: text)
        theme.haptics.error()
        shellLog.error("task not delivered to \(workspace.id, privacy: .public): \(failure.reason, privacy: .public)")
    }

    // MARK: Last location (design/terminal P10)

    /// Where the user is now: the root tab, and on Workspaces the open
    /// workspace and its tab on screen.
    var lastOpenLocation: LastOpenLocation {
        guard tab == .workspaces, let shown = workspacesPath.last else { return LastOpenLocation(rootTab: tab.rawValue) }
        let id = store.resolvedWorkspaceID(shown.id)
        return LastOpenLocation(rootTab: tab.rawValue, workspaceID: id, macID: shown.macID, tabID: store.lastTabByWorkspace[id])
    }

    /// At launch: go back to the saved workspace and tab, now or once its
    /// Mac lists it (`continueRestore`).
    func beginRestore() {
        guard !restoreAttempted else { return }
        restoreAttempted = true
        guard pendingRestore == nil, let saved = lastOpen.load() else { return }
        pendingRestore = saved
        continueRestore()
    }

    /// A link opened: the launch restore is dropped.
    func cancelRestore() {
        restoreAttempted = true
        pendingRestore = nil
    }

    /// The workspaces (or a Mac's data phase) changed while a restore waits.
    func continueRestore() {
        if let macID = restoreLinkMac, let live,
           store.teams.flatMap(\.macs).contains(where: { $0.id == macID && $0.isOnline }) {
            restoreLinkMac = nil
            live.select(macID: macID)
        }
        guard let saved = pendingRestore else { return }
        let decision = LastOpenRestore.decide(saved: saved, workspaces: store.activeWorkspaces) { [store] in store.macDataPhase($0) }
        switch decision {
        case .nothing:
            pendingRestore = nil
        case .wait:
            if tab != .workspaces { tab = .workspaces }
        case .showList:
            pendingRestore = nil
            tab = .workspaces
        case .open(let workspaceID, let tabID):
            pendingRestore = nil
            guard let workspace = store.workspace(id: workspaceID) else { return }
            // The saved tab, never the Needs-you jump to a waiting agent
            // (that is for a user's tap, `WorkspacesList.openWorkspace`).
            if let tabID { store.requestOpen(tabID: tabID, in: workspaceID) }
            route(toWorkspace: workspace)
            // Its tabs come from its Mac: link it, as a tap on the row does.
            if let live, store.teams.flatMap(\.macs).contains(where: { $0.id == workspace.macID && $0.isOnline }) {
                live.select(macID: workspace.macID)
            } else {
                // Not online yet at launch: link it as soon as it is.
                restoreLinkMac = workspace.macID
            }
            shellLog.info("restored workspace \(workspaceID, privacy: .public) tab \(tabID ?? "-", privacy: .public)")
        }
    }

    /// The location changed: remember it. A move by the user while a
    /// restore waits cancels the restore; the restore's own switch to the
    /// Workspaces list does not overwrite the saved workspace.
    func locationChanged(_ location: LastOpenLocation) {
        if pendingRestore != nil {
            if location == LastOpenLocation(rootTab: LastOpenLocation.workspacesTab) { return }
            pendingRestore = nil
        }
        // The user left the restored workspace: no late link for it.
        if let macID = restoreLinkMac, location.macID != macID { restoreLinkMac = nil }
        lastOpen.save(location)
    }

    #if DEBUG
    /// A DEBUG demo, rig or launch that drives the Feed (`-CmuxMobileDemo chat-feed`, the list
    /// stress rig's Feed screen) shows it for this process, as the `features.feed` switch does.
    func showFeedForDemo() {
        feedEnabled = true
        tab = .feed
    }
    #endif

    /// How many screens are pushed on `tab`'s stack. A workspace open beside the list (`split`)
    /// is not pushed.
    private func depth(of tab: RootTab, split: Bool) -> Int {
        switch tab {
        case .chief: chiefPath.count
        case .workspaces: split ? 0 : workspacesPath.count
        case .feed: feedPath.count
        case .settings: Self.settingsDepth(settingsPath, split: split)
        // Never selected (``openWorkspacesSearch()``); Teams has no stack.
        case .teams, .search: 0
        }
    }

    /// Whether the root tab bar shows while `tab` is selected: the only place
    /// that decides it (`ShellTabs` applies it to each tab). A screen pushed on
    /// Chief, Workspaces or the Feed (a workspace and its pages, a chat, a
    /// conversation) owns the bottom edge (SPEC 3.1), so the bar hides while
    /// that stack is not at its root; Settings pages keep it.
    ///
    /// Pushed screens never hide it themselves: SwiftUI applied a pushed
    /// screen's `.toolbar(.hidden, for: .tabBar)` only when it was pushed on
    /// the tab already on screen, so a workspace opened from another tab in
    /// one update (a link, a notification, the Feed, the launch restore)
    /// showed over the bar, and a screen that hid it in some branches only
    /// (a conversation still loading) showed it in the others.
    ///
    /// `layout` is the layout the Workspaces tab picks its container from (`WorkspacesScreen`),
    /// read in the same update, so the container and the bar change together. ``workspacesSplit``
    /// follows the layout an update later.
    ///
    /// A finger on the bar keeps it (``tabBarPressed``) until it lifts and the bar settles.
    func showsTabBar(on tab: RootTab, layout: CmuxMobileLayoutClass) -> Bool {
        tabBarPressed || tab == .settings || depth(of: tab, split: layout == .wide) == 0
    }

    /// A finger is down on the root tab bar, or lifted under ``TabBarHold/settleTime`` ago
    /// (``TabBarHold/holds``), so the bar stays. iOS 26 draws a pressed tab item larger,
    /// and hiding the bar under the press left the selected item drawn 1.16x its size, clipped by
    /// its pill, once the bar came back, until another tab was picked (Aziz, 2026-12-06:
    /// Workspaces, after a page opened while his finger was on the bar).
    var tabBarPressed = false

    /// A workspace page in the phone layout's stack came on screen (UIKit's appearance,
    /// ``StackPageAppearance``): once it is the top page, the stack has settled after a fold.
    func workspacesStackShowed(_ id: String) {
        if workspacesPath.last?.id == id { workspacesStackSettling = nil }
    }

    /// The phone layout's stack writes its path here: a back tap or swipe, or the back button's
    /// menu. The app's own opens and closes set ``workspacesPath`` directly.
    ///
    /// On iPhone Duo's fold the stack takes over from the split view with the open workspace in
    /// its path, inside the window's turn. In 28 of 32 dumped folds SwiftUI pushed the page and
    /// UIKit showed it 0.18 to 0.47 s later. In the other 4 it never pushed the page, and wrote an
    /// empty path 0.2 to 0.5 s after the fold, so the fold ended on the list. The person can only
    /// go back from a page on screen, so until the page shows (at most
    /// ``workspacesStackSettleTime``) a write that drops it is refused, and the stack is handed
    /// the path again. On an iPhone the container never changes, so nothing is ever refused.
    func workspacesStackWrote(_ path: [Workspace]) {
        if path.count < workspacesPath.count, let until = workspacesStackSettling, ContinuousClock.now < until {
            shellLog.info("the Workspaces stack dropped the open page before showing it after a fold; kept")
            workspacesStackSync += 1
            return
        }
        workspacesStackSettling = nil
        workspacesPath = path
    }

    /// The drawer pan only opens from a tab root (stack depth 1), Chief's conversation included: there
    /// a rightward drag on a message still replies to it and a leftward one shows the send times, as
    /// in Messages, and a swipe from the left edge or from empty space opens Teams (``TeamDrawerSwipe``).
    private func updateInteractiveOpen() {
        sidebar.allowsInteractiveOpen = depth(of: tab, split: workspacesSplit) == 0
    }

    /// A team switch (a tap or a follow): screens that show the old team's Macs close (an
    /// open workspace and a chat opened from the Feed); Chief and Settings stay.
    func closeTeamScreens() {
        workspacesPath.removeAll()
        feedPath.removeAll()
    }

    /// Row tap: selection haptic, highlight moves, drawer closes, content
    /// crossfades to the new team (SPEC 3.3 "Team switch").
    func switchTeam(to id: String) {
        guard id != store.activeTeamID else {
            sidebar.close()
            return
        }
        theme.haptics.selection()
        sidebar.crossfadeContent()
        withAnimation(theme.motion.snap.animation.unlessReduceMotion) {
            store.selectTeam(id)
        }
        closeTeamScreens()
        sidebar.close()
        live?.activeTeamChanged(byUser: true)
        guard !id.hasPrefix("personal-") else { return }
        Task { await auth.selectTeam(id) }
    }

    /// The banner over Workspaces: no network first, then the live link (SPEC 7.4).
    var banner: ConnectionBannerState? {
        #if DEBUG
        // Layout captures only: `-cmux-mobile-banner-demo pairing|pairing-reset|reconnecting|signed-out`.
        switch Self.bannerDemo {
        case "connected"?: return .connected
        case "reconnecting"?: return .reconnecting(to: "Mac Studio")
        case "offline"?: return .connectionFailed
        // The focused Mac is offline: the moon "Offline · Retry" pill.
        case "mac-offline"?: return .macOffline("Mac Studio")
        case "pairing"?: return .waitingForPairing(on: "Mac Studio")
        case "pairing-reset"?: return .waitingForPairingAfterNewKeys(on: "Mac Studio")
        case "signed-out"?: return .signedOut
        default: break
        }
        #endif
        if store.isOffline { return .offline }
        var pairing = live?.pairingState
        #if DEBUG
        if let demoPairing { pairing = demoPairing }
        #endif
        return Self.pairingBanner(pairing, identity: live?.focusedMacID) ?? live?.banner
    }

    /// The banner a pairing state says, or nil (idle, paired: the link's own banner shows).
    /// Pairing (verify/phone-approvals.md): "Approve this iPhone" only while the Mac asks its person
    /// about this phone (``LinkPairing/asksPerson(_:)``); a Mac that only holds the phone while it
    /// decides by itself says nothing here.
    nonisolated static func pairingBanner(_ state: LinkPairing.State?, identity: String?) -> ConnectionBannerState? {
        switch state {
        case .waiting(let mac)?: .waitingForPairing(on: mac, identity: identity)
        case .waitingAfterNewKeys(let mac)?: .waitingForPairingAfterNewKeys(on: mac, identity: identity)
        case .denied(let mac)?: .failed("\(mac) did not allow this \(CmuxMobileDevice.name)", identity: identity)
        case .failed(let reason)?: .failed("Pairing failed: \(reason)", identity: identity)
        // Held: the Mac decides by itself; the link's own loading state shows.
        case .idle?, .held?, .paired?, nil: nil
        }
    }

    #if DEBUG
    static var bannerDemo: String? { UserDefaults.standard.string(forKey: "cmux-mobile-banner-demo") }
    /// DEBUG scenes only (`-cmux-mobile-demo pairing-*`): the pairing state a rehearsed `auth` left,
    /// in place of the live link's.
    var demoPairing: LinkPairing.State?
    #endif

    /// The banner has a button: live mode, or the DEBUG signed-out demo (its Sign in
    /// signs out of the mock account, as a revoked session does, so the flow can be recorded).
    var bannerHasAction: Bool {
        #if DEBUG
        if Self.bannerDemo == "signed-out" || Self.bannerDemo == "mac-offline" { return true }
        #endif
        return live != nil
    }

    /// The banner's one button: "Sign in" when the account's session was
    /// revoked (sign-out here, which keeps this phone's keys and the Macs that
    /// allowed it, and opens sign-in), else "Retry".
    func bannerAction() {
        if banner == .signedOut {
            Task { await auth.signOut() }
            return
        }
        live?.retryConnection()
    }

    /// Saves a team's color and emoji (and `PUT /prefs` when live).
    func saveAppearance(_ appearance: TeamAppearance, for team: Team) {
        guard let live else {
            store.setAppearance(appearance, for: team.id)
            return
        }
        Task {
            do {
                try await live.saveAppearance(appearance, teamID: team.id)
            } catch {
                toast = CmuxMobileToast(symbol: ToastSymbol.warning, text: "Saved on this \(CmuxMobileDevice.name) only")
            }
        }
    }

    /// Live mode: `POST /v1/teams/:id/invites {email}` (Stack emails the invitation).
    func sendInvite(email: String, to team: Team) {
        let address = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let live, !address.isEmpty else { return }
        isFetchingInvite = true
        Task {
            defer { isFetchingInvite = false }
            do {
                try await live.invite(email: address, teamID: team.id)
                toast = CmuxMobileToast(symbol: "envelope", text: "Invitation sent to \(address)")
                theme.haptics.success()
            } catch {
                toast = CmuxMobileToast(symbol: ToastSymbol.warning, text: "Couldn't send the invitation")
                theme.haptics.error()
            }
        }
    }

    /// Call Chief from anywhere: the live call to `chief` (nil: the default
    /// Chief), or Settings → Chief Calls when this account has no OpenAI API key yet.
    func callChief(_ chief: ChiefSession? = nil) {
        // No calls for v1 (UnfinishedFeature.chiefCalls): no call, no microphone prompt, no Settings page.
        guard UnfinishedFeature.chiefCalls.isEnabled() else { return }
        guard !ChiefLiveCall.shared.start(chief: chief) else { return }
        openChiefCallSettings()
    }

    /// Mention in Chief… on a workspace or a tab (the Mac's `home.messageAbout`): the Chief of the
    /// workspace's Mac opens with the link to it in its message box and the keyboard up, as the
    /// Mac's Home message box gets the link chip. Chief runs on the Mac the person picked, so that
    /// Mac is picked first. No sheet (I37, Aziz 2026-12-03: the Message Chief sheet goes).
    func messageChief(about subject: ChiefMessageAbout) {
        if let live, live.canLink(macID: subject.macID), live.focusedMacID != subject.macID || live.chiefHomeID != subject.macID {
            live.select(macID: subject.macID)
        }
        openChiefComposer(with: subject.mention)
    }

    /// Message Chief (an App Intent, the Mac's Message the Chief from Any App): the Chief of the
    /// Mac this phone shows opens with `text` in its message box, ready to send. Nothing is
    /// sent until the person sends it there.
    func messageChief(text: String) {
        openChiefComposer(with: text)
    }

    /// The main Chief's conversation (the Chief tab's root), its message box holding `text` with
    /// the keyboard up: in the field now when that screen is up, else as it shows
    /// (``ChiefSession/openComposer(with:)``). Whatever was pushed over it goes.
    private func openChiefComposer(with text: String) {
        ChiefSources.shared.primary.openComposer(with: text)
        navigate([.tab(.chief), .chief(NavigationPath())])
    }

    func openChiefCallSettings() {
        navigate([.tab(.settings), .settings([.chiefCalls])])
    }

    func invite(to team: Team) {
        if live != nil {
            if team.id.hasPrefix("personal-") {
                toast = CmuxMobileToast(symbol: "person.2", text: "Create a team to invite people")
            } else {
                invitingTeam = team
            }
            return
        }
        guard !isFetchingInvite else { return }
        isFetchingInvite = true
        Task {
            defer { isFetchingInvite = false }
            do {
                let url = try await auth.inviteLink(teamID: team.id)
                shareURL = ShareItem(url: url)
            } catch CmuxMobileAuthModel.InviteError.serviceUnavailable {
                toast = CmuxMobileToast(symbol: ToastSymbol.warning, text: "Invite links need the cmux service")
            } catch {
                toast = CmuxMobileToast(symbol: ToastSymbol.warning, text: "Couldn't create an invite link")
                theme.haptics.error()
            }
        }
    }

    func createTeam(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Task {
            do {
                let team = try await auth.createTeam(named: trimmed)
                var teams = store.teams.map { AppStore.AccountTeam(id: $0.id, name: $0.name) }
                if !teams.contains(where: { $0.id == team.id }) { teams.append(team) }
                if let live {
                    live.applyAccountTeams(teams.filter { !$0.id.hasPrefix("personal-") }, selectedID: team.id)
                } else {
                    store.applyAccountTeams(teams, selectedID: store.activeTeamID)
                }
                theme.haptics.success()
                switchTeam(to: team.id)
            } catch ServiceTeamCreation.Failure.unavailable {
                toast = CmuxMobileToast(symbol: ToastSymbol.warning, text: "Your account can't create teams")
                theme.haptics.error()
            } catch ServiceTeamCreation.Failure.invalidName {
                toast = CmuxMobileToast(symbol: ToastSymbol.warning, text: "Team names are 1 to 120 characters")
                theme.haptics.error()
            } catch {
                toast = CmuxMobileToast(symbol: ToastSymbol.warning, text: "Couldn't create the team")
                theme.haptics.error()
            }
        }
    }

    func joinTeam(inviteLink: String) {
        Task {
            do {
                try await auth.joinTeam(inviteLink: inviteLink)
                toast = CmuxMobileToast(symbol: "checkmark", text: "Joined the team")
                theme.haptics.success()
            } catch {
                toast = CmuxMobileToast(symbol: ToastSymbol.warning, text: "That invite link didn't work")
                theme.haptics.error()
            }
        }
    }
}

/// `UIActivityViewController` for invite links.
struct ShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
extension ShellModel {
    /// Builds or ends the Screen Sharing service for the sign-in state and the feature's gate
    /// (``UnfinishedFeature/screenSharing``, hidden for v1): with the gate off there is no service,
    /// so no Settings row, + entry, sheet or tab draws and nothing reaches the device hub. Called on
    /// every sign-in change and when the DEV switch flips (`ShellView`).
    func refreshScreenSharing(enabled: Bool = UnfinishedFeature.screenSharing.isEnabled()) {
        attachScreenSharing(signedIn: screenSharingSignedIn && enabled)
    }

    /// Signed in: one Screen Sharing service for the account (it opens the
    /// device hub when its page first shows). Signed out: it ends and forgets the hub.
    func attachScreenSharing(signedIn: Bool) {
        guard signedIn else {
            screenSharing?.stop()
            screenSharing = nil
            ScreenSharingService.current = nil
            return
        }
        guard screenSharing == nil else { return }
        let environment = ProcessInfo.processInfo.environment
        #if DEBUG
        let isDebug = true
        // A tag stack's backend brings its own device hub (CloudBackendOverride.deviceHub).
        let stackHub = CloudBackendOverride.resolve(environment: environment, defaults: .standard)?.deviceHub
        #else
        let isDebug = false
        let stackHub: URL? = nil
        #endif
        let auth = auth
        // The build's cloud data space, as every other cloud client of this build sends it: a tagged Debug build is a
        // device of its tag's space on the hub; one with no usable tag makes no hub calls.
        let space = auth.buildSpace
        let hubSpace: DeviceHubBuildSpace = if space.refusal != nil { .unusable } else if let dev = space.space { .dev(dev.headerValue) } else { .nightly }
        let configuration = ScreenSharingService.Configuration(
            baseURL: ScreenSharingService.hubURL(isDebug: isDebug, environment: environment, stackHub: stackHub),
            bundleIdentifier: Bundle.main.bundleIdentifier ?? "dev.cmux.mobile",
            deviceName: DeviceInstanceName(device: UIDevice.current.name, bundle: .main).value,
            tokens: DeviceHubAccountToken { try await auth.accessToken() },
            accountID: auth.user?.id,
            buildSpace: hubSpace
        )
        let service = ScreenSharingService(configuration: configuration)
        #if DEBUG
        if let demo = ScreenSharingService.demoMode() { service.useDemo(demo) }
        #endif
        screenSharing = service
        ScreenSharingService.current = service
    }
}
#endif
