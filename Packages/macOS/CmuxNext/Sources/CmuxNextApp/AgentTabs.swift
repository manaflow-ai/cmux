import AppKit
import CmuxNextActions
import CmuxNextAgentActivity
import CmuxNextAgentLanes
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextChiefPetWiring
import CmuxNextCloud
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextDesign
import CmuxNextFloating
import CmuxNextHomeEngine
import CmuxNextRemote
import CmuxNextSettings
import CmuxNextTabs
import CmuxNextTerminal
import CmuxNextWakeups
import CmuxNextWindowRules
import Observation

/// Makes an agent chat tab in a pane of a daemon, in a new split on that side of it when given (``AgentTabStore/open(in:of:session:seed:newTab:spare:linked:adopt:host:idempotencyKey:split:)``).
typealias AgentTabOpen = (PaneID, DaemonService, SplitDirection?) throws -> AgentTabPending

/// A store-committed agent chat tab: its tab id (`TabModel.id`) and surface.
struct AgentTabCreated: Sendable, Equatable {
    var key: String
    var surface: SurfaceID
}

/// What the store answered a session bind.
enum AgentSessionBindOutcome: Equatable {
    case taken
    case conflict
    case failed
}

extension AgentTabStore {
    func shareScreen(of key: AgentTabKey, session: String?) -> AgentPaneActionRun { guard let registry = actionRegistry, let session, let (record, _) = record(for: key), let daemon = daemon(for: key) else { return .refused(Self.screenShareUnavailable) }; let host = hostKind(record, listedHere: daemon.isLocal); let lanes = AgentLaneStore.shared; let links = lanes.links(session); let kind = host == .local ? "local" : host == .chief ? "unsupported" : daemon.isLocal ? "remote" : MachineRegistry.isCloudMachineID(daemon.machineID) ? "cloud" : "remote"; return ScreenShareAction(localMachineID: MachineRegistry.localID, showsInApp: CmuxSignInOffer.signInReasons.contains).run(registry: registry, session: session, actualSession: sessions[key] ?? record.session ?? "", machineID: daemon.machineID, kind: kind, host: record.host, hostKind: host == .local ? "local" : host == .chief ? "chief" : "remote", peer: links?.peer, registryHost: Self.registryHost(of: daemon), localSummaryCurrent: lanes.live && links != nil, unavailable: Self.screenShareUnavailable) }
    private static var screenShareUnavailable: String { String(localized: "screenShare.chat.unavailable", defaultValue: "Screen sharing is not available for this chat’s machine. Open Machines to check its connection.", table: "MiscHandlers", bundle: .module.inAppLanguage) }
    static let showcaseMachineName = MacName.captureName

    static func localMachineName(showcase: Bool, read: () async -> String) async -> String {
        showcase ? showcaseMachineName : await read()
    }
}

