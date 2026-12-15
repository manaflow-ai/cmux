#if os(iOS)
import CmuxDeviceHub
import CmuxMobileAgentChat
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

/// Root tabs. Exactly four; there is no Search tab.
enum RootTab: String, Hashable, CaseIterable {
    case home, workspaces, feed, settings
}

/// Shell-level state and actions shared by the tabs and the sidebar.
@MainActor
@Observable
final class ShellModel {
    let store: AppStore
    let auth: CmuxMobileAuthModel
    let settings: SettingsStore
    @ObservationIgnored let terminalTabs = GhosttyTerminalTabContent()
    /// The Mac filter Workspaces and Home share (remembered per team).
    @ObservationIgnored let macFilter = MacFilter()
    let sidebar: SidebarModel
    /// New workspaces: the linked Mac's daemon once live data starts; before
    /// that nothing can be created (the mock only in DEBUG mock mode).
    let creator: WorkspaceCreator
    #if DEBUG
    /// The mock backend (DEBUG demos make it refuse once).
    let mockCreation: MockWorkspaceCreationBackend
    #endif
    /// The backend with no live data.
    private let offlineCreation: any WorkspaceCreationBackend

    var tab: RootTab = .home {
        didSet {
            updateInteractiveOpen()
            updateShownMacs()
        }
    }
    var homePath = NavigationPath() {
        didSet {
            holdRootTransition(.home, wasEmpty: oldValue.isEmpty, isEmpty: homePath.isEmpty)
            updateInteractiveOpen()
        }
    }
    /// Typed: a workspace page must not nest a SwiftUI NavigationStack (the
    /// terminal tab hosts its own page), or SwiftUI traps with
    /// `comparisonTypeMismatch` when the nested stack joins this path.
    var workspacesPath: [Workspace] = [] {
        didSet {
            holdRootTransition(.workspaces, wasEmpty: oldValue.isEmpty, isEmpty: workspacesPath.isEmpty)
            if let workspace = workspacesPath.last {
                let id = store.resolvedWorkspaceID(workspace.id)
                lastWorkspace.save(id)
                if lastWorkspaceID != id { lastWorkspaceID = id }
            }
            updateInteractiveOpen()
            updateShownMacs()
        }
    }
    /// The Workspaces list shows a Mac's panel (its recovery, or every Mac offline).
    var workspacesMacPanelShown = false
    var feedPath: [AgentChatDestination] = [] {
        didSet {
            holdRootTransition(.feed, wasEmpty: oldValue.isEmpty, isEmpty: feedPath.isEmpty)
            updateInteractiveOpen()
        }
    }
    var settingsPath: [SettingsRoute] = [] {
        didSet {
            holdRootTransition(.settings, wasEmpty: oldValue.isEmpty, isEmpty: settingsPath.isEmpty)
            updateInteractiveOpen()
        }
    }
    /// Tabs whose navigation stack is mid-transition (a swipe back, held or let go, or Back).
    /// SwiftUI empties a path as a swipe back starts, so a tab's root chrome drawn outside its
    /// stack (the tab bar, New Task) waits for the page to finish leaving instead of showing
    /// over it (Leo, 2026-11-25: "tons of bullshit overlap ... esp near composer bar").
    var stackMoving: Set<RootTab> = []
    /// Taps on the selected tab at its root, per tab: each one asks that tab's list to scroll to
    /// its top (`TabRetapScroll`; the Feed takes its own).
    private(set) var topRequests: [RootTab: Int] = [:]
    /// Every tap on the selected tab (the selection haptic's trigger, as a tab change is).
    private(set) var tabRetaps = 0