/// The pane views of agent chat tabs (the React acpmux pane, CmuxNextAgentPane).
///
/// An agent chat tab is a workspace store tab: a `conversation` tab whose source is an acpmux
/// session (`agent-session-tabs-v1`, cmux-tui/spec/commands.md new-conversation-tab). The store owns which
/// pane lists it, its order, and its session; it restores it after relaunch (R138) and moves,
/// splits and closes it like any tab. This type owns only client view state, keyed by tab id
/// (`TabModel.id`): the page views, a new chat's seed, the new tab page, link and turn requests.
/// One acpmux host is shared by every tab, so opening several at once starts one daemon.
final class AgentTabStore {
    let host: any AgentPaneHostProviding
    /// The app-wide objects every agent pane view shares (``AgentPaneShared``: the made-ahead open panel, the posting-process table).
    let paneShared: AgentPaneShared
    private let attentionTabs: AgentPaneAttentionTabs?
    /// The page every agent tab loads: the bundled file, or in Debug builds
    /// the dev server `CMUX_NEXT_AGENT_PANE_DEV_URL` names (nil only when the
    /// bundled page is missing).
    private let source: AgentPaneSource?
    /// Adaptive, or in Debug builds fixed by `CMUX_NEXT_AGENT_PANE_FULL_RATE`
    /// (`1` full, `0` capped) for measuring either rate.
    private let renderRate: AgentPaneRenderRate
    /// `~/.config/cmux-next/agent-pane/` hot reload, watched while any agent tab
    /// has a view.
    let customization: AgentPaneCustomizationWatcher
    /// The store record of agent tab `key` and the tree that lists it; nil for any other tab
    /// (AppServices looks in every machine's tree).
    var lookup: @MainActor (String) -> (record: AgentSessionRef, store: DaemonStore)? = { _ in nil }
    var lookupScoped: @MainActor (AgentTabKey) -> (record: AgentSessionRef, store: DaemonStore)? = { _ in nil }
    /// The pane holding tab `key` and its daemon (New side chat opens its fork there first).
    var locate: @MainActor (String) -> (pane: PaneID, daemon: DaemonService)? = { _ in nil }
    var locateScoped: @MainActor (AgentTabKey) -> (pane: PaneID, daemon: DaemonService)? = { _ in nil }
    /// The right column beside the pane holding chat tab `key`, as ``RightColumnPlacement`` reads it (``LinkOpener/rightColumn(beside:)``).
    var rightColumn: @MainActor (String) -> RightColumnPlacement.Column = { _ in RightColumnPlacement.Column() }
    var rightColumnScoped: @MainActor (AgentTabKey) -> RightColumnPlacement.Column = { _ in RightColumnPlacement.Column() }
    /// Runs an open on the right of chat tab `chat` in its turn (``RightColumnTurns``); unwired: at once.
    var serially: @MainActor (_ chat: String, _ turn: @escaping RightColumnTurns.Turn) -> Bool = { _, turn in turn({}); return true }
    var seriallyScoped: @MainActor (_ chat: AgentTabKey, _ turn: @escaping RightColumnTurns.Turn) -> Bool = { _, turn in turn({}); return true }
    /// A right-column pane by its ``RightColumnPlacement/Column`` key (a layout pane id) and its daemon, looked
    /// up only in the workspace that holds chat tab `chat`, where ``rightColumn`` measured it: a layout pane id
    /// (`pane:<handle>` without a resource id) is not unique across daemons or workspaces.
    var locatePane: @MainActor (_ chat: String, _ key: String) -> (pane: PaneID, daemon: DaemonService)? = { _, _ in nil }
    var locatePaneScoped: @MainActor (_ chat: AgentTabKey, _ key: String) -> (pane: PaneID, daemon: DaemonService)? = { _, _ in nil }
    /// Moves fork tab `key`, opened in chat tab `chat`'s pane, to a new strip column (`left`: before the chat's) or, nil, a new row.
    var placeFork: @MainActor (_ key: String, _ chat: String, _ left: Bool?) -> Void = { _, _, _ in }
    var placeForkScoped: @MainActor (_ key: AgentTabKey, _ chat: AgentTabKey, _ left: Bool?) -> Void = { _, _, _ in }
    /// Keeps a tab about to be made in pane `pane` for a move elsewhere out of its strip (``OutboundTab``).
    var holdOutbound: @MainActor (_ pane: PaneID, _ daemon: DaemonService) -> OutboundTab? = { _, _ in nil }
    var chatInAgentDockScoped: @MainActor (_ chat: AgentTabKey) -> Bool = { _ in false } // its pane is in the agent chat dock (#46926)
    var moveToNewWorkspace: @MainActor (_ key: String, _ machine: String, _ newWindow: Bool) async -> Bool = { _, _, _ in false } // true once its window is placed
    /// Selects tab `key` in its pane without moving keyboard focus (an unfocused subagent tab).
    var selectInPane: @MainActor (String) -> Void = { _ in }
    var selectInPaneScoped: @MainActor (AgentTabKey) -> Void = { _ in }
    /// Main pane layout (``MainPaneLayout``): opens what chat tab `chat` opens beside it (through
    /// `open`, focused with `focus`) in the column on the chat's right, then `created` and
    /// `finished` as ``openBeside`` calls them. Nil when the chat is not its screen's main pane:
    /// the caller places the tab itself.
    var openInMainPane: @MainActor (_ chat: String, _ focus: Bool, _ open: (PaneID, DaemonService) throws -> AgentTabPending,
                                    _ created: (@MainActor (String) -> Void)?, _ finished: (@MainActor (Bool) -> Void)?) -> Bool? = { _, _, _, _, _ in nil }
    var openInMainPaneScoped: @MainActor (_ chat: AgentTabKey, _ focus: Bool, _ open: (PaneID, DaemonService) throws -> AgentTabPending,
                                    _ created: (@MainActor (String) -> Void)?, _ finished: (@MainActor (Bool) -> Void)?) -> Bool? = { _, _, _, _, _ in nil }
    /// Lays out now the split beside chat `chat` holding new tab `key` (focus expected on it when `focus`); the result takes the store's tab.
    var showSplit: @MainActor (_ chat: String, _ key: String, _ focus: Bool) -> @MainActor (SurfaceID) -> Void = { _, _, _ in { _ in } }
    /// Shows the even sizing of the chain a split of `pane` toward `direction` joins, before the split is intended (one frame); its result settles it.
    var holdSplitSizing: @MainActor (_ pane: PaneID, _ daemon: DaemonService, _ direction: SplitDirection) -> (@MainActor (_ landed: Bool) -> Void)? = { _, _, _ in nil }
    var showSplitScoped: @MainActor (_ chat: AgentTabKey, _ key: String, _ focus: Bool) -> @MainActor (SurfaceID) -> Void = { _, _, _ in { _ in } }
    /// Every agent tab the trees list, with its record.
    var listTabs: @MainActor () -> [(key: String, record: AgentSessionRef)] = { [] }
    var listTabsScoped: @MainActor () -> [(key: String, record: AgentSessionRef, machine: String)] = { [] }
    /// The agent tab with id `id` on each machine whose tree lists one, from each store's tab index (``tabKey(_:machine:)``).
    var tabsNamedScoped: @MainActor (_ id: String) -> [AgentTabKey] = { _ in [] }
    /// Creates the store tab with idempotency key `key` (AppServices: `new-conversation-tab` on
    /// the pane's daemon), in a new split of the pane with `split`. Returns it and the daemon event sequence read after the reply (nil
    /// when the connection ended: the next snapshot holds the tab).
    var create: @MainActor (_ pane: PaneID, _ daemon: DaemonService, _ record: AgentSessionRef, _ key: String,
                            _ transaction: ClientTransactionID, _ split: ConversationTabSplit?) async throws
        -> (created: AgentTabCreated, sequence: UInt64?) = { _, _, _, _, _, _ in throw DaemonError.notConnected }
    /// Moves a pane's selection from provisional tab `provisional` to the created tab's surface, where the
    /// pane still selects it (AppServices: every pane controller). A New Tab key hold from that tab follows it.
    var moveSelection: @MainActor (_ provisional: String, _ surface: SurfaceID) -> Void = { _, _ in }
    /// The pane host for agent tab `key` when its session runs on another machine whose session
    /// daemon serves `agent-session-attach-v1` (AppServices); nil keeps the "runs on" notice.
    var remoteHost: @MainActor (String) -> (any AgentPaneHostProviding)? = { _ in nil }
    var remoteHostScoped: @MainActor (AgentTabKey) -> (any AgentPaneHostProviding)? = { _ in nil }
    /// The acpmux turn states and sub-session links (`startedBy`) the app's watches mirror: a chat's
    /// page opens only sessions of its own family (``AgentPaneHeaderHooks/isFamily``).
    var turns: AgentTurnStateStore = .shared
    var chiefHost: String?, chiefPaneHost: (any AgentPaneHostProviding)?, localSessionHost: (any AgentPaneHostProviding)? // ChiefHomeAcpmux
    /// This Mac's other Chief homes, for tabs made under one of them (#25262); nil in tests.
    var chiefHomes: ChiefHomeDirectory?
    /// Whether `daemon` holds agent session tabs (`agent-session-tabs-v1`).
    var holdsTabs: @MainActor (DaemonService) -> Bool = { $0.supports(DaemonCapability.agentSessionTabs.rawValue) }
    /// Sets tab `surface`'s session (and harness) by compare-and-swap from `expected` (AppServices: `bind-conversation-tab-session`
    /// on the tab's daemon): the store's answer and, when it took it, the daemon event sequence read after the reply (nil: connection ended).
    var bind: @MainActor (_ key: String, _ surface: SurfaceID, _ expected: String?, _ session: String, _ harness: String?) async
        -> (outcome: AgentSessionBindOutcome, sequence: UInt64?) = { _, _, _, _, _ in (.taken, nil) }
    var bindScoped: @MainActor (_ key: AgentTabKey, _ surface: SurfaceID, _ expected: String?, _ session: String, _ harness: String?) async
        -> (outcome: AgentSessionBindOutcome, sequence: UInt64?) = { _, _, _, _, _ in (.taken, nil) }
    /// Whether `daemon` is connected now: a disconnected owner refuses changes, nothing queues.
    var reachable: @MainActor (DaemonService) -> Bool = { $0.connection != nil }
    /// Tab `key`'s daemon: where its workspace's agent folder is saved and where the store answers
    /// where its new chats start (cx-9aps). Nil while the tab is not found.
    var daemonForTab: @MainActor (_ key: String) -> DaemonService? = { _ in nil }
    var daemonForTabScoped: @MainActor (_ key: AgentTabKey) -> DaemonService? = { _ in nil }
    /// Reads the Mac-local repository catalog through the local cmux daemon frame protocol.
    var cloudRepositoryLocal: @MainActor () async throws -> Data = {
        throw DaemonError.notConnected
    }
    var imessage: (@MainActor (AgentPaneIMessageAction, AgentPaneView) async -> [String: Any])?
    /// The daemon whose tree lists `tab`, by the record's identity (MachineRegistry.daemon(forTab:)):
    /// it reads no tab list, so a pane snapshot that asks hears no other pane's tabs. Nil in tests.
    var daemonListing: @MainActor (TabModel) -> DaemonService? = { _ in nil }
    /// This Mac's name for other Macs that show its tabs ("This chat runs on <name>"): ≤255 bytes, no control characters.
    var localHostName: String? {
        didSet { localHostName = localHostName.flatMap(AgentMachineDisplayName.clean) }
    }
    /// Reads this Mac's `install:<id>` (AppServices: the Cloud device id), on need.
    var resolveLocalHost: @MainActor () -> String? = { nil }
    /// This Mac's other `install:<id>` hosts (its other Cloud backends' ids, #35284), read on need.
    var resolveFormerLocalHosts: @MainActor () -> Set<String> = { [] }
    private var resolvedLocalHost: String?
    /// `install:<id>` of this Mac. Only that host attaches a tab to its acpmux; nil refuses new
    /// tabs. Read again while it is nil (the id file could not be read yet).
    var localHost: String? {
        get {
            if resolvedLocalHost == nil { resolvedLocalHost = resolveLocalHost() }
            return resolvedLocalHost
        }
        set { resolvedLocalHost = newValue }
    }
    private(set) lazy var views = AgentTabRowMap<AgentPaneView>(presence: rows, marking: { $0.model.newTab != nil }) // a row reads only whether its tab has a view: a restored blank chat reads as the New Tab page until it has a view (`RestoredNewTabPages`); `marked`: the New Tab page views (`idlePage`)
    /// The machine link each pane's composer strip shows, and the reconnect a chat's use of a down machine runs.
    let machineLink = AgentPaneMachineLink()
    /// Agent tabs whose view waits for the launch's first pane content (`deferAtLaunch`).
    var launchDeferred: Set<AgentTabKey> = []
    /// Tabs whose shown page was let go to be built again in an older renderer (``AgentPageRendererPacking``): the
    /// next build lies off the window until it painted, over the old page's picture.
    var rebuiltAway: Set<String> = []
    /// The tabs' pages from the last quit, drawn at launch (`AgentPaneLaunchImages`).
    var launchImages = AgentPaneLaunchImages(directory: nil)
    /// New chats' typed text from before they have a session, kept across a relaunch (cx-z5vd).
    var unsentDrafts = AgentUnsentDrafts(file: nil, files: AgentPaneStateFiles(), rows: WorkspaceRowChanges()) { didSet { if unsentDrafts !== oldValue { rows.changedAll("AgentTabStore.unsentDrafts") } } } // the kept drafts, loaded once at wiring. A new store names the tabs ITS file held; the tabs only the replaced one held a draft for are named by nobody, so a replacement says every row (the placeholder is empty: one pass a launch)
    /// "This chat runs on <machine>" for tabs whose session another Mac's acpmux runs.
    var notices: AgentTabMap<AgentTabElsewhereView> = .init()
    /// A provisional tab's id -> the store's id once the creation answered (``AgentTabStore/rekey(_:to:)``): one page.
    private(set) lazy var aliases = AgentTabRowMap<String>(values: rows); let frontedChats = CloudFrontedChats(); let cloudTerminals = CloudTerminalMarks(); let cloudToolPlaces = CloudToolPlaces<PaneController>() // and the Cloud chats Mac tabs show in place (cmux#47677), and the Cloud v2 terminals beside them
    /// Tabs a live tree has listed: only those can be gone from it.
    var seenLive: Set<AgentTabKey> = []
    /// The tree each opened or shown tab belongs to, so a tab closed out of sight (by the CLI,
    /// another client, its pane closing) lets its view state go once that tree is live without it.
    private(set) lazy var tabStores = AgentTabRowMap<DaemonStore>(presence: rows); var openedInPane: AgentTabMap<PaneID> = .init() // and the pane each opened in, until a pane lists it (workspace(holding:))
    var watches: [ObjectIdentifier: Task<Void, Never>] = [:]
    /// Chats outside any pane (onboarding's first task), weakly held, so
    /// they get customization changes too.
    let standaloneViews = NSHashTable<AgentPaneView>.weakObjects()
    /// Takes back a closed, untouched new tab page as the pool's spare
    /// (NewTabSparePool.recycle); false when the pool already has one.
    var recycle: ((AgentPaneView) -> Bool)?
    /// Why the New Tab pool holds a page (its spare, a closed page waiting for its release), nil when it does not
    /// (NewTabSparePool.role(of:)): read by the page census (`AgentTabs+Liveness`).
    var poolRole: ((AgentPaneView) -> AgentPageRole?)?
    /// Every agent page ``makeView(_:)`` made and nobody closed; the census after a tab's release closes the ones
    /// no owner holds (`AgentTabs+Liveness`).
    let livePages = AgentPageLiveness(), orphanSweep = DemandTimer(owner: "AgentTabStore.orphanSweep")
    /// The prewarmed New Tab page, for a first page that has no view yet (NewTabSparePool); the next one follows as `refill` says.
    var takeSpare: ((AgentPaneSpareRefill) -> AgentPaneView?)?; var pendingSpareTargetSize: NSSize?
    /// What ``idlePage(for:leaving:take:)`` asks of the windows: whether one shows tab `key` (a pane draws it, or a pane of a shown workspace has it selected; the pane that leaves the tab now is the one pane that does not count, so the same pane of another window of the workspace does; with no windows each tab counts, so no page is idle), and that a pane which holds the tab off screen lets go of the view that the tab gave away.
    var idlePanes: (draws: (String, PaneController?) -> Bool, letGo: (String) -> Void) = ({ _, _ in true }, { _ in })
    /// The prewarmed page once it is connected and drawn, for a tab opening an existing chat of
    /// this Mac (``AgentPaneSpareAdoption``); nil leaves the spare in the pool.
    var takeConnectedSpare: (() -> AgentPaneView?)?
    /// Whether this Mac's Chief home keeps session `session` (an older subagent tab recorded with
    /// this Mac's host attaches there, ``AcpmuxChiefSessionRouter``): the spare is connected to
    /// this Mac's acpmux, so such a chat gets its own page.
    var chiefKeepsSession: @MainActor (String) -> Bool = { _ in false }
    /// Tab `key` got a page (built or adopted from the spare), drawn or not: a page built while its
    /// tab does not draw starts its hidden clock (`HiddenChatPages.pageBuilt`).
    var onPageBuilt: ((String) -> Void)?
    let pageStampBook = AgentPageStampBook() // what a tab with no page yet was asked (`agent.chat.perf` `page_stamps`)
    /// Every page is asked what it holds now (true), or that ended (false) (`HiddenChatPages.holdAwake`).
    var onCollectingPages: ((Bool) -> Void)?
    /// Closed pages leave the view tree at once; their teardown waits (R81).
    let retirer = AgentPageRetirer { BenchSpans.measure($0, $1) }
    /// The session each tab's page reported, ahead of the store's echo of the bind and across a
    /// web content crash or a view rebuilt after the tab was released.
    private(set) lazy var sessions = AgentTabRowMap<String>(values: rows)
    /// A tab's page now shows another acpmux session (its first, or a `chat.select` switch).
    var onTabSession: @MainActor () -> Void = {}
    var firstSessionWaits: [String: @MainActor (String) -> Void] = [:] // by tab id: a hybrid Cloud send begins its move at the first session (``CloudHybridGUIStart``)
    /// The daemon created a remote chat, including its effective seed folder and harness.
    var onRemoteChatStarted: (@MainActor (String, String, String?, String?) -> Void)?
    /// The owner's model credentials: a Cloud chat's start sends the one its Cloud start chose (``CloudAgentCredentials``).
    var cloudCredentials: CloudAgentCredentials?
    /// A new chat's seed on another machine (its folder and harness start it there, its draft and
    /// prompt reach the page), by tab (``startRemoteChat(_:machine:endpoint:)``).
    var remoteSeeds: AgentTabMap<AgentPaneSeedSource> = .init()
    /// New chats on another machine whose store tab is still being created: they start once it is.
    var remoteCreations: AgentTabMap<AgentTabPending> = .init()
    /// Provisional id -> store id of new chats on another machine, kept while the tab lives.
    var remoteAliases: AgentTabMap<String> = .init()
    /// Starts in flight on another machine, so a reconnecting page waits for the same one.
    var remoteStarts: AgentTabMap<Task<AgentTabRemoteStart.Started, any Error>> = .init()
    /// The folder a new chat on another machine starts in when its seed names none: a folder of
    /// its workspace on that machine (AppServices).
    var remoteFolder: (@MainActor (String) -> String?)?
    var remoteFolderScoped: (@MainActor (AgentTabKey) -> String?)?
    /// The folders of every workspace on the machine of tab `key` (its terminals' folders there),
    /// for the project list of a chat on that machine.
    var remoteFoldersScoped: (@MainActor (AgentTabKey) -> [String])?
    /// The folders the machine of tab `key` lists itself (`agent-session-folders`: its work folder,
    /// then the folders under it), for the same project list; none from an older daemon.
    var remoteMachineFoldersScoped: (@MainActor (AgentTabKey) async -> [String])?
    /// Share with Me on the refused start of tab `key`'s chat: grants the signed-in person chats on
    /// its Cloud machine (``CloudCLICall/shareChatWithMe(machine:signedIn:socket:)``).
    var shareMachineWithMeScoped: (@MainActor (AgentTabKey) async -> AgentPaneMachineShare)?
    /// The Share dialog's op on tab `key`'s own chat (``AgentShareActions/pane(_:tab:host:)``).
    var shareOp: (@MainActor (String, AgentPaneShareOp, String?) async -> AgentPaneShareReply?)?
    /// The display name of a remote daemon's machine, recorded on the tabs of its new chats.
    var remoteMachineName: @MainActor (DaemonService) -> String? = { _ in nil }
    /// The person's `agents.defaultPermissionMode`, which a new chat on their own Cloud machine starts in as a local one does.
    var startPermissionMode: @MainActor () -> String? = { nil }
    /// Shared conversion and project actions for a direct blank chat, without a chooser page.
    var blankChatHandler: ((AgentTabKey) -> NewTabPageHandler?)?
    /// Whether agent tab `key` is half of a terminal and chat pair: its chat menu offers Switch to Terminal
    /// (``TerminalChatHandler/offersToggle(on:services:)``, as the tab's right-click).
    var offersTerminalSwitch: ((AgentTabKey) -> Bool)?
    /// Whether a terminal of this app runs agent tab `key`'s conversation now (``TerminalChatHandler/runsInTerminal(_:services:)``).
    var terminalRunsChat: ((AgentTabKey) -> Bool)?
    /// Each agent session's own avatar (Set Avatar… in the chat's ⋯ menu).
    var agentAvatars: AgentAvatars?
    /// The floating mini's chat: the chat menu's Show in Mini (`agent.mini`, `agent.mini.show`).
    var mini: ChiefPetMini?
    /// A Chief's name and avatar as the sidebar shows them, by participant id (`chief.face`).
    var chiefFace: (@MainActor (String) async -> [String: String])?
    /// Opens a redeemed Run attempt's terminal, owned by an enrolled worker daemon, in the tab's pane.
    var runAttach: (@MainActor (_ key: String, _ request: AgentPaneRunAttach) async throws -> Void)?
    var runAttachScoped: (@MainActor (_ key: AgentTabKey, _ request: AgentPaneRunAttach) async throws -> Void)?
    /// The New Tab page a new workspace's first tab shows, starting in the given folder.
    /// `(cwd, beside)`: `beside` is the tab whose machine the page opens on (nil: this Mac).
    var firstPageNewTab: ((String?, AgentTabKey?) -> (page: AgentPaneNewTab, handler: NewTabPageHandler)?)?

    /// Tabs opened as the chooser page, and the actions for their selected kind.
    private(set) lazy var newTabPages = AgentTabRowMap<(page: AgentPaneNewTab, handler: NewTabPageHandler)>(presence: rows, also: { [pageTabs] key, now in pageTabs.set(machine: key.machine, key: key.key, shown: now != nil) }) // a row reads whether its tab is one (`pageTabs` too)
    /// The sidebar row changes these maps name their tabs to (`AppServices.rowChanges`); a row reads the VALUE of ``aliases`` and ``sessions``, and of the others only whether its tab (``firstChats``: its workspace) has an entry.
    let rows: WorkspaceRowChanges; var workspacesOfHandle: @MainActor (WorkspaceHandle) -> [String] = { _ in [] } // the ids of the workspaces with a handle, on every machine (the wiring)
    /// The ids in ``newTabPages``, observed: the strip titles those tabs "New Tab".
    private(set) lazy var pageTabs = NewTabPageIDs(rows: rows)
    /// What each new chat inherits from the tab it was opened from, until
    /// its view reads it.
    private(set) lazy var seeds = AgentTabRowMap<AgentPaneSeedSource>(presence: rows)
    /// A new workspace's chat seed until its tab is known (`seedFirstChat`).
    private(set) lazy var firstChats = RowKeyedMap<WorkspaceHandle, AgentPaneSeedSource>(presence: { [weak self] handle, _ in if let self { rows.changed(workspacesOfHandle(handle)) } })
    /// The key-hold token of a new workspace's first New Tab page (Cmd-N, NewTabInputCoordinator),
    /// until its create returned: the page made for that workspace's tab, and only it, carries it.
    var firstPageTokens: [WorkspaceHandle: String] = [:]
    /// A first page took a key-hold token (the hold then waits for that page's readiness).
    var onFirstPageToken: ((String) -> Void)?
    /// The tab resuming each outside chat (`harness:agentSessionId`), so
    /// picking the same chat again shows that tab instead of a second one.
    private static let adoptionsDefaultsKey = "cmux.agent-tabs.outside-adoptions"
    private let defaults: UserDefaults
    /// The tab resuming each outside chat (`harness:agentSessionId`). Persisted
    /// so a restored tab remains the link target after relaunch.
    var adoptions: [String: String] = [:] {
        didSet {
            guard oldValue != adoptions else { return }
            if let data = try? JSONEncoder().encode(adoptions) {
                defaults.set(data, forKey: Self.adoptionsDefaultsKey)
            }
        }
    }
    /// Toggle Terminal and Chat's record of each conversation's tabs: the terminal each hand-off opened and its kept look.
    lazy var terminalChat = TerminalChatTabs(defaults: defaults, rows: rows)
    /// Its hand-offs of a chat's session to a new terminal, by `harness:agentSessionId`.
    var terminalHandOffs: [String: WindowRules.HandOff] = [:]
    /// The last command a terminal had finished when a hand-off's resume line was typed into it, by its tab (none: a
    /// new terminal, or a shell that finished nothing yet): what tells that the line ran to its end.
    var terminalLineBefore: [String: TerminalCommandResult] = [:]
    /// The app shortcuts every agent page shows, kept current on rebinds.
    private var shortcuts = AgentPaneShortcuts()
    private var shortcutObservation: Task<Void, Never>?
    /// `labs.previewFeatures` and `agentPane.editedFiles.*`, pushed to every page like the shortcuts.
    private let pageSettings = AgentPanePageSettings()
    /// The one Read aloud voice every chat page speaks through, and Stop Reading Aloud stops.
    let readAloud = AgentPaneReadAloud()
    /// The Cloud machines each page's environment picker lists (`cloudMachine.*`); the app's peer approver for every host and page.
    let cloudMachines = AgentPaneCloudMachines()
    /// The iPhone host's Remote Control switch, which every page's Session Info shows (set by the wiring).
    var remoteControl: AgentPaneRemoteControl?
    let peerApprover: AgentPanePeerApprover?
    /// The device chats every page's New Tab cards show (``AgentPageChats``).
    let pageChats = AgentPageChats()
    weak var actionRegistry: ActionRegistry?
    var checkpointFocusTab: String?
    /// This build's URL scheme, handed to every page for the links it copies.
    private let linkScheme: String?
    /// Tabs a `cmux://session/<id>` link opened; machine-qualified while the page is being wired.
    private(set) lazy var linkedSessions = AgentTabRowMap<Void>(presence: rows)
    /// A link's turn for a tab whose view is not made yet.
    var pendingTurns: AgentTabMap<String> = .init()
    /// What each released chat page held that acpmux does not, for its next page.
    var wakeStates: AgentTabMap<AgentPaneWakeState> = .init()
    /// What the chat pages held at the last quit, for each tab's first page at launch (``AgentPaneRelaunchWake``).
    var relaunchWake = AgentPaneRelaunchWake(file: nil)
    func relaunchWakeStates() async -> [String: AgentPaneWakeState] {
        onCollectingPages?(true)
        defer { onCollectingPages?(false) }
        let duplicateIDs = AgentTabMap<Bool>.duplicateIDs(views.entries.map(\.key) + wakeStates.entries.map(\.key) + listTabsScoped().map { AgentTabKey(machine: $0.machine, key: $0.key) })
        let held = wakeStates.relaunchEntries(duplicateIDs); let pages = views.entries.map { (resolvedKey($0.key).relaunchStorageKey(duplicateIDs: duplicateIDs), $0.value) } + retirer.keptPages
        return await relaunchWake.collect(held: held, pages: pages, live: { [weak self] storageKey in
            guard let self else { return false }; let key = AgentTabKey(relaunchStorageKey: storageKey)
            return key.machine.isEmpty ? isAgentTab(key.key) : isAgentTab(key.key, machine: key.machine)
        })
    }
    /// The git link of tab `key`: the session host of the tab's own machine (AgentPaneGitReads.swift),
    /// so a Cloud or SSH chat reads its folder there; nil answers the page `native.not_connected`. Move to Floating Chat puts a session in Start Agent's panel.
    /// The upload for a chat tab's dropped or pasted files, nil when it takes none (``CloudUploads``).
    var uploader: (@MainActor (_ tab: String) -> AgentPaneUploader?)?
    var uploadStager: (@MainActor (_ tab: String) -> AgentPaneUploadStager?)?
    /// Whether a chat tab's (or its New Tab page's) dropped or pasted files go as their paths on this
    /// Mac (``AgentPaneModel/onLocalPaths``); nil: never.
    var localPaths: (@MainActor (_ tab: String) -> Bool)?
    /// A background task's terminal beside chat tab `chat` (``AgentProcessTerminal``); false when none opened.
    var openProcess: (@MainActor (_ chat: String, _ viewer: AgentPaneProcessViewer) -> Bool)?
    /// Cloud's latest-turn machine + transcript fork. Tests inject a mocked platform here.
    var tryAnotherApproach: (@MainActor (_ chat: String, _ session: String, _ throughSeq: Int) async throws -> [String: Any])?
    /// A Cloud chat's turn checkpoints and rewinds (``AppServices/cloudTurnRewindHost``).
    var cloudTurnRewind: AgentPaneCloudTurnRewindHost?
    /// Sources > Add Folder on a Cloud chat (``CloudUploads/addFolder(tab:session:services:)``); nil: never.
    var cloudFolderAdd: (@MainActor (_ chat: String, _ session: String) async throws -> [String: Any])?
    /// Session `session` (of acpmux `host`, nil: this Mac's) on tab `chat`'s right as a link opens (``LinkOpener``,
    /// `layout.linkPlacement`): a tab in the pane there, else a new split, focused; false when nothing opened.
    var openRight: (@MainActor (_ chat: String, _ session: String, _ host: String?) -> Bool)?
    var openRightScoped: (@MainActor (_ chat: AgentTabKey, _ session: String, _ host: String?, _ reveal: String?) -> Bool)? // reveal: the new tab's page gets it with its handshake (``revealTurn(_:in:machine:)``)
    /// The header's Terminal or Browser on chat tab `chat`'s right (``AgentChatTabActions/openTool``).
    var openTool: (@MainActor (_ chat: String, _ kind: RightColumnPlacement.Kind, _ cwd: String?) -> Bool)?
    /// Opens a browser beside chat `chat` whose localhost is `machine`'s (CloudFrontedChats.openProxyBrowser); `address`
    /// is the page to load, empty for a blank tab.
    var openMachineBrowser: (@MainActor (_ chat: AgentTabKey, _ machine: AgentPaneOpenTabMachine, _ address: String) -> Void)?
    var openToolScoped: (@MainActor (_ chat: AgentTabKey, _ kind: RightColumnPlacement.Kind, _ cwd: String?) -> Bool)?
    /// Split Down on a Cloud chat a Mac tab shows in place: a terminal on its machine (cmux#55413); false for any other chat.
    var openCloudTerminalScoped: (@MainActor (_ chat: AgentTabKey, _ cwd: String?) -> Bool)?
    var gitLink: (@MainActor (String) -> AgentPaneGitLink?)?
    var gitLinkScoped: (@MainActor (AgentTabKey) -> AgentPaneGitLink?)?
    var openFiles: (@MainActor (_ chat: AgentTabKey, _ folder: String, _ target: String?) -> Void)?, moveToFloatingChat: (@MainActor (String) -> Bool)?
    /// Where a started chat's tab can move (the composer's and the title menu's Move to…). The page
    /// receives only the current live list; it never invents or persists machine ids.
    /// The chat's place for the header (`place`), as JSON bytes (``CloudPlaceFlows/placeJSON(session:onCloud:cloudName:)``); set by the app.
    /// Nil for a chat the place actions cannot move (``AppServices/placeEligible(_:session:on:)``), so no control offers what does nothing.
    var placeState: @MainActor (_ tab: AgentTabKey) -> Data? = { _ in nil }
    /// The running Evacuate or Bring Back All, for the header's `evacuate`.
    var evacuateState: @MainActor () -> Data? = { nil }
    var machineTargets: @MainActor (_ tab: AgentTabKey) -> [AgentPaneMoveTarget] = { _ in [] }
    /// Runs the existing CloudMove action for a validated target machine.
    var moveAgentToMachine: @MainActor (_ tab: AgentTabKey, _ machine: String) -> Bool = { _, _ in false }