    var toast: CmuxMobileToast?
    var editingTeam: Team?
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
    /// The Macs that install a pull request's cmux Dev on this phone (Settings → Developer).
    var tryPullRequestService: (any TryPullRequestService)? { live }
    /// Screen Sharing with the account's Macs while signed in (Settings → Screen Sharing).
    private(set) var screenSharing: ScreenSharingService?
    /// DEBUG mock mode (Settings → Developer → Mock): sample content only.
    let mockMode: Bool
    /// The App Review demo account (server-flagged, any build): demo terminals
    /// and pages on its demo Mac, no live link (`AppStore.loadReviewDemo`).
    let reviewDemo: Bool
    /// Send Message… on a workspace or a tab: the message to the Chief being written.
    var messagingChief: ChiefMessageAbout?
    /// Message Chief (an App Intent, the Mac's Message the Chief from Any App): its draft.
    var messagingChiefText: ChiefTextDraft?
    /// That message is on its way (the sheet's Send waits, disabled).
    var sendingToChief = false
    /// The team an email invite is being written for (live mode).
    var invitingTeam: Team?
    /// The email invite alert's address: kept until the invitation is sent, so a refusal or a
    /// dropped connection never loses what was typed.
    var inviteEmailDraft = ""
    /// The team `inviteEmailDraft` was typed for: inviting to another team starts empty.
    private var inviteEmailDraftTeamID: String?
    /// The pasted invite link (Join with invite link): kept until the join succeeds.
    var inviteLinkDraft = ""
    var isFetchingInvite = false
    var shareURL: ShareItem?
    /// Connected Devices for the terminal on screen (its title menu).
    var connectedDevices: ConnectedDevicesItem?
    var cloudChats: CloudChatsPresentation? {
        didSet { if cloudChats == nil { cloudMacID = nil } }
    }
    var cloudMacID: String? { didSet { updateShownMacs() } }

    struct CloudChatsPresentation: Identifiable {
        let id = UUID()
        let attention: CloudChatAttention?
        /// A New Task on a Cloud machine: its chat starts with this first message.
        var task: CloudChatTask? = nil
    }
    /// A Mac screen link being opened: Screen Sharing as a sheet, that device's share asked for.
    var macScreenLink: MacScreenLinkPresentation?
    /// The ``macScreenLink`` Screen Sharing already opened: the sheet's page appears again when
    /// the viewer's full-screen cover closes, and that must not ask the Mac again.
    @ObservationIgnored var macScreenLinkOpened: UUID?

    struct MacScreenLinkPresentation: Identifiable {
        let id = UUID()
        let link: CmuxLink.MacScreenLink
    }
    /// Debug-driven scroll target for the Settings list.
    var settingsScrollTarget: String?
    /// Where the user was, kept across launches (design/terminal P10).
    @ObservationIgnored let lastOpen: LastOpenMemory
    /// The workspace last visited, kept when the user backs out to the list.
    @ObservationIgnored let lastWorkspace: LastWorkspaceMemory
    /// The same id, observed: the list's mark follows it the moment a visit saves it.
    private(set) var lastWorkspaceID: String?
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