    /// `settings`, when given, is followed for the page settings (``AgentPanePageSettings``); else from `AppServices.settings`.
    /// `daemons` and `updates` are the app's (`AppServices`); a test's store has its own and updates no other machine.
    init(build: BuildIdentity?, registry: ActionRegistry, environment: [String: String] = ProcessInfo.processInfo.environment,
         showcase: Bool = false, linkScheme: String? = nil, settings: SettingsController? = nil, paneShared: AgentPaneShared = AgentPaneShared(),
         attentionTabs: AgentPaneAttentionTabs? = nil, defaults: UserDefaults = .standard,
         daemons: AcpmuxLocalDaemons = AcpmuxLocalDaemons(), updates: DaemonUpdates? = nil, peerApprover: AgentPanePeerApprover? = nil, secondCopy: Bool = false, rows: WorkspaceRowChanges) {
        (self.defaults, self.peerApprover, self.rows) = (defaults, peerApprover, rows)
        if let data = defaults.data(forKey: Self.adoptionsDefaultsKey),
           let saved = try? JSONDecoder().decode([String: String].self, from: data) {
            adoptions = saved
        }
        self.paneShared = paneShared
        self.attentionTabs = attentionTabs
        actionRegistry = registry
        self.linkScheme = linkScheme
        let (resolvedSource, resolvedHost) = AgentTabPaneSource.resolvePane(build: build, environment: environment, showcase: showcase, daemons: daemons, peerApprover: peerApprover, secondCopy: secondCopy)
        host = resolvedHost
        // Start acpmux while the first pane is loading. The page still owns
        // the authenticated WebSocket handshake and session selection. Then
        // other machines' daemons get this build, in the background (DaemonUpdates).
        Task {
            try? await resolvedHost.prewarmForRestoredChats()
            guard resolvedHost is AcpmuxHost, let updates, !secondCopy else { return }  // a second copy's daemon is its first copy's
            let installer = RemoteInstaller(paths: .standard(bundleID: Bundle.main.bundleIdentifier))
            updates.startOnce(build: build, environment: environment) { try await installer.download(artifact: $0, nextTo: $1) }
        }
        #if DEBUG
        switch environment["CMUX_NEXT_AGENT_PANE_FULL_RATE"] {
        case "1": renderRate = .full
        case "0": renderRate = .capped
        default: renderRate = .adaptive
        }
        #else
        renderRate = .adaptive
        #endif
        source = resolvedSource
        customization = AgentPaneCustomizationWatcher(
            directory: AgentPaneCustomization.directory(configFile: CmuxConfigFile.defaultURL(environment: environment))
        )
        customization.onChange = { [weak self] value in
            guard let self else { return }
            for view in views.values { view.customization = value }
            for view in standaloneViews.allObjects { view.customization = value }
        }
        shortcuts = AgentPaneShortcuts.read(registry)
        // Rebinds in Settings or cmux.json reach every open page.
        shortcutObservation = Task { [weak self] in
            for await value in ObservationStream({ AgentPaneShortcuts.read(registry) }) {
                guard let self else { return }
                shortcuts = value
                for view in views.values { view.shortcuts = value }
                for view in standaloneViews.allObjects { view.shortcuts = value }
            }
        }
        if let settings { follow(settings) }
    }

    /// Follows the page settings in cmux.json (``AgentPanePageSettings``).
    func follow(_ settings: SettingsController) {
        pageSettings.follow(settings) { [weak self] in
            guard let self else { return }
            for view in views.values { pageSettings.apply(to: view) }
            for view in standaloneViews.allObjects { pageSettings.apply(to: view) }
        }
    }

    /// The machine-qualified identity used by all AgentTabs state. A bare key is accepted only
    /// when the state has one unambiguous owner; callers with a pane should always pass its daemon.
    func tabKey(_ key: String, machine: String? = nil) -> AgentTabKey {
        if let machine { return AgentTabKey(machine: machine, key: resolve(key, machine: machine)) }
        return AgentTabIDResolver(aliases: aliases.all).key(of: key, held: views.keys(ofTab: key) + sessions.keys(ofTab: key) + tabStores.keys(ofTab: key),
                                                        holds: { views[$0] != nil || sessions[$0] != nil || tabStores[$0] != nil }, listed: { tabsNamedScoped($0) })
    }

    func resolvedKey(_ key: AgentTabKey) -> AgentTabKey {
        AgentTabKey(machine: key.machine, key: resolve(key.key, machine: key.machine))
    }

    func record(for key: AgentTabKey) -> (record: AgentSessionRef, store: DaemonStore)? {
        lookupScoped(key) ?? (key.machine.isEmpty ? lookup(key.key) : nil)
    }

    func pane(for key: AgentTabKey) -> (pane: PaneID, daemon: DaemonService)? {
        locateScoped(key) ?? (key.machine.isEmpty ? locate(key.key) : nil)
    }

    func host(for key: AgentTabKey) -> (any AgentPaneHostProviding)? {
        remoteHostScoped(key) ?? (key.machine.isEmpty ? remoteHost(key.key) : nil)
    }

    func daemon(for key: AgentTabKey) -> DaemonService? {
        daemonForTabScoped(key) ?? (key.machine.isEmpty ? daemonForTab(key.key) : nil)
    }

    /// True when `key` names an agent chat tab in a tree (including provisional tabs mid-create or mid-rekey).
    func isAgentTab(_ key: String, machine: String? = nil) -> Bool { let s = tabKey(key, machine: machine), r = resolvedKey(s); return record(for: r) != nil || (r != s && record(for: s) != nil) || newTabPages[r] != nil || sessions[r] != nil || seeds[r] != nil || remoteSeeds[r] != nil || remoteCreations[r] != nil || views[r] != nil }

    /// True when a pane of `daemon` can get a new agent chat tab: this build has the page, this
    /// Mac has an install id, and the daemon holds agent session tabs.
    func canHost(on daemon: DaemonService) -> Bool { canHostChat && localHost != nil && holdsTabs(daemon) }

    /// The tab showing acpmux session `session` of `host` (default this Mac), if any; with `keep` (key, listing machine), the first it keeps.
    func tab(showing session: String, host: String? = nil, where keep: (_ key: String, _ machine: String) -> Bool = { _, _ in true }) -> String? {
        let host = host ?? localHost
        return listTabsScoped().first { $0.record.host == host && (sessions[AgentTabKey(machine: $0.machine, key: $0.key)] ?? $0.record.session) == session && keep($0.key, $0.machine) }?.key
    }

    /// The acpmux session agent tab `key` shows; nil for a new chat.
    func session(of key: String, machine: String? = nil) -> String? {
        let key = resolvedKey(tabKey(key, machine: machine))
        return sessions[key] ?? record(for: key)?.record.session
    }

    /// The store's id of `key` (a provisional id after its creation answered).
    func resolve(_ key: String) -> String { aliases.onlyKey(ofTab: key).flatMap { aliases[$0] } ?? key }