    init(store: AppStore, auth: CmuxMobileAuthModel, settings: SettingsStore, sidebar: SidebarModel,
         lastOpen: LastOpenMemory = .standard, lastWorkspace: LastWorkspaceMemory = .standard) {
        self.lastOpen = lastOpen
        self.lastWorkspace = lastWorkspace
        self.lastWorkspaceID = lastWorkspace.load()
        self.store = store
        self.auth = auth
        // New Message names this account and its team by the Cloud's own ids, derived from the project.
        ChiefSources.shared.stackProjectID = auth.stackProjectID
        self.settings = settings
        self.sidebar = sidebar
        terminalTabs.accountUserIDProvider = { [weak auth] in auth?.user?.id }
        // Every tab card's last-known picture is this account's alone.
        TabCardSnapshots.shared.accountID = { [weak auth] in auth?.user?.id }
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
        mockCreation = mock
        // Mock mode, as the live coordinator does: a chat of a workspace still being created is
        // starting; once made, it is rebuilt as a new session, which then gets the task.
        if mockMode {
            let base = AgentSessionDirectory.shared.makeSource
            AgentSessionDirectory.shared.makeSource = { [weak store] summary in
                if let store, store.pendingWorkspaceIDs.contains(where: { store.workspace(id: $0)?.tabs.contains { $0.id == summary.id } == true }) {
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
        // `-cmux-mobile-refuse-next-tab`: the next tab request is refused like the live report's
        // (the Mac's cwd policy), for the new-tab captures.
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
        // `-cmux-mobile-refuse-next-create`: the next workspace the Mac makes is refused (New Task's draft comes back).
        if CommandLine.arguments.contains("-cmux-mobile-refuse-next-create") {
            mock.failNext = "web is a new folder on this Mac. Open cmux on the Mac and trust web, then start the task again."
            mock.failNextForPerson = true
        }
        if CommandLine.arguments.contains("-cmux-mobile-refuse-next-tab") {
            mock.failNext = "cwd is refused: a remote WebSocket connection may use only a known project or a configured webRoots folder"
        }
        offlineCreation = mockMode ? mock : UnavailableWorkspaceCreationBackend()
        #else
        offlineCreation = UnavailableWorkspaceCreationBackend()
        #endif
        // New Task's drafts: on disk for a signed-in account, in memory on sample data.
        creator = WorkspaceCreator(store: store, backend: offlineCreation,
                                   taskDrafts: TaskDraftStore(directory: mockMode ? nil : Self.taskDraftsFolder(account: auth.user?.id)))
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
            let names = ["design-spec.pdf", "crash-log.txt", "schema.sql", "notes.md", "trace.json", "build.log"]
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
        creator.onTaskNotDelivered = { [weak self] workspace, task, failure in
            self?.taskNotDelivered(workspace, task: task, failure: failure)
        }
        wireCloudTasks()
        creator.onManageFailure = { [weak self] _, what, message in
            self?.toast = CmuxMobileToast(symbol: "exclamationmark.circle", text: what)
            theme.haptics.error()
            shellLog.error("\(what, privacy: .public): \(message, privacy: .public)")
        }
        creator.onGroupFailure = { [weak self] _, what, message in
            self?.toast = CmuxMobileToast(symbol: "exclamationmark.circle", text: what)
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
    /// The destination keeps its screen state at the same place in the path, so the path is
    /// emptied first and the workspace pushed on the next turn, as `openTerminal` does.
    func show(workspace: Workspace) {
        tab = .workspaces
        workspacesPath = []
        Task { @MainActor [weak self] in self?.workspacesPath = [workspace] }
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
            toast = CmuxMobileToast(symbol: "exclamationmark.circle", text: "\(mac.name) can't start an agent chat from here")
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
            toast = CmuxMobileToast(symbol: "exclamationmark.circle", text: "That workspace is no longer open")
            return
        }
        store.requestOpen(tabID: item.tabID, in: workspace.id)
        store.markSeen(workspace.id)
        tab = .workspaces
        if workspacesPath.last?.id == workspace.id {
            // Its page is already up, on the tab it had: build it again on this tab.
            workspacesPath = []
            Task { @MainActor [weak self] in self?.workspacesPath = [workspace] }
        } else {
            workspacesPath = [workspace]
        }
        if let live, store.teams.flatMap(\.macs).contains(where: { $0.id == workspace.macID && $0.isOnline }) {
            live.select(macID: workspace.macID)
        }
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
        attachScreenSharing(signedIn: live != nil || mockMode)
        #else
        attachScreenSharing(signedIn: live != nil)
        #endif
        updateShownMacs()
        if let live {
            // Tab ids repeat across Macs: every call names the tab's Mac, and
            // its session uses that Mac's link only.
            terminalTabs.reconnect = { [weak live] macID in live?.retry(macID: macID) }
            terminalTabs.sessionProvider = { [weak live] tab, macID in
                live?.terminalSession(tabID: tab.id, programName: tab.title, macID: macID)
            }
            terminalTabs.showConnectedDevices = { [weak self] session, macID in
                self?.connectedDevices = ConnectedDevicesItem(live: session.sizing, macID: macID, surface: session.surface)
            }
            terminalTabs.hasLiveSession = { [weak live] id, macID in live?.hasLiveSession(tabID: id, macID: macID) ?? false }
            terminalTabs.workspaceLookup = { [weak store] id in store?.workspace(id: id) }
            terminalTabs.macLinkUp = { [weak store] macID in store?.macConnection[macID].map { $0 == .connected } ?? true }
            terminalTabs.linkStatus = { [weak store] macID in store?.macLinkStatus[macID] }
            terminalTabs.artifactSourceProvider = { [weak live] tab, macID in live?.terminalArtifactSource(tabID: tab.id, macID: macID) }
            terminalTabs.uploaderProvider = { [weak live] tab, macID in live?.terminalUploader(tabID: tab.id, macID: macID) }
            terminalTabs.attachmentSenderProvider = { [weak live] tab, macID in
                EngineAttachmentSender { [weak live] in live?.terminalAttachmentDestination(tabID: tab.id, macID: macID) }
            }
            terminalTabs.uploaderDirectoryProvider = { [weak live] tab, macID in live?.terminalDirectory(tabID: tab.id, macID: macID) }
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
            // New browser tabs open on the phone or stream (Settings → Browser → Open New Pages),
            // and an HTML file on the Mac reads over its link to show here.
            StreamedBrowserDirectory.shared.browserTabsListed = {
                NativeBrowserTabs.shared.listed(
                    macID: $0,
                    browserTabs: $1,
                    resources: $2
                )
            }
            NativeBrowserTabs.shared.readMacHTML = { [weak live] url, macID in
                guard let live else { throw CancellationError() }
                return try await live.macHTMLPage(url, macID: macID)
            }
            // Their `localhost:<port>` pages, forwarded to the Mac when it serves `localhost`.
            NativeBrowserTabs.shared.forwarder = StreamedBrowserDirectory.shared.localhost
            // An agent on the Mac drives a tab shown on this iPhone (`tab_…@phone`, RFD 0089).
            PhonePageChannel.answer = { method, params, macID in
                await NativeBrowserTabs.shared.answerPageVerb(method: method, params: params, macID: macID)
                    .mapError { PhonePageChannel.PageError(code: $0.code, message: $0.message) }
            }
            NativeBrowserTabs.shared.macForwardsLocalhost = { [store] macID in
                macID.flatMap { store.macCapabilities[$0] }?.contains(NativeBrowserTabs.forwardCapability) ?? false
            }
            NativeBrowserTabs.shared.machineOfTab = { [store] key in
                NativeBrowserTabs.machine(ofKey: key, in: store.workspaces)
            }
            NativeBrowserTabs.shared.macForwardsPrivateHost = { [store] macID in
                macID.flatMap { store.macCapabilities[$0] }?.contains(NativeBrowserTabs.privateHostForwardCapability) ?? false
            }
            NativeBrowserTabs.shared.macForwardsMachines = { [store] macID in
                macID.flatMap { store.macCapabilities[$0] }?.contains(NativeBrowserTabs.machineForwardCapability) ?? false
            }
            NativeBrowserTabs.shared.mirrorAvailable = { [weak store] macID in
                guard let macID else { return false }
                return store?.macConnection[macID] == .connected
            }
            // Open on iPhone's sign-in hand-off, when the Mac's person turned it on.
            NativeBrowserTabs.shared.siteData = { macID, tab, url, trigger in
                await StreamedBrowserDirectory.shared.siteData(
                    macID: macID,
                    tab: tab,
                    url: url,
                    trigger: trigger.rawValue
                )
            }
            NativeBrowserTabs.shared.macHandsSiteData = { [store] macID in
                macID.flatMap { store.macCapabilities[$0] }?.contains(NativeBrowserTabs.siteDataCapability) ?? false
            }
            NativeBrowserTabs.shared.macHasSiteDataSwitch = { [store] macID in
                macID.flatMap { store.macCapabilities[$0] }?.contains(NativeBrowserTabs.siteDataSwitchCapability) ?? false
            }
            NativeBrowserTabs.shared.macName = { [weak store] macID in
                store?.teams.flatMap(\.macs).first { $0.id == macID }?.name ?? String(localized: "the Mac")
            }
        } else {
            StreamedBrowserDirectory.shared.opener = nil
            StreamedBrowserDirectory.shared.macOpener = nil
            PhonePageChannel.answer = nil
            StreamedBrowserDirectory.shared.browserTabsListed = nil
            NativeBrowserTabs.shared.readMacHTML = nil
            NativeBrowserTabs.shared.machineOfTab = { _ in nil }
            NativeBrowserTabs.shared.macForwardsLocalhost = { _ in false }
            NativeBrowserTabs.shared.macForwardsPrivateHost = { _ in false }
            NativeBrowserTabs.shared.macForwardsMachines = { _ in false }
            NativeBrowserTabs.shared.mirrorAvailable = { _ in false }
            NativeBrowserTabs.shared.siteData = nil
            NativeBrowserTabs.shared.macHandsSiteData = { _ in false }
            NativeBrowserTabs.shared.macHasSiteDataSwitch = { _ in false }
            NativeBrowserTabs.shared.macName = { _ in String(localized: "the Mac") }
            ChiefComputer.shared.source = nil
            FeedRouting.shared.clearAllNotifications = nil
            FeedRouting.shared.markAllNotificationsRead = nil
            FeedRouting.shared.replyToTerminal = nil
            terminalTabs.reconnect = nil
            terminalTabs.sessionProvider = nil
            terminalTabs.showConnectedDevices = nil
            terminalTabs.hasLiveSession = nil
            terminalTabs.macLinkUp = nil
            terminalTabs.linkStatus = nil
            terminalTabs.artifactSourceProvider = nil
            terminalTabs.uploaderProvider = nil
            terminalTabs.attachmentSenderProvider = nil
            terminalTabs.uploaderDirectoryProvider = nil
            terminalTabs.screenTextProvider = nil
            creator.backend = offlineCreation
        }
    }

    /// Tells the coordinator which Macs' data is on screen: one workspace's
    /// Mac inside it, every Mac on the Workspaces list and the Feed, none on
    /// Home and Settings (their links close after `MacLinkPolicy.idleAfter`).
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
        case .feed:
            live.showing(macIDs: nil)
        case .home, .settings:
            live.showing(macIDs: [])
        }
    }

    /// A Mac left the account: a workspace page of it (and anything pushed
    /// on top) closes, back to the list.
    func macRemoved(_ macID: String) {
        if let index = workspacesPath.firstIndex(where: { $0.macID == macID }) {
            workspacesPath.removeSubrange(index...)
        }
    }

    /// Opens a tapped notification: Chief's reply on Home, an agent's event in
    /// its chat. Returns false while the tab is not known yet (the Mac's tree
    /// has not arrived), so the shell tries again when it does.
    @discardableResult
    func open(_ route: NotificationRoute) -> Bool {
        openRoute(route) // ShellModel+NotificationRoute.swift
    }

    /// Whether the route's chat is on screen now (its notification shows no banner).
    func isShowing(_ route: NotificationRoute) -> Bool {
        // Chief lives on Home: its conversation on screen there shows the message itself.
        if route.kind == "chief" {
            guard UIApplication.shared.applicationState == .active, tab == .home, let id = route.conversationID else { return false }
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
        let text = switch creator.refusedTaskPlace(placeholder.id) {
        case .composer: "Couldn't start the task on \(mac). It's back in New Task."
        case .drafts: "Couldn't start the task on \(mac). It's saved in Drafts."
        case .mayHaveStarted: "The task may have started on \(mac). Check its workspaces before starting it again."
        case nil: "Couldn't create a workspace on \(mac)"
        }
        toast = CmuxMobileToast(symbol: "exclamationmark.circle", text: text)
        theme.haptics.error()
        shellLog.error("new workspace on \(mac, privacy: .public) refused: \(message, privacy: .public)")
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
        toast = CmuxMobileToast(symbol: "exclamationmark.circle", text: text)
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
            tab = .workspaces
            workspacesPath = [workspace]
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
        // The Rust last place (`LastPlaceMemory`): the same move, with the reading place kept
        // for the tab it names.
        let tab = location.workspaceID.flatMap { store.workspace(id: $0) }?.tabs.first { $0.id == location.tabID }
        LastPlaceMemory.shared.noteLocation(workspaceID: location.workspaceID, tabID: location.tabID, isChat: tab?.kind == .agent)
    }

    /// Hold the root before SwiftUI renders an emptied path. UIKit may begin the pop later;
    /// the tab-bar enforcer releases this only when its transition or nonanimated pop settles.
    private func holdRootTransition(_ tab: RootTab, wasEmpty: Bool, isEmpty: Bool) {
        if !SwipeBackWholePage.legacy, !wasEmpty, isEmpty { stackMoving.insert(tab) }
    }

    /// How many screens are pushed on `tab`'s stack.
    func depth(of tab: RootTab) -> Int {
        switch tab {
        case .home: homePath.count
        case .workspaces: workspacesPath.count
        case .feed: feedPath.count
        case .settings: settingsPath.count
        }
    }

    /// Whether the root tab bar shows while `tab` is selected: the only place
    /// that decides it (`ShellTabs` applies it to each tab). A screen pushed on
    /// Home, Workspaces or the Feed (a workspace and its pages, a chat, a
    /// conversation) owns the bottom edge (SPEC 3.1), so the bar hides while
    /// that stack is not at its root; Settings pages keep it.
    ///
    /// Pushed screens never hide it themselves: SwiftUI applied a pushed
    /// screen's `.toolbar(.hidden, for: .tabBar)` only when it was pushed on
    /// the tab already on screen, so a workspace opened from another tab in
    /// one update (a link, a notification, the Feed, the launch restore)
    /// showed over the bar, and a screen that hid it in some branches only
    /// (a conversation still loading) showed it in the others.
    func showsTabBar(on tab: RootTab) -> Bool {
        tab == .settings || (depth(of: tab) == 0 && !stackMoving.contains(tab))
    }

    /// Whether a tab's root shows on its own: its stack empty and no page still leaving it.
    func atRoot(_ tab: RootTab) -> Bool {
        depth(of: tab) == 0 && !stackMoving.contains(tab)
    }

    /// A tap on the tab that is already selected (the iOS Mail pattern): a pushed screen pops
    /// back to the tab's root; at the root, the tab's list scrolls to its top.
    func retapped(_ tab: RootTab) {
        tabRetaps += 1
        guard depth(of: tab) > 0 else {
            topRequests[tab, default: 0] += 1
            return
        }
        switch tab {
        case .home: homePath = NavigationPath()
        case .workspaces: workspacesPath = []
        case .feed: feedPath = []
        case .settings: settingsPath = []
        }
    }

    /// The drawer pan only opens from a tab root (stack depth 1).
    private func updateInteractiveOpen() {
        sidebar.allowsInteractiveOpen = depth(of: tab) == 0
        // A path change pushes or pops (Back, a link, a tab re-tap): panes follow the
        // transition it starts, which no appearance callback reaches them for.
        NotificationCenter.default.post(name: PaneLayerNotes.navigationWillChange, object: nil)
    }

    /// A team switch (a tap or a follow): screens that show the old team's Macs close (an
    /// open workspace and a chat opened from the Feed); Home and Settings stay.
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
        case "pairing"?: return .waitingForPairing(on: "Mac Studio")
        case "pairing-reset"?: return .waitingForPairingAfterNewKeys(on: "Mac Studio")
        case "signed-out"?: return .signedOut
        default: break
        }
        #endif
        if store.isOffline { return .offline }
        // Pairing (verify/phone-approvals.md): the Mac asks the user the first time.
        switch live?.pairingState {
        case .waiting(let mac)?: return .waitingForPairing(on: mac, identity: live?.focusedMacID)
        case .waitingAfterNewKeys(let mac)?: return .waitingForPairingAfterNewKeys(on: mac, identity: live?.focusedMacID)
        case .denied(let mac)?: return .failed("\(mac) did not allow this iPhone", identity: live?.focusedMacID)
        case .failed(let reason)?: return .failed("Pairing failed: \(reason)", identity: live?.focusedMacID)
        default: return live?.banner
        }
    }

    #if DEBUG
    static var bannerDemo: String? { UserDefaults.standard.string(forKey: "cmux-mobile-banner-demo") }
    #endif

    /// The banner has a button: live mode, or the DEBUG signed-out demo (its Sign in
    /// signs out of the mock account, as a revoked session does, so the flow can be recorded).
    var bannerHasAction: Bool {
        #if DEBUG
        if Self.bannerDemo == "signed-out" { return true }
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
                toast = CmuxMobileToast(symbol: "exclamationmark.circle", text: "Saved on this iPhone only")
            }
        }
    }

    /// Live mode: `POST /v1/teams/:id/invites {email}` (Stack emails the invitation).
    func sendInvite(email: String, to team: Team) {
        let address = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let live, !address.isEmpty else { return }
        guard InviteEmail.isPlausible(address) else {
            toast = CmuxMobileToast(symbol: "exclamationmark.circle", text: InviteEmail.invalidMessage)
            theme.haptics.error()
            return
        }
        isFetchingInvite = true
        Task {
            defer { isFetchingInvite = false }
            do {
                try await live.invite(email: address, teamID: team.id)
                if inviteEmailDraft.trimmingCharacters(in: .whitespacesAndNewlines) == address { inviteEmailDraft = "" }
                toast = CmuxMobileToast(symbol: "envelope", text: "Invitation sent to \(address)")
                theme.haptics.success()
            } catch {
                toast = CmuxMobileToast(symbol: "exclamationmark.circle", text: Self.sendInviteFailureText(error))
                theme.haptics.error()
            }
        }
    }

    /// Call Chief from anywhere: the live call to `chief` (nil: the default
    /// Chief), or Settings → Chief Calls when this account has no OpenAI API key yet.
    func callChief(_ chief: ChiefSession? = nil) {
        guard !ChiefLiveCall.shared.start(chief: chief) else { return }
        openChiefCallSettings()
    }

    /// Sends Send Message…'s message to the Chief of the workspace's Mac (Chief follows the
    /// focused Mac, as a Chief notification moves it), then shows that conversation on Home.
    func sendToChief(_ text: String, about subject: ChiefMessageAbout) {
        sendToChief(text, macID: subject.macID)
    }

    /// Message Chief's Send: to the Chief of the Mac this phone shows (Chief follows it).
    func sendToChief(_ text: String) {
        guard live != nil else {
            ChiefSources.shared.mac.sendKeepingDraft(text: text)
            messagingChiefText = nil
            return
        }
        // No Mac shown yet: the sheet stays with the text, and says why.
        guard let mac = live?.focusedMacID else {
            toast = CmuxMobileToast(symbol: "exclamationmark.circle", text: "Choose a Mac first. Nothing was sent.")
            theme.haptics.error()
            return
        }
        sendToChief(text, macID: mac)
    }

    private func sendToChief(_ text: String, macID: String) {
        // One send at a time: Send waits while the phone switches to the subject's Mac.
        guard !sendingToChief else { return }
        guard let live else {
            ChiefSources.shared.mac.sendKeepingDraft(text: text)
            messagingChief = nil
            messagingChiefText = nil
            return
        }
        // task-owner: one send to the subject Mac's Chief, then Home shows it (or the toast says why not)
        sendingToChief = true
        Task { @MainActor [weak self] in
            let sent = await live.sendToChief(text, on: macID)
            guard let self else { return }
            self.sendingToChief = false
            guard sent else {
                let mac = self.macName(macID) ?? "the Mac"
                self.toast = CmuxMobileToast(symbol: "exclamationmark.circle", text: "Couldn't reach Chief on \(mac). Nothing was sent.")
                theme.haptics.error()
                return
            }
            self.messagingChief = nil
            self.messagingChiefText = nil
            self.tab = .home
            self.homePath = NavigationPath(chiefConversation: nil)
        }
    }

    func openChiefCallSettings() {
        tab = .settings
        settingsPath = [.chiefCalls]
    }

    func invite(to team: Team) {
        if live != nil {
            if team.id.hasPrefix("personal-") {
                toast = CmuxMobileToast(symbol: "person.2", text: "Create a team to invite people")
            } else {
                if inviteEmailDraftTeamID != team.id { inviteEmailDraft = "" }
                inviteEmailDraftTeamID = team.id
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
                toast = CmuxMobileToast(symbol: "link", text: "Invite links aren't available right now.")
            } catch {
                let text = TeamInviteFailure(error).message(fallback: "Couldn't create an invite link")
                toast = CmuxMobileToast(symbol: "exclamationmark.circle", text: text)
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
                theme.haptics.success()
                adopt(team)
            } catch ServiceTeamCreation.Failure.unavailable {
                toast = CmuxMobileToast(symbol: "exclamationmark.circle", text: "Your account can't create teams")
                theme.haptics.error()
            } catch ServiceTeamCreation.Failure.invalidName {
                toast = CmuxMobileToast(symbol: "exclamationmark.circle", text: "Team names are 1 to 120 characters")
                theme.haptics.error()
            } catch {
                toast = CmuxMobileToast(symbol: "exclamationmark.circle", text: "Couldn't create the team")
                theme.haptics.error()
            }
        }
    }

    /// A team this account just gained (created or joined): into the team list now, before
    /// the account's list publishes it, then shown.
    private func adopt(_ team: AppStore.AccountTeam) {
        var teams = store.teams.map { AppStore.AccountTeam(id: $0.id, name: $0.name) }
        if !teams.contains(where: { $0.id == team.id }) { teams.append(team) }
        if let live {
            live.applyAccountTeams(teams.filter { !$0.id.hasPrefix("personal-") }, selectedID: team.id)
        } else {
            store.applyAccountTeams(teams, selectedID: store.activeTeamID)
        }
        switchTeam(to: team.id)
    }

    /// Joins from a pasted invite link; the pasted text stays in ``inviteLinkDraft`` unless it worked.
    func joinTeam(inviteLink: String) {
        Task {
            do {
                let joined = try await auth.joinTeam(inviteLink: inviteLink)
                if inviteLinkDraft == inviteLink { inviteLinkDraft = "" }
                toast = CmuxMobileToast(symbol: "checkmark", text: Self.joinedText(joined))
                theme.haptics.success()
                if let joined { adopt(joined) }
            } catch {
                toast = CmuxMobileToast(symbol: "exclamationmark.circle", text: Self.joinFailureText(error))
                theme.haptics.error()
            }
        }
    }

    static func joinedText(_ team: AppStore.AccountTeam?) -> String {
        guard let name = team?.name, !name.isEmpty else { return "Joined the team" }
        return "Joined \(name)"
    }

    /// What a failed join says: Stack's reason when it named one (TeamInviteFailure).
    static func joinFailureText(_ error: any Error) -> String {
        TeamInviteFailure(error).message(fallback: "That invite link didn't work")
    }

    /// What a failed email invite says. The service answers `rate_limited` (429) past its
    /// per-account limit and `bad_request` (400) for an address it rejects.
    static func sendInviteFailureText(_ error: any Error) -> String {
        if let failure = error as? LiveAPI.Failure {
            switch failure.code {
            case "rate_limited": return "Too many invitations. Try again in a minute."
            case "bad_request": return InviteEmail.invalidMessage
            default: break
            }
        }
        return TeamInviteFailure(error).message(fallback: "Couldn't send the invitation")
    }
}