    func resolve(_ key: String, machine: String) -> String { aliases[AgentTabKey(machine: machine, key: key)] ?? key }
    func tabKey(of tab: TabModel) -> AgentTabKey { resolvedKey(tabKey(tab.id, machine: daemonListing(tab)?.machineID)) } // by the daemon listing it

    /// ``resolve(_:)`` for a new chat on another machine: its page's host keeps the provisional id
    /// it was made with, and the start runs at the first send, after the tree settled and dropped
    /// the provisional alias (cx-k21v: a remote New Tab page's send failed with unknown_tab).
    func resolveRemote(_ key: String, machine: String) -> String { aliases[AgentTabKey(machine: machine, key: key)] ?? remoteAliases[AgentTabKey(machine: machine, key: key)] ?? key }
    func resolvedRemoteKey(_ key: AgentTabKey) -> AgentTabKey { AgentTabKey(machine: key.machine, key: resolveRemote(key.key, machine: key.machine)) }

    /// The ``revealTurn(_:in:)`` value that scrolls to and marks message `id`, the harness message
    /// id an `agent/<harness>/<session>?message=<id>` link carries (the page's `MESSAGE_REVEAL`,
    /// webviews/src/agent-session/acpmux/links.ts). A message this machine's transcript does not
    /// have leaves the view where it is.
    static func messageReveal(_ id: String) -> String { "message:" + id }

    /// Scrolls tab `key`'s transcript to `turn` (a `#turn-<turnId>` link):
    /// through its page, or with the handshake of a page not made yet.
    func revealTurn(_ turn: String, in key: String, machine: String? = nil) {
        let scoped = tabKey(key, machine: machine)
        if let view = views[scoped] { view.revealTurn(turn) } else { pendingTurns[scoped] = turn }
    }

    /// The tab's pane view, made on first show. A tab whose session runs on another machine is
    /// carried by that tab's own session daemon (``remoteHost``); nil when it cannot be (the
    /// pane then shows the "runs on" notice).
    func view(for key: String, machine: String? = nil, known: (record: AgentSessionRef, store: DaemonStore)? = nil, leaving: PaneController? = nil) -> AgentPaneView? { // known: a tab no store lists (a reserved Cmd-N page); leaving: the pane that shows the tab now, and leaves another tab for it (`idlePage`)
        let tabKey = tabKey(key, machine: machine)
        if let view = views[tabKey] { return view }; if let front = frontedChats.front(of: tabKey) { return CloudFrontedChats.view(of: tabKey, front, in: self) } // a Mac tab that shows a Cloud chat draws its page (CloudFrontedChats)
        pageStampBook.mark("view_requested", "\(tabKey)", page: nil); defer { views[tabKey].map { pageStampBook.made("\(tabKey)", page: $0.model) } }
        let key = tabKey.key
        guard let (record, store) = known ?? record(for: tabKey) else { return nil }
        let kind = hostKind(record, listedHere: daemon(for: tabKey)?.isLocal != false)
        // A Chief subagent runs on this Mac too, in the Chief home's acpmux.
        let local = kind != .remote
        // A tab recorded for this Mac in another machine's tree with no chat yet (saved before
        // cx-k21v): this Mac's New Tab page or chat there would start in this Mac's acpmux.
        if kind == .local, (sessions[tabKey] ?? record.session) == nil, daemon(for: tabKey)?.isLocal == false {
            let machine = daemon(for: tabKey).map { remoteMachineName($0) ?? $0.machineID } ?? ""
            let refused = AgentTabRefusedHost(refusal: AgentRemoteStartRefusal(code: AgentRemoteStartRefusal.listedElsewhereCode, machine: machine))
            let model = AgentPaneModel(host: refused, attentionTabs: attentionTabs, allowsTabConversion: false)
            // Its folder tools never act on this Mac either (cx-k21v).
            (model.remoteChat, model.neverPooled, model.miniUnreachable) = (true, true, true)
            guard let view = makeView(model) else { return nil }
            views[tabKey] = view
            track(key, in: store, machine: tabKey.machine)
            return view
        }
        // A new chat on another machine starts there from its seed (``startRemoteChat``): the
        // folder and harness start it, the draft and prompt reach its page.
        let seed = local || record.host.hasPrefix(AgentTabRemoteStart.registryPrefix)
            ? (seeds.removeValue(forKey: tabKey) ?? firstChatSeed(of: key, in: store) ?? unsentDrafts.seed(for: key, session: sessions[tabKey] ?? record.session, local: local)) : nil
        if !local, let seed { remoteSeeds[tabKey] = seed }
        guard let paneHost = kind == .local ? (localSessionHost ?? host) : kind == .chief ? chiefTabHost(record.host) : host(for: tabKey) else {
            if !local, let seed { seeds[tabKey] = seed }
            return nil
        }
        // A tab this run did not open and that has no chat yet is a New Tab page the store
        // restored after a relaunch: it opens as the page again, not as an empty chat. A seeded
        // tab is a chat this run opened (New Agent Chat's workspace, listed by the tree before
        // new-conversation-tab replied): it stays the chat, never the page (cx-vurv).
        if local, seed == nil, newTabPages[tabKey] == nil, tabStores[tabKey] == nil, (sessions[tabKey] ?? record.session) == nil,
           !linkedSessions.contains(tabKey) {
            newTabPages[tabKey] = firstPage(cwd: nil, token: firstPageToken(of: key, in: store))
        }
        // A New Tab page made now (Cmd-N's first page, a restored page) adopts the prewarmed spare when there is one: no cold
        // load and React mount on the open path (cx-ec99); its folder rides on the page context (`newTab.cwd`). A page with a kept
        // composer (``wakeStates``) gets its own page: the spare's handshake is past. A reserved Cmd-N page (`known`) asked the pool
        // already as idle work (``reserveWorkspace(on:cwd:)``): a take here was a cold open on an empty pool, marking a launch's pool used.
        if known == nil, takesWarmPage(tabKey, seed: seed, known: (thisMac: kind == .local, record: record)), let newTab = newTabPages[tabKey], let spare = warmPage(.now, leaving: leaving) {
            adoptSpare(spare, key: tabKey, page: newTab.page.listing(newTab.handler.listsAtViewMake(tabKey.key)))
            track(key, in: store, machine: tabKey.machine)
            onPageBuilt?(key)
            return spare
        }
        // Reopen Closed of a chat of this Mac closed a moment ago: its kept page (``AgentPageRetirer``), drawn, with today's settings.
        if kind == .local, seed == nil, newTabPages[tabKey] == nil, wakeStates[tabKey] == nil, !relaunchWake.mayHold(tabKey.relaunchKeyCandidates),
           let session = sessions[tabKey] ?? record.session, let kept = retirer.takeKept(session) {
            (views[tabKey], kept.customization, kept.shortcuts) = (kept, customization.current, shortcuts)
            pageSettings.apply(to: kept)
            customization.start()
            let turn = pendingTurns.removeValue(forKey: tabKey)
            // An open on a subagent moves the kept page to it; with none, the page and its record stay as they were.
            if let opened = AgentPaneShownSubagent(reveal: turn, session: session) { kept.model.shownSubagent = opened }
            if let turn { kept.revealTurn(turn) }
            wire(kept.model, key: key, machine: tabKey.machine)
            track(key, in: store, machine: tabKey.machine)
            onPageBuilt?(key)
            return kept
        }
        // An existing chat of this Mac (a sidebar click, Open in Tab, a subagent's pane) adopts the
        // spare too: it is loaded and connected, and switches to the chat in place.
        if let session = AgentPaneSpareAdoption(thisMac: kind == .local, session: sessions[tabKey] ?? record.session,
                                                newTabPage: newTabPages[tabKey] != nil, seeded: seed != nil,
                                                wake: wakeStates[tabKey].map { !$0.holdsOnlyPlace } ?? false || relaunchWake.mayHold(tabKey.relaunchKeyCandidates))
            .adoptedCounting(relaunchWake: relaunchWake.mayHold(tabKey.relaunchKeyCandidates), chiefKeeps: chiefKeepsSession, into: retirer.sources),
           let spare = takeConnectedSpare?(), adoptSpare(spare, key: tabKey, session: session, revealTurn: pendingTurns.removeValue(forKey: tabKey)) {
            track(key, in: store, machine: tabKey.machine)
            onPageBuilt?(key)
            return spare
        }
        let model = AgentPaneModel(
            host: paneHost,
            attentionTabs: attentionTabs,
            sessionId: sessions[tabKey] ?? record.session,
            seed: seed,
            // A new chat this app opened on another machine shows the same New Tab page (cx-k21v).
            newTab: local || record.host.hasPrefix(AgentTabRemoteStart.registryPrefix) ? newTabPages[tabKey].map { $0.page.listing($0.handler.listsAtViewMake(tabKey.key)) } : nil,
            allowsTabConversion: local
        )
        model.pendingRevealTurn = pendingTurns.removeValue(forKey: tabKey) ?? seed?.revealTurn
        model.pendingWake = wakeStates.removeValue(forKey: tabKey)
        relaunchWake.hand(tabKey.relaunchKeyCandidates, to: model)
        (model.onCloudRepositoryLocal, model.miniUnreachable) = (cloudRepositoryLocal, kind != .local) // the mini sends through this Mac's acpmux
        wire(model, key: key, machine: tabKey.machine)
        if !local { wireRemote(model, tabKey: tabKey) }
        guard let view = makeView(model) else {
            // The next page made for the tab still gets it.
            if let wake = model.pendingWake { wakeStates[tabKey] = wake }
            return nil
        }
        views[tabKey] = view
        track(key, in: store, machine: tabKey.machine)
        onPageBuilt?(key)
        return view
    }

    /// Cloud start in place (Leo: "the pane itself switches over when you're in cloud"): Mac tab `mac`'s live page becomes Cloud tab `cloud`'s, re-homed (``AgentPaneView/rehome(onto:seed:)``): one page from Enter to the end, `mac`'s release retires nothing. False: nothing changed.
    func rehomePage(from mac: AgentTabKey, to cloud: AgentTabKey) -> Bool {
        guard views[cloud] == nil, let view = views[mac], !view.model.pageClosed, let (_, store) = record(for: cloud), let host = host(for: cloud) else { return false }
        let seed = seeds.removeValue(forKey: cloud) ?? firstChatSeed(of: cloud.key, in: store); remoteSeeds[cloud] = seed; (views[mac], views[cloud]) = (nil, view); machineLink.forget(view); view.rehome(onto: host, seed: seed) // the remote start reads the seed
        wire(view.model, key: cloud.key, machine: cloud.machine); wireRemote(view.model, tabKey: cloud); track(cloud.key, in: store, machine: cloud.machine); onPageBuilt?(cloud.key); return true
    }
    /// A page of another machine's chat (tab `tabKey`): never pooled as this Mac's spare (its host is that machine's); its folder list and machine share ask that machine.
    func wireRemote(_ model: AgentPaneModel, tabKey: AgentTabKey) {
        (model.neverPooled, model.remoteChat) = (true, true)
        model.onListRemoteProjects = { [weak self] query in
            guard let self else { return [] }; let listed = remoteFoldersScoped?(resolvedRemoteKey(tabKey)) ?? [], machine = await remoteMachineFoldersScoped?(resolvedRemoteKey(tabKey)) ?? []; let folders = AgentRemoteStartFolders(listed: listed, machine: machine).merged
            guard let query = query?.lowercased(), !query.isEmpty else { return folders }; return folders.filter { $0.lowercased().contains(query) }
        }
        model.onShareMachineWithMe = { [weak self] in guard let self, let shareMachineWithMeScoped else { return .refused(code: "unavailable", message: CloudShareStrings.notCloudMachine) }; return await shareMachineWithMeScoped(resolvedRemoteKey(tabKey)) }
    }

    /// A prewarmed new tab page (NewTabSparePool): loaded, rendered and
    /// connected before any tab exists; ``open(in:of:session:seed:newTab:spare:linked:adopt:idempotencyKey:)`` adopts it.
    func makeSpare(_ page: AgentPaneNewTab) -> AgentPaneView? {
        guard let view = makeView(AgentPaneModel(host: host, attentionTabs: attentionTabs, newTab: page)) else { return nil }
        standaloneViews.add(view)
        return view
    }

    /// Tab `key`'s callbacks on its page's model. Each resolves the tab's current id when it
    /// runs, so a page made under a provisional id keeps working under the store's.
    func wire(_ model: AgentPaneModel, key provisional: String, machine: String? = nil) {
        let scoped = AgentTabKey(machine: machine ?? tabKey(provisional).machine, key: provisional)
        model.onSessionChange = { [weak self] session in
            guard let self else { return }
            let key = resolve(provisional, machine: scoped.machine)
            let scopedKey = AgentTabKey(machine: scoped.machine, key: key)
            newTabPages[scopedKey] = nil
            views[scopedKey]?.applyTheme() // now the agent chat surface (R55)
            // The first session is the outside chat's resume; a later switch shows another chat,
            // so the tab no longer answers for the outside chat it adopted (cmux://agent links).
            if let shown = sessions[scopedKey], shown != session { adoptions = adoptions.filter { $0.value != scopedKey.relaunchKeyCandidates[0] } }
            let switched = sessions[scopedKey] != session
            sessions[scopedKey] = session
            if switched { onTabSession() }
            if let wait = firstSessionWaits.removeValue(forKey: key) ?? firstSessionWaits.removeValue(forKey: provisional) { wait(session) }
            // Another machine's store keeps its own record of the session: its daemon bound it at
            // the start, so no bind goes from here (cx-k21v). Its git reads go there (``gitLink``).
            if bindsHere(key, machine: scoped.machine) { sendSession(session, for: key, machine: scoped.machine) }
        }
        model.onSessionHarness = { [weak self] session in self.map { $0.sendSession(session, for: $0.resolve(provisional, machine: scoped.machine), machine: scoped.machine) } }
        model.onTryAnotherApproach = { [weak self] throughSeq, session in
            guard let self, let operation = self.tryAnotherApproach else { throw AgentPaneHostError.timedOut }
            return try await operation(self.resolve(provisional, machine: scoped.machine), session, throughSeq)
        }
        model.onCloudTurnRewind = { [weak self] request, session in
            guard let self, let host = self.cloudTurnRewind else { throw AgentPaneHostError.timedOut }
            return try await host.run(chat: self.resolve(provisional, machine: scoped.machine), session: session, request: request)
        }
        model.onCloudFolderAdd = { [weak self] session in
            guard let self, let add = self.cloudFolderAdd else { throw AgentPaneHostError.timedOut }
            return try await add(self.resolve(provisional, machine: scoped.machine), session)
        }
        unsentDrafts.wire(model, machine: { scoped.machine }) { [weak self] in self?.resolve(provisional, machine: scoped.machine) ?? provisional }
        model.onOpenTab = { [weak self] request in
            BenchSpans.mark("bridge.tab.open")
            guard let self else { return }
            let key = resolve(provisional, machine: scoped.machine)
            // A Cloud v2 chat's Cloud browser (AgentPaneOpenTabMachine): beside the chat, its localhost the machine's.
            if let machine = request.machine {
                openMachineBrowser?(AgentTabKey(machine: scoped.machine, key: key), machine, request.text)
                return
            }
            (newTabPages[AgentTabKey(machine: scoped.machine, key: key)]?.handler ?? blankChatHandler?(AgentTabKey(machine: scoped.machine, key: key)))?.open(key, request)
        }
        model.onRunAttach = { [weak self] request in guard let self, let runAttachScoped else { throw AgentPaneHostError.timedOut }; try await runAttachScoped(self.resolvedKey(scoped), request) }
        model.onTypeAhead = { [weak self] text in self.map { $0.pageHandler($0.resolve(provisional, machine: scoped.machine), machine: scoped.machine)?.typeAhead($0.resolve(provisional, machine: scoped.machine), text) } }
        model.onNewTabInputReady = { [weak self] token in self.map { let key = $0.resolvedKey(scoped); $0.newTabPages[key]?.handler.inputReady(key.key, token) } }
        model.onRememberNewTab = { [weak self, weak model] pick in
            if let model { AgentPaneNewTabFrame.shared.modelChanged(pick, by: model) }
            self?.pageHandler(self?.resolve(provisional, machine: scoped.machine) ?? provisional, machine: scoped.machine)?.remember(pick)
        }
        model.onEditNewTab = { [weak self] edit in self?.pageHandler(self?.resolve(provisional, machine: scoped.machine) ?? provisional, machine: scoped.machine)?.edit(edit) }
        model.onJump = { [weak self] target, id in self?.newTabPage(self?.resolve(provisional, machine: scoped.machine) ?? provisional, machine: scoped.machine)?.handler.jump(target, id) }
        model.onEditShortcut = { [weak self] kind in self?.newTabPage(self?.resolve(provisional, machine: scoped.machine) ?? provisional, machine: scoped.machine)?.handler.editShortcut(kind) }
        model.onNewTabToolbarMenu = { [weak self] in self.flatMap { let key = $0.resolve(provisional, machine: scoped.machine); return $0.newTabPage(key, machine: scoped.machine)?.handler.toolbarMenu(key) } }
        model.machineLink = machineLink
        model.onRunAction = { [weak self] id, arguments in
            guard let self, let registry = actionRegistry else { return .notRun }
            return ScreenShareAction(localMachineID: MachineRegistry.localID, showsInApp: CmuxSignInOffer.signInReasons.contains).runPageAction(registry: registry, id: id, arguments: arguments, machine: scoped.machine, target: { if id == "machine.reconnect" { return self.remoteMachineID(of: provisional, machine: scoped.machine).map { ActionTargetRef(kind: .machine, id: $0) } }; return ActionTargetRef(kind: .tab, id: self.resolve(provisional, machine: scoped.machine)) }, screenShare: { self.shareScreen(of: self.resolvedKey(scoped), session: arguments["session"]) })
        }
        model.onShareOp = { [weak self] op, session in guard let self else { return nil }; return await shareOp?(resolve(provisional, machine: scoped.machine), op, session) }
        wireHeader(model, key: provisional, machine: scoped.machine)
        model.onBrowseProject = { [weak self] in
            guard let self, let handler = newTabPages[self.resolvedKey(scoped)]?.handler ?? blankChatHandler?(self.resolvedKey(scoped)) else { return nil }
            return await handler.browseProject()
        }
        model.onListProjects = { [weak self] query in
            guard let self, let handler = newTabPages[self.resolvedKey(scoped)]?.handler ?? blankChatHandler?(self.resolvedKey(scoped)) else { return [] }
            return await handler.listProjects(query)
        }
        model.onOpenChat = { [weak self] key in
            guard let self else { return }
            // From a New Tab page the chat takes that tab; elsewhere it opens through Open Chat.
            let page = resolve(provisional, machine: scoped.machine)
            if isNewTabPage(page), let openHere = pageChats.openHere { openHere(key, page) } else { pageChats.open?(key) }
        }
        model.onOpenChatInTerminal = { [weak self] key in self?.pageChats.openInTerminal?(key) }
        model.onWatchChat = { [weak self] key in self?.pageChats.watch?(key) }
        model.onChatsPage = { [weak self] query in
            let answer = await self?.pageChats.page?(query)
            // A New Tab page on screen gives the frame of the list it draws now.
            if let self, let view = views[self.resolvedKey(scoped)], view.model.newTab != nil, let host = view.superview { AgentPaneNewTabFrame.shared.capture(view, in: host) }
            return answer
        }
        model.onAppAction = { [weak self] id, shown in
            guard let self else { return }
            newTabPages[resolvedKey(scoped)]?.handler.action(id, shown)
        }
        model.onCheckpointAvailability = { [weak self] _ in self?.publishCheckpointAvailability() }
        model.onGit = { [weak self] request in
            guard let self, let link = self.gitLinkScoped?(self.resolvedKey(scoped)) else { throw AgentPaneGitFailure.notConnected }
            return try await link.read(request)
        }
        // Commits and pushes run on the session's machine; the model refuses a session whose folder is not local.
        model.onGitWrite = { [weak self] request, cwd in
            guard let self, let link = self.gitLinkScoped?(self.resolvedKey(scoped)) else { throw AgentPaneGitFailure.notConnected }
            return try await link.write(request, in: cwd)
        }
        wireAgentFolder(model, key: provisional, machine: scoped.machine)
        wireAgentReply(model, key: provisional, machine: scoped.machine)
        model.onUpload = { [weak self] in
            guard let self else { return nil }
            return uploader?(resolve(provisional, machine: scoped.machine))
        }
        model.onUploadStage = { [weak self] in
            guard let self else { return nil }
            return uploadStager?(resolve(provisional, machine: scoped.machine))
        }
        model.onLocalPaths = { [weak self] in
            guard let self else { return false }
            return localPaths?(resolve(provisional, machine: scoped.machine)) ?? false
        }
    }