/// The shape an invite address must have before Send: the service's own check
/// (`EMAIL` in cmux-next-ios/backend/src/index.ts), plus a dotted domain.
enum InviteEmail {
    static let invalidMessage = "Enter an email address like name@example.com."

    static func isPlausible(_ text: String) -> Bool {
        let address = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = address.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let local = parts[0], domain = parts[1]
        guard (1...64).contains(local.count), (1...255).contains(domain.count),
              !address.contains(where: \.isWhitespace) else { return false }
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        return labels.count >= 2 && labels.allSatisfy { !$0.isEmpty }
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
        // The Share <Mac> tap's carrier (cmuxterm-hq#18912): the device hub's share-approval route.
        service.shareCarrier = { approval, target, hub in
            try await hub.sendShareApproval(target: target.id, approvalJSON: approval)
        }
        // Mac Screen over Link: the Macs this phone holds a link to, by name, with what their hosts
        // list in `version` (a Mac listing `mac-display-v1` can show its screen on the link).
        service.linkedMacs = { [weak self] in
            guard let self, let live = self.live else { return [] }
            let names = Dictionary(self.store.teams.flatMap(\.macs).map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
            return live.linkedMacIDs.compactMap { macID in
                names[macID].map { ScreenSharingLinkedMac(macID: macID, name: $0, capabilities: self.store.macCapabilities[macID]) }
            }
        }
        #if DEBUG
        if let demo = ScreenSharingService.demoMode() {
            service.useDemo(demo)
        } else if live == nil, mockMode {
            // Mock mode has no account token for the hub: list the mock account's Macs, the ones
            // Settings › Devices shows (`MockDeviceDirectory`), so both pages say the same.
            service.useMock { [weak store] in MockDeviceDirectory.hubDevices(store?.teams.flatMap(\.macs) ?? []) }
        }
        #endif
        screenSharing = service
        ScreenSharingService.current = service
    }
}
#endif