    /// A pane view on this store's page and host, with the shared pushes.
    private func makeView(_ model: AgentPaneModel) -> AgentPaneView? {
        AgentPaneNewTabFrame.shared.pageMade(model)
        model.linkScheme = linkScheme
        (model.readAloud, model.cloudMachines, model.remoteControl, model.transport.peerApprover) = (readAloud, cloudMachines, remoteControl, peerApprover)
        guard let source, let view = AgentPaneView(model: model, source: source, renderRate: renderRate, pageHost: AgentPaneTunables.pageHost.value || AgentPaneTunables.chromium.value, shared: paneShared) else { return nil }
        DebugTimings.markLaunch("agent_pane.view_created")
        livePages.made(view)
        view.customization = customization.current
        model.onIMessage = { [weak self, weak view] action in
            guard let view, let handler = self?.imessage else { return AgentPaneReply.failure(code: "unavailable", message: "unavailable") }
            return await handler(action, view)
        }
        view.shortcuts = shortcuts
        pageSettings.apply(to: view)
        // A New Tab page draws its own first frame: no native loading mark (Lawrence 2026-10-10,
        // React-only New Tab). Chat panes keep it.
        if model.newTab != nil { view.showsLoadingState = false } else { model.whenPainted { [weak self] in self?.launchImages.pictures?.pagePainted() } } // a chat's first paint saves its picture (AgentLaunchPictures)
        pageChats.seed(view)
        wireAgentAvatars(model, view: view)
        model.onComposerSetting = { [weak pageSettings] path, show in try await pageSettings?.setComposer(path, show) }
        model.onDisplaySetting = { [weak pageSettings] path, value in try await pageSettings?.setDisplay(path, value) }
        customization.start()
        return view
    }

    func existingView(_ key: String, machine: String? = nil) -> AgentPaneView? { if !frontedChats.isEmpty, let front = frontedChats.front(of: tabKey(key, machine: machine)) { return views[front.tab] }; return machine == nil && !views.hasKey(answering: key, aliases: aliases) ? nil : views[tabKey(key, machine: machine)] }

    func newTabPage(_ key: String, machine: String? = nil) -> (page: AgentPaneNewTab, handler: NewTabPageHandler)? {
        let scoped = tabKey(key, machine: machine)
        return newTabPages[scoped]
    }
    /// The New Tab page's handler, else a chat tab's (a chat's picks are remembered too, cx-q5x6r).
    func pageHandler(_ key: String, machine: String? = nil) -> NewTabPageHandler? {
        let scoped = tabKey(key, machine: machine)
        return newTabPages[scoped]?.handler ?? blankChatHandler?(scoped)
    }

    /// The tab still shows the new tab page (it has not become a chat).
    func isNewTabPage(_ key: String, machine: String? = nil) -> Bool { newTabPages[resolvedKey(tabKey(key, machine: machine))] != nil }

    /// Promotes an in-place New Tab composer tab into a live Agent Chat tab with zero reload.
    func promoteNewTabToChat(_ key: String, machine: String? = nil) {
        let scoped = resolvedKey(tabKey(key, machine: machine))
        guard newTabPages.removeValue(forKey: scoped) != nil else { return }
        views[scoped]?.model.leaveNewTab(); views[scoped]?.applyTheme(); onTabSession()
    }

    /// A chat outside any pane (onboarding's first task, Start Agent's panel), new or on `session`,
    /// on the same daemon and page as the tabs. The caller owns it and closes it.
    func standaloneView(seed: AgentPaneSeed, session: String? = nil) -> AgentPaneView? {
        guard let view = makeView(AgentPaneModel(host: host, attentionTabs: attentionTabs, sessionId: session, seed: AgentPaneSeedSource(seed))) else { return nil }
        standaloneViews.add(view)
        return view
    }

    /// True when this build has the agent page (bundled or dev server).
    var canHostChat: Bool { source != nil }

    /// Focus changes and the page's capability mirror update one registry fact.
    func setCheckpointFocus(_ key: String?) {
        checkpointFocusTab = key
        publishCheckpointAvailability()
    }
    private func publishCheckpointAvailability() {
        guard let registry = actionRegistry else { return }
        let available = checkpointFocusTab.flatMap { views[resolvedKey(tabKey($0))] }?.model.checkpointAvailable == true
        var next = registry.context
        if available { next.insert(.checkpointCaptureAvailable) }
        else { next.remove(.checkpointCaptureAvailable) }
        if next != registry.context { registry.context = next }
    }

    func stopCustomizationWhenUnused() { if views.isEmpty, standaloneViews.allObjects.isEmpty { customization.stop() } }
}
