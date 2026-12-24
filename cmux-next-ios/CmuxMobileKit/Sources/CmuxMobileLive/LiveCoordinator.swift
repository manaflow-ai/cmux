#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileArtifacts
import CmuxMobileBrowserStream
import CmuxMobileChief
import CmuxMobileDesign
import CmuxMobileFeed
import CmuxMobileModel
import CmuxMobileNotifications
import CmuxMobileTransport
import Foundation
import Observation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "live")
private let presenceLog = Logger(subsystem: "dev.cmux.mobile", category: "presence")

/// Wires the signed-in app to real data, from sign-in on (setup included):
/// registers this phone in the active team (the personal space
/// `personal-<userId>` when the account has no teams), keeps the team's Macs
/// live from presence, finds the account's Macs in every other team and the
/// personal space (`GET /v1/me/macs`) and moves to the one where a Mac is,
/// holds a link to the selected online Mac over the Settings transport, and
/// feeds the daemon's workspaces, acpmux chats, the Feed and Chief from that
/// link.
@MainActor
@Observable
public final class LiveCoordinator {
    public internal(set) var banner: ConnectionBannerState?
    public private(set) var registeredTeamID: String?
    public private(set) var presenceConnected = false
    public internal(set) var chiefStatus: String?
    /// Pairing with the linked Mac (verify/phone-approvals.md): the Mac asks the
    /// user the first time; Allow then signs with the approval key.
    public internal(set) var pairingState: LinkPairing.State = .idle
    /// Where each linked Mac stands on this phone (every Mac's, not only the focused one's):
    /// setup's Connect your Mac waits until one of the team's Macs allows the phone. No entry
    /// while a Mac's link is still coming up.
    public internal(set) var macAccess: [String: MacAccess] = [:]
    /// The last time the phone moved to another team because one of the
    /// account's Macs is there (the shell shows a toast).
    public private(set) var followed: Followed?

    /// A move to the team where the account's Mac is.
    public struct Followed: Equatable, Sendable {
        public let serial: Int
        public let teamID: String
        public let teamName: String
        public let macName: String
    }

    /// Called after a move to another team (persists the Stack selection).
    @ObservationIgnored public var onFollow: ((String) -> Void)?
    /// A Mac left the account (removed here or on another device), after
    /// the store forgot it: screens showing one of its workspaces close.
    @ObservationIgnored public var onMacRemoved: ((String) -> Void)?
    /// A terminal tab drew output on a Mac (tab id, Mac id), or (nil tab) any
    /// of that Mac's may have (`WorkspaceSync.onTerminalOutput`).
    @ObservationIgnored public var onTerminalOutput: (@MainActor (String?, String) -> Void)?

    /// One session per Mac this phone links (`MacLinkPolicy`): each has its
    /// own link, workspace list, chats and Feed items, so two Macs work at
    /// once (PROTOCOL.md "One link per Mac").
    private(set) var sessions: [String: MacSession] = [:]
    /// The focused Mac: the one the person chose last (remembered per team),
    /// else the first online one. Its link drives the banner and Chief.
    public internal(set) var focusedMacID: String?
    /// Stands in for the focused session while there is none (never dials).
    @ObservationIgnored let idleSession: MacSession
    /// Which Macs keep a link (lazy, idle teardown, at most `maxLinks`).
    @ObservationIgnored public var linkPolicy = MacLinkPolicy()
    /// The Macs whose data is on screen (nil: every Mac). Until the shell
    /// says, none: only the focused Mac dials at launch (lazy links).
    @ObservationIgnored var showingMacs: Set<String>? = []
    /// When each Mac was last on screen (or focused).
    @ObservationIgnored var lastShown: [String: ContinuousClock.Instant] = [:]
    /// Terminal tabs of a Mac whose session closed (another team's list loaded, the
    /// policy closed it) while their pages stay on screen: the Mac's next session
    /// takes them back, so they reattach on its link and follow its state instead of
    /// waiting on a session that is gone (one live state per Mac).
    @ObservationIgnored var parkedTerminals: [String: [MacSession.WeakTerminal]] = [:]
    @ObservationIgnored var expiryTask: Task<Void, Never>?
    /// The transport settings every link dials with.
    @ObservationIgnored private var transport: CmuxMobileTransport.TransportKind
    @ObservationIgnored private var relayOnly: Bool
    @ObservationIgnored private var blockUDP: Bool
    @ObservationIgnored private let dialer: any MacLinkDialer
    @ObservationIgnored let feedStore: FeedStore
    /// Whether the Feed shows (``FeedGate``, read live; a test names it). While it is hidden
    /// nothing reads what only the Feed shows: its saved copy on disk (read at sign-in), finished
    /// turns' cards and their whole replies (`LiveFeed.cards`), and the Mac app's own Feed
    /// requests (`MacNeedsYouFeed`, asked on each link). Asks and terminal agents' events still
    /// reach `feedStore`: Workspaces' Needs-you marks, a notification's answer and voice mode
    /// read them there.
    @ObservationIgnored let feedOverride: Bool?
    var feedEnabled: Bool { feedOverride ?? FeedGate.isEnabled() }

    /// One Mac's answer about this phone (verify/phone-approvals.md).
    public enum MacAccess: Equatable, Sendable {
        /// The Mac shows "Allow … to connect?" for this phone.
        case asking
        /// The Mac serves this phone: it allowed it (now or before), or it predates pairing.
        case allowed
        /// The Mac's person refused this phone.
        case refused
        /// Pairing failed for another reason (no answer in time, a changed Mac key, rate
        /// limited): a sentence for the person, and whether asking again on this link can help.
        case failed(String, canRetry: Bool)

        /// What a link's pairing state says; nil while it asks again (or before it served:
        /// a Mac that serves without pairing is allowed once it serves).
        public init?(_ pairing: LinkPairing.State) {
            switch pairing {
            case .waiting, .waitingAfterNewKeys: self = .asking
            case .paired: self = .allowed
            case .denied: self = .refused
            case .failed(let reason): self = .failed(reason, canRetry: reason != LinkPairing.identityChanged)
            case .idle, .held: return nil
            }
        }

        /// The Mac's refusal `error` (not "denied") said as a whole sentence for Connect your Mac.
        /// `LinkPairing.refusalText` is a fragment that follows "Pairing failed: ".
        public static func failure(_ error: LinkError) -> MacAccess {
            // Asking again re-asks the Mac's Allow prompt, so the person asks when they are at the Mac.
            switch error.code {
            case "timeout":
                // retry-prompt-ok: re-asks the Mac's Allow prompt (a side effect on the Mac)
                .failed(String(localized: "Nobody answered on the Mac in time. Try again, then click Allow there."), canRetry: true)
            case "rate_limited":
                // retry-prompt-ok: re-asks the Mac's Allow prompt (a side effect on the Mac)
                .failed(String(localized: "The Mac asked about this \(CmuxMobileDevice.name) a moment ago. Wait a minute, then try again."), canRetry: true)
            case "busy":
                .failed(String(localized: "The Mac is already asking about this \(CmuxMobileDevice.name). Look for cmux on your Mac."), canRetry: true)
            case "unavailable":
                // retry-prompt-ok: re-asks the Mac's Allow prompt (a side effect on the Mac)
                .failed(String(localized: "The Mac isn't ready to pair yet. Try again in a moment."), canRetry: true)
            // The same proof fails again on any link: only removing the Mac in Settings helps.
            case "mac_identity_changed":
                .failed(LinkPairing.identityChanged, canRetry: false)
            // Asking again on this link can't change these (`LinkPairing.retryDelay`): another
            // host answered, or the exchange was malformed. No Try Again.
            case "bad_mac_proof", "wrong_mac", "bad_request", "unpaired":
                .failed(String(localized: "This Mac didn't prove it's yours, so this \(CmuxMobileDevice.name) won't connect to it. Check that cmux is up to date on your Mac."),
                        canRetry: false)
            default:
                .failed(error.errorDescription ?? LinkPairing.pairingFailed, canRetry: true)
            }
        }
    }

    /// Why the phone has no answer from a Mac it dials: the link can't reach it, or the
    /// account's session ended (nothing redials until the person signs in again).
    public enum LinkTrouble: Equatable, Sendable {
        case unreachable
        case signedOut
    }

    /// The active team's online Macs this phone links now (the owner's own, one build per
    /// computer, at most `linkPolicy.maxLinks`): the ones setup's Connect your Mac asks to
    /// allow this phone. A Mac past the cap has no link, so nothing could answer for it.
    public var ownOnlineMacs: [MacDevice] {
        guard let team = store.activeTeam else { return [] }
        return listedMacs(team).filter { $0.isOnline && isLinked(macID: $0.id) }
    }

    /// Why the phone can't reach the Mac now, for Connect your Mac (instead of "Connecting…").
    /// Unreachable: a dial failed since the link last connected. That stays true through the
    /// redials (`.connecting` between the backoff waits), so the row and its Try Again don't
    /// flicker away while the link keeps trying. Nil: connecting for the first time, or connected.
    public func linkTrouble(macID: String) -> LinkTrouble? {
        guard let link = sessions[macID]?.link, link.target != nil else { return nil }
        if link.phase == .signedOut { return .signedOut }
        return !link.phase.isConnected && link.lastFailure != nil ? .unreachable : nil
    }

    /// Setup's Continue: Home opens on a Mac that allowed this phone. The focused Mac stays
    /// when it did; otherwise the first allowed one by name (the page's order) takes the focus.
    public func focusAllowedMac() {
        if let focusedMacID, macAccess[focusedMacID] == .allowed { return }
        guard let mac = ownOnlineMacs.filter({ macAccess[$0.id] == .allowed }).min(by: { $0.name < $1.name }) else { return }
        select(macID: mac.id)
    }

    /// The focused Mac's session, else the idle stand-in.
    var focused: MacSession { focusedMacID.flatMap { sessions[$0] } ?? idleSession }
    /// The focused Mac's link (status, Settings, the shell's link target).
    public var link: LinkController { focused.link }
    /// The focused Mac's workspace sync.
    public var workspaces: WorkspaceSync { focused.workspaces }
    /// The focused Mac's acpmux client.
    public var acpmux: AcpmuxHub { focused.acpmux }
    /// This phone's APNs registration (the token goes on the link device id).
    public let push = PushRegistration.shared
    /// Whether the service could include a TURN relay in `GET /v1/ice` (nil
    /// before the first look). Without one, WebRTC outside the Mac's network
    /// may fail, and the app says so.
    public internal(set) var relayAvailable: Bool?
    /// The focused Mac's theme and wallpaper for the chrome (ask-87d30da8e5).
    @ObservationIgnored let appearance = MacAppearanceFeed()
    /// The focused Mac's Feed source.
    public var feed: LiveFeed { focused.feed }
    /// The focused Mac's terminal agents' events in the Feed.
    public var terminalFeed: TerminalFeed { focused.terminalFeed }

    @ObservationIgnored let store: AppStore
    @ObservationIgnored let api: LiveAPI
    @ObservationIgnored let identity: DeviceIdentity
    #if DEBUG
    /// This phone's device ids for the account (link, then presence): the ids a Mac lists the phone by.
    /// DEBUG only: the dogfood readiness receipt is its one reader.
    public var deviceIDs: [String] { [identity.link, identity.presence] }
    #endif
    /// Where `identity` and the pairing keys are kept (the Keychain; memory in tests).
    @ObservationIgnored let secrets: any DeviceSecretStore
    @ObservationIgnored let userID: String
    @ObservationIgnored let deviceName: String
    /// The phone's keys; nil (tests, mock) skips pairing.
    @ObservationIgnored let pairing: LinkPairing?
    @ObservationIgnored let clock: any Clock<Duration>
    /// The most Workspaces' pull to refresh waits for one Mac's list (``refreshWorkspaces()``): the
    /// pull's wheel shows for at most 2 s after the finger lifts (`ListPullToRefresh.longestHoldAfterLift`),
    /// so a longer wait shows nothing more. The list carries on after it and shows when it answers.
    @ObservationIgnored var workspacesPullWait: Duration = .seconds(2)
    /// `clock`'s now, for the instants kept beside its sleeps (link idle times, link down since).
    @ObservationIgnored let instants: ClockInstants
    @ObservationIgnored private var presence: PresenceListener?
    /// A link started a dial (``PresenceListener/dialing()``).
    func linkDialStarted() { presence?.dialing() }
    @ObservationIgnored private(set) var isBackgrounded = false
    /// When the scene last went to the background, on ``instants`` (the production clock is
    /// `ContinuousClock`, which counts the time iOS kept the process suspended).
    @ObservationIgnored private(set) var backgroundedAt: ContinuousClock.Instant?
    /// Macs whose link a background wake used since (``refreshChief(within:)``), and when it was
    /// parked again: that link was alive then, whatever the time in the background.
    @ObservationIgnored var parkedAt: [String: ContinuousClock.Instant] = [:]
    /// ``willEnterForeground()`` already did what ``foreground()`` does for this return.
    @ObservationIgnored private var returnedEarly = false
    /// Major connectivity incidents of a cmux team account, for the team's Slack (PROTOCOL.md
    /// "Connectivity incidents"); idle for everyone else.
    @ObservationIgnored let incidents: ConnectivityIncidentReporter
    @ObservationIgnored private var teamTask: Task<Void, Never>?
    @ObservationIgnored var bannerTask: Task<Void, Never>?
    /// Looks at the Macs' header lines again when a redial's quiet ends (``updateLinkStatus()``).
    @ObservationIgnored var linkStatusTask: Task<Void, Never>?
    /// Per Mac: a dropped list waiting out the shared quiet bound before it says "Offline" (`holdOffline`).
    @ObservationIgnored var offlineHolds: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var everConnected = false
    /// Macs a link was connected to: a failed redial to one says
    /// "Reconnecting", not "Can't reach" (the link keeps retrying).
    @ObservationIgnored var connectedMacIDs: Set<String> = []
    /// The acpmux session (and Mac) each cached chat store was built for (nil: unbound).
    /// `provisional`: built before the Mac's tree listed the tab (a relaunch, a link still
    /// coming up), from the session the phone kept, or loading; rebuilt once the tree comes,
    /// whatever it says.
    @ObservationIgnored var sourcedSessions: [String: (tabID: String, macID: String, session: String?, provisional: Bool)] = [:]
    /// Where agent chats keep their newest records on this phone (each Mac's acpmux sources use it).
    @ObservationIgnored public var transcriptCache: AgentTranscriptCache? = .standard
    /// The terminal tabs opened lately, by durable terminal id: a relaunch attaches the tab it
    /// restores from it before the Mac's list is read (`terminalSession(tabID:programName:macID:)`).
    @ObservationIgnored public var keptTerminals: KeptTerminals = .standard
    /// Where each open chat's older pages are kept ahead (`ChatPagePrefetcher`); nil keeps none
    /// (tests, and after sign-out).
    @ObservationIgnored public var pageCache: AgentChatPageCache? = .standard
    /// Each Mac's last agent catalog (its agents, models, effort levels, modes), so a new chat's
    /// picker shows the Mac's choices at once while the Mac is asked again (``newChatChoices``).
    @ObservationIgnored public var catalogCache: AgentCatalogCache? = .standard
    /// Each Mac's New Agent Chat trio for the buttons that start one, seeded from ``catalogCache``
    /// when the Mac's session is made, then from every catalog the Mac answers. Nil: kept nowhere (tests).
    @ObservationIgnored public var newChatTrios: NewChatTrios? = .shared
    /// Macs whose harness list is being read again after `_acpmux/harnesses_changed`.
    @ObservationIgnored var trioReads: Set<String> = []
    /// Where each Mac's chat list is kept across relaunches (`AcpmuxHub+ListDisk.swift`): a launch
    /// follows the list from the last run's position instead of reading it whole. Nil: not kept.
    @ObservationIgnored public var chatListDisk: AcpmuxListDisk? = .standard
    /// The session each provisional chat's kept records name, once read from disk
    /// (``PendingAgentSource``): the rebuild opens it even if the cache's memory let the entry go.
    @ObservationIgnored var keptSessionIDs: [String: String] = [:]
    /// The account was deleted: sign-out keeps nothing of it.
    @ObservationIgnored public internal(set) var accountDeleted = false
    /// Signed out: nothing more is saved for the account.
    @ObservationIgnored var stopped = false
    /// "Remove This iPhone from My Macs" is running.
    @ObservationIgnored var removalRunning = false
    /// How many times this phone was removed from its Macs (tests).
    @ObservationIgnored public internal(set) var removedFromMacsCount = 0
    /// The Mac's Chief on this phone: it runs on its Mac's link.
    @ObservationIgnored let chief: ChiefSession
    @ObservationIgnored var chiefLive = false
    /// The Mac whose link Chief runs on.
    @ObservationIgnored var chiefMacID: String?
    /// The Mac Chief belongs to (``chiefHome()``): its link carries Chief while it is up, and its
    /// conversation as this phone keeps it shows while it is not.
    @ObservationIgnored public internal(set) var chiefHomeID: String?
    /// The link Chief runs (or is starting) on.
    @ObservationIgnored var chiefLink: ObjectIdentifier?
    /// A `startChief` is opening the channel (Try Again does not start a second one).
    @ObservationIgnored var chiefStarting = false
    /// Looks at the account's Macs in every team (`/me/macs`) on `clock`.
    @ObservationIgnored let discovery: MacDiscoveryPoll
    /// Follows the phone's network (Wi-Fi, cellular, airplane mode).
    @ObservationIgnored private var networkTask: Task<Void, Never>?
    /// The account's Macs that were online at the last look (nil before the first).
    @ObservationIgnored private var previouslyOnline: Set<String>?
    /// The account's own Macs at the last discovery (nil before the first):
    /// one that drops out of the list was removed elsewhere.
    @ObservationIgnored private var discoveredMacIDs: Set<String>?
    /// Macs removed from this phone, against answers already on their way.
    @ObservationIgnored private var removedMacs = RemovedMacs()
    /// A team the user picked in the sidebar: discovery leaves it while it is empty.
    @ObservationIgnored private var pinnedTeamID: String?
    /// What this account last saw (restored at launch, saved as it changes).
    @ObservationIgnored private let snapshots: LiveSnapshotStore
    /// Where each Mac's line keeps what it learned of its paging (the app's own; a test's its own).
    @ObservationIgnored let pagesRecord: WorkspacePagesRecord
    @ObservationIgnored private var snapshot: LiveSnapshot?
    @ObservationIgnored private var snapshotSavePending = false
    /// The save a busy Mac's row changes wait for (`scheduleSnapshotSave(paced:)`), and when the last one ran.
    @ObservationIgnored private var pacedSnapshotSave: Task<Void, Never>?
    @ObservationIgnored private var lastSnapshotSave: ContinuousClock.Instant?
    /// The least time between two saves that only rows changing in place ask for. A Mac with 40
    /// working agents publishes rows 20 to 60 times a second, and each save encodes every row of
    /// the Mac (up to 5,000) and writes its files: one save a frame kept a core and the flash busy
    /// for a cache only the next launch reads.
    static let snapshotSavePace: Duration = .seconds(2)
    /// Reads the cached rows past each Mac's first screen, after launch (`restoreRest`).
    @ObservationIgnored private var restTask: Task<Void, Never>?
    #if DEBUG
    /// Test-only (compiled out of Release): the Mac the end-of-task hand-off names
    /// (`CMUX_MOBILE_FOCUS_MAC`, cmux-next-ios/scripts/review.sh), remembered as its team's pick once
    /// that team's Macs list it, so the phone focuses the tagged build and not another build of the
    /// same computer. It only picks a Mac, as a tap in the Macs list does: the Mac still decides pairing.
    @ObservationIgnored public var dogfoodFocusMacID: String?
    #endif
    /// The team whose registration, Macs and presence are running or done.
    @ObservationIgnored private var startedTeamID: String?
    /// The team the Feed's items came from. Feed items carry no Mac, so on a switch they
    /// go (the new team's Macs fill it on connect): an old team's ask answered here went to
    /// the new team's Mac and failed, or reached the wrong one.
    @ObservationIgnored private var feedTeamID: String?
    @ObservationIgnored var feedSavePending = false
    /// The Feed's answers (`FeedStore.actions` is weak: this keeps them alive).
    @ObservationIgnored var feedActions: MultiMacFeedActions?
    /// How long a connected Mac may take to send its workspace list before
    /// the list says it could not load them (with Retry), instead of a
    /// skeleton that never ends. Each try of a rebind gets it too (`rebindWorkspaces`).
    static let workspacesDeadline: Duration = .seconds(10)
    /// How many `workspacesDeadline` windows in a row may bring nothing of the list while the link
    /// itself still carries frames from the Mac (`armWorkspacesDeadline`): a minute in all.
    static let workspacesQuietWindows = 6
    /// What the Mac's status line says when the list did not come by `workspacesDeadline`.
    static let workspacesLate = "the Mac didn't send its workspaces"
    /// How long a link must have no route before its return binds a list whose tries ran out
    /// (`workspacesLinkBack`): a network switch, not a path monitor's flicker.
    static let noPathDrop: Duration = .seconds(3)
    /// The list's deadline after each word that cmux on the Mac is still starting (`macStarting`): the Mac
    /// host's own stall bound (120 s, `daemon_ready.rs` `STALL`) and a margin for the link.
    static let macStartingDeadline: Duration = .seconds(135)

    /// The personal space id for a user (PROTOCOL.md "Personal space").
    public static func personalTeamID(userID: String) -> String { "personal-\(userID)" }

    public init(
        store: AppStore,
        api: LiveAPI,
        identity: DeviceIdentity,
        userID: String,
        deviceName: String,
        transport: CmuxMobileTransport.TransportKind,
        relayOnly: Bool = false,
        blockUDP: Bool = false,
        dialer: any MacLinkDialer,
        feedStore: FeedStore = .shared,
        chief: ChiefSession = .shared,
        keys: PhoneKeys? = nil,
        snapshots: LiveSnapshotStore = .standard,
        pagesRecord: WorkspacePagesRecord = .standard,
        secrets: any DeviceSecretStore = KeychainSecretStore(),
        readMarks: FeedReadMarks? = nil,
        pins: MacPins? = nil,
        push: PushKeys? = nil,
        clock: any Clock<Duration> = ContinuousClock(),
        watchesConnectivity: Bool = true,
        feedOverride: Bool? = nil
    ) {
        self.feedOverride = feedOverride
        // The init's own copy: `feedEnabled` reads self, which is not whole yet.
        let feedShown = feedOverride ?? FeedGate.isEnabled()
        self.secrets = secrets
        ConnectTimeline.shared.mark("coordinator_start")
        self.snapshots = snapshots
        self.chief = chief
        self.pagesRecord = pagesRecord
        self.store = store
        self.api = api
        self.identity = identity
        self.userID = userID
        self.deviceName = deviceName
        pairing = keys.map {
            LinkPairing(keys: $0, phoneID: identity.link, name: deviceName, pins: pins ?? .forAccount(userID), push: push)
        }
        self.clock = clock
        instants = ClockInstants(clock)
        discovery = MacDiscoveryPoll(clock: clock)
        self.transport = transport
        self.relayOnly = relayOnly
        self.blockUDP = blockUDP
        self.dialer = dialer
        let apiForIncidents = api
        // A headless coordinator (a notification reply on a cold background launch) never watches: its
        // reporter has no file, so it neither sends nor recovers the app's own open incidents.
        // The connection ledger runs for everyone (the uplink decides what is sent); the reporter feeds it
        // the same events and its one foreground tick. Instants and sleeps share the injected clock.
        let ledgerInstants = ClockInstants(clock)
        let reachabilityCheck = ConnectivityIncidentReporter.liveCheck(serviceBase: api.baseURL)
        incidents = ConnectivityIncidentReporter(
            file: watchesConnectivity ? ConnectivityIncidentReporter.file(account: userID) : nil, clock: clock,
            watches: watchesConnectivity,
            ledger: watchesConnectivity ? ConnectionLedgerRecorder(now: ledgerInstants.now, check: reachabilityCheck) : nil,
            check: reachabilityCheck,
            send: { incident, simulations, app in
                try await apiForIncidents.reportConnectivityIncident(incident, simulations: simulations, app: app)
            })
        incidents.simulations = Self.simulations(relayOnly: relayOnly, blockUDP: blockUDP)
        self.feedStore = feedStore
        let apiForLink = api
        idleSession = MacSession(
            macID: "", name: "", link: LinkController(transport: transport, dialer: dialer, clock: clock,
                                                     accessToken: { try await apiForLink.accessToken($0) }),
            deviceID: identity.link, deviceName: deviceName, feedStore: feedStore, feedOverride: feedOverride)
        // The default Chief is the account's Cloud Chief (same sign-in);
        // the Mac Chief below stays reachable beside it.
        // In the same build space as the mobile service (a dev build's own cloud data).
        ChiefSources.shared.start(userID: userID, config: .current(buildSpace: api.buildSpace)) { try await apiForLink.accessToken($0) }
        // The Feed as this phone last saw it; the Mac's history merges in on connect. While the
        // Feed is hidden (FeedGate) none of it is read or kept.
        let archive: FeedArchive? = feedShown ? FeedArchive.forAccount(userID) : nil
        feedStore.useReadMarks(readMarks ?? .forAccount(userID))
        // Events past the Feed's window wait on disk while the app runs, not in memory. While the
        // Feed is hidden no spill is set up: rows past the window (only asks reach the store then)
        // are dropped, nothing goes to disk.
        feedStore.useSpill(feedShown ? .inCaches("feed", scope: userID) : nil)
        feedStore.replaceAll(archive?.load() ?? [])
        // Every Feed write of a display frame (ledger reads, tree changes, Needs You sets from
        // each Mac, answers) shares one derived pass: a busy Mac sends many a frame.
        feedStore.derivedScheduler = NextDisplayFrame.schedule
        feedStore.onItemsChange = { [weak self] items in
            if let archive { self?.scheduleFeedSave(archive) }
            for session in self?.sessions.values ?? [:].values { session.terminalFeed.itemsChanged(items) }
        }
        // While the reader is deep (MEM-CAP) a live event changes the Feed's newest, not its window. Only
        // with the Feed shown: hidden, there is no archive and no spill to read deep from.
        if let archive { feedStore.onHeadChange = { [weak self] in self?.scheduleFeedSave(archive) } }
        let feedActions = MultiMacFeedActions(coordinator: self)
        self.feedActions = feedActions
        feedStore.actions = feedActions
        feedStore.syncState = .connecting
        store.workspaces = []
        store.resetGroupEdits()
        store.tracksMacData = true
        store.macData = [:]
        store.macConnection = [:]
        store.macStarts = MacStarts()
        store.macLinkReport = [:]
        store.teamDataState = .loading
        serveLinkReports()
        // A workspace's tabs this phone's disk could not give back: each Mac lists whole again.
        WorkspacePayloads.shared.onLost { [weak self] in
            Task { @MainActor in
                guard let self, !self.stopped else { return }
                for session in self.sessions.values where session.workspaces.isBound {
                    Task { await session.workspaces.listWhole() }
                }
            }
        }
        AgentSessionDirectory.shared.newChatPicker = { [weak self] macID, harness in
            guard self != nil, !macID.isEmpty else { return nil }
            let read: NewChatPicker.Read = { [weak self] in
                guard let self else { return LiveCoordinator.noChoices() }
                return self.newChatChoices(macID: macID, harness: { harness })
            }
            return NewChatPicker(read: read)
        }
        serveMacStarts()
        AgentSessionDirectory.shared.accountID = { [weak self] in self?.userID }
        AgentSessionDirectory.shared.makeSource = { [weak self] summary in
            guard let self else { return DisconnectedAgentSource(summary: summary) }
            // The tab's own Mac (tab ids repeat across Macs); a chat of a Mac
            // whose link is closed opens it, and is rebuilt once its tree lists the tab.
            let owner = self.session(tabID: summary.id, macID: summary.macID.isEmpty ? nil : summary.macID)
            if !summary.macID.isEmpty, owner?.link.target == nil { self.touch(summary.macID) }
            var scoped = summary
            scoped.accountID = self.userID
            // A terminal tab's chat face names its acpmux session itself (Toggle Terminal and Chat).
            if let owner, let session = summary.acpmuxSessionID {
                return self.agentSource(owner, session: session, summary: scoped)
            }
            let key = AgentSessionDirectory.key(id: summary.id, macID: summary.macID)
            // A tab of a workspace this phone is still creating (New Task, New Agent Chat): the Mac
            // is starting its chat, which opens under the Mac's own tab id once listed. It loads
            // meanwhile; it has not "not started".
            if self.store.pendingWorkspaceIDs.contains(where: { self.store.workspace(id: $0)?.tabStubs.contains { $0.id == summary.id } == true }) {
                return StartingAgentSource(summary: scoped)
            }
            // The Mac's tree has not come yet (a relaunch, the link still opening): the tab is not
            // known to be unbound. Its kept session opens at once (and catches up when the link
            // comes); with none kept, the chat loads instead of saying it hasn't started.
            if let owner, owner.tree == nil {
                let keptKey = AgentTranscriptCache.key(accountID: scoped.accountID, macID: summary.macID, tabID: summary.id)
                // The kept session from memory, else the chat's small head file in this turn (no
                // "Loading chat…" first frame for a chat this phone holds).
                if let keptKey, let keptSession = self.transcriptCache?.cached(keptKey)?.sessionID ?? self.keptSessionIDs[key]
                    ?? self.transcriptCache?.firstScreen(keptKey)?.sessionID {
                    self.sourcedSessions[key] = (tabID: summary.id, macID: summary.macID, session: keptSession, provisional: true)
                    return self.agentSource(owner, session: keptSession, summary: scoped)
                }
                self.sourcedSessions[key] = (tabID: summary.id, macID: summary.macID, session: nil, provisional: true)
                return PendingAgentSource(summary: scoped, cache: self.transcriptCache, keptKey: keptKey) { [weak self, weak owner] sessionID in
                    // Its kept records are read: the chat opens on its session's source.
                    guard self?.sourcedSessions[key]?.provisional == true, let owner, owner.tree == nil else { return }
                    self?.keptSessionIDs[key] = sessionID
                    self?.sourcedSessions[key] = nil
                    AgentSessionDirectory.shared.invalidate(id: summary.id, macID: summary.macID)
                }
            }
            let session = owner?.tree?.agentTabs[summary.id]?.session
            self.sourcedSessions[key] = (tabID: summary.id, macID: summary.macID, session: session, provisional: false)
            guard let owner, let session else {
                return self.startOnSendSource(owner, summary: scoped, macName: owner?.name ?? self.link.target?.name)
            }
            return self.agentSource(owner, session: session, summary: scoped)
        }
        restoreSnapshot()
        // Which chat each terminal agent shows, read now: an offline relaunch opens on its kept turns.
        if let kept = transcriptCache?.terminalChats { Task { await kept.load() } }
        watchNetwork()
    }

    /// An agent tab with no session yet: the phone's first message starts it on the tab's Mac
    /// (``StartOnSendAgentSource``). With no known Mac (its link never came) the start waits for one.
    private func startOnSendSource(_ owner: MacSession?, summary: AgentSessionSummary, macName: String?) -> StartOnSendAgentSource {
        let tabID = summary.id
        // The chat opened: the link and its agents warm now, so the first send asks no handshake.
        if !summary.macID.isEmpty { touch(summary.macID) }
        let macID = owner?.macID ?? summary.macID
        // The agent the tab's first message starts: the Mac's record of the tab's, read at each
        // ask (the tree may list it later), never the phone's stand-in name for a tab with none.
        let tabHarness: @MainActor () -> String? = { [weak owner] in owner?.tree?.agentTabs[tabID]?.harness }
        // The source, once made: its picker names the harness whose choices the start applies.
        let made = StartOnSendSourceRef()
        let startWith: @MainActor (Bool, AgentChatStart) async throws -> AppTabStartResult = { [weak self, weak owner] homeConfirmed, picks in
            guard let owner, self?.sessions[owner.macID] === owner else { return .offline }
            let shown: AgentHarnessChoice? = made.source?.picker?.choices?.harness
            // The composer's folder chip before the first message chose this folder: it wins over
            // the tab's own (the Mac's folder chip on a new chat does the same).
            return try await owner.creation.startAppTab(tabID: tabID, macID: owner.macID, cwd: summary.cwd,
                                                        homeConfirmed: homeConfirmed, picks: picks, choice: shown,
                                                        chosenFolder: made.source?.chosenFolder)
        }
        // The composer's picker before the first message: the Mac's own choices for the tab's agent.
        var choices: NewChatPicker.Read?
        if !macID.isEmpty {
            choices = { [weak self] in
                guard let self else { return LiveCoordinator.noChoices() }
                return self.newChatChoices(macID: macID, folder: summary.cwd, harness: tabHarness)
            }
        }
        var hooks = StartOnSendAgentSource.Hooks(
            startWith: startWith,
            sessionSource: { [weak self, weak owner] session in
                guard let self, let owner else { return nil }
                return self.agentSource(owner, session: session, summary: summary)
            },
            waitForMac: { [weak self, weak owner] in
                if let macID = owner?.macID ?? (macID.isEmpty ? nil : macID) { self?.touch(macID) }
                guard let owner else {
                    try? await Task.sleep(for: .seconds(3))
                    return false
                }
                let ready = await owner.acpmux.waitUntilReady(timeout: .seconds(30), clock: ContinuousClock())
                if !owner.creation.canManage(on: owner.macID) { try? await Task.sleep(for: .seconds(1)) }
                return ready && owner.creation.canManage(on: owner.macID)
            },
            choices: choices,
            trust: { [weak owner] cwd, homeConfirmed in
                guard let owner else { throw LinkError(code: "offline", message: "Not connected to the Mac") }
                try await owner.creation.trustAppTabFolder(cwd, tabID: tabID, macID: owner.macID, homeConfirmed: homeConfirmed)
            },
            markedUntrusted: { [weak owner] cwd in
                // A read that fails asks the question, as before; the Mac records the answer.
                guard let owner else { return false }
                return await owner.creation.appTabFolderMarkedUntrusted(cwd, tabID: tabID, macID: owner.macID)
            })
        // `agent-session-start` takes any folder as its `cwd` (the daemon checks home and trust and
        // asks through the chat), so the folder chip shows on every tab the phone starts.
        hooks.choosesFolder = true
        // Read at Send from the Mac's daemon (`identify`), never the host's `version` list, which
        // names no daemon feature: that read made every current Mac say "Update cmux" (2026-12-04).
        let source = StartOnSendAgentSource(summary: summary, macName: macName, supported: { [weak owner] in
            owner.map { $0.creation.mayStartAppTab(on: $0.macID) } ?? true
        }, hooks: hooks)
        made.source = source
        return source
    }

    /// `_acpmux/harnesses_changed` from `macID`: its `newChatTrio` when the note has one (kept with the
    /// Mac's catalog on disk too, for the next launch), else the harness list read again (its trio
    /// goes through `trioRead`). One read per Mac at a time.
    func harnessesChanged(_ params: JSONValue, macID: String, account: String) {
        if let trio = AgentCatalog.newChatTrio(params["newChatTrio"]) {
            newChatTrios?.note(trio: trio, mac: macID)
            if var kept = catalogCache?.entry(account: account, mac: macID)?.catalog, kept.newChatTrio != trio {
                kept.newChatTrio = trio
                catalogCache?.save(kept, account: account, mac: macID)
            }
            return
        }
        guard trioReads.insert(macID).inserted, let owner = sessions[macID] else { return }
        Task { @MainActor [weak self] in
            defer { self?.trioReads.remove(macID) }
            _ = try? await owner.creation.agentCatalog(on: macID, models: false)
        }
    }

    /// No choices: the coordinator is gone.
    static func noChoices() -> (kept: AgentNewChatChoices?, answers: AsyncStream<AgentNewChatChoices?>) {
        (nil, AsyncStream<AgentNewChatChoices?> { $0.finish() })
    }

    /// The Mac's choices for a new chat of `harness` (nil: the Mac's default agent): the catalog this
    /// phone kept for that Mac, at once, then the Mac's own answer (`_acpmux/harnesses` and
    /// `_acpmux/models`, read once the Mac's agents are ready), which the cache keeps for the next
    /// new chat. Never a list of the phone's own: a Mac that never answered gives none.
    func newChatChoices(macID: String, folder: String? = nil, harness: @escaping @MainActor () -> String?)
        -> (kept: AgentNewChatChoices?, answers: AsyncStream<AgentNewChatChoices?>) {
        let account = userID
        // The Mac's last picks in the chat's own folder come first (``AgentNewChatChoices``).
        let folder = folder.flatMap { $0.hasPrefix("/") ? $0 : nil }
        let kept = catalogCache?.entry(account: account, mac: macID).flatMap {
            AgentNewChatChoices(catalog: $0.catalog, harness: harness(), folder: folder)
        }
        let (answers, continuation) = AsyncStream<AgentNewChatChoices?>.makeStream()
        touch(macID)
        let task = Task { @MainActor [weak self] in
            defer { continuation.finish() }
            guard let self, let owner = self.sessions[macID] else {
                continuation.yield(nil)
                return
            }
            let asked = ContinuousClock.now
            do {
                let catalog = try await owner.creation.agentCatalog(on: macID)
                let ms = Int(asked.duration(to: .now) / .milliseconds(1))
                log.notice("new chat choices from the Mac in \(ms, privacy: .public) ms (kept: \(kept != nil, privacy: .public))")
                continuation.yield(AgentNewChatChoices(catalog: catalog, harness: harness(), folder: folder))
            } catch {
                log.error("new chat choices: the catalog read failed: \(UserFacingError.message(error), privacy: .public)")
                continuation.yield(nil)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return (kept, answers)
    }

    /// The Mac's acpmux source for `session`; one that drops a kept copy too old to catch up from
    /// gets its chat's store built again (``AcpmuxSessionSource/onReset``).
    private func agentSource(_ owner: MacSession, session: String, summary: AgentSessionSummary) -> AcpmuxSessionSource {
        let source = owner.acpmux.source(sessionID: session, summary: summary)
        source.onReset = { AgentSessionDirectory.shared.invalidate(id: summary.id, macID: summary.macID) }
        return source
    }

    // MARK: Network changes

    #if DEBUG
    private static var networkProbeStarted = false

    /// DEBUG: launched with `CMUX_MOBILE_NETWORK_PROBE=roam` (or `loss`, no roam),
    /// measure a simulated network change once, `CMUX_MOBILE_NETWORK_PROBE_DELAY`
    /// seconds (default 3) after the first link comes up, and log the result
    /// as `network_probe {json}`.
    func runNetworkProbeIfAsked(_ link: any MacLink) {
        guard !Self.networkProbeStarted, let mode = ProcessInfo.processInfo.environment["CMUX_MOBILE_NETWORK_PROBE"],
              let probing = link as? any NetworkChangeProbing else { return }
        Self.networkProbeStarted = true
        let roam = mode != "loss"
        let delay = Double(ProcessInfo.processInfo.environment["CMUX_MOBILE_NETWORK_PROBE_DELAY"] ?? "") ?? 3
        let clock = clock
        Task.detached {
            try? await clock.sleep(for: .seconds(delay))
            log.notice("network_probe start roam=\(roam, privacy: .public)")
            let result = await probing.networkChangeProbe(roam: roam, windowMillis: roam ? 3000 : 20000)
            log.notice("network_probe \(result, privacy: .public)")
        }
    }
    #endif

    private func watchNetwork() {
        let monitor = NetworkPathMonitor()
        networkTask = Task { [weak self] in
            for await event in monitor.events {
                guard let self else { return }
                self.networkPathChanged(event)
            }
        }
    }

    /// The phone moved to another network or lost it: links roam in place
    /// (no redial), presence reconnects.
    func networkPathChanged(_ event: NetworkPathEvent) {
        switch event {
        case .lost:
            log.notice("network lost")
            incidents.network(nil)
            ConnectTimeline.shared.mark("network_lost")
            // The offline banner and the Workspaces page's offline wording (CMUX-49).
            if !store.isOffline { store.isOffline = true }
        case .changed(let path):
            log.notice("network changed: \(path, privacy: .public)")
            incidents.network(Self.networkKind(path))
            if store.isOffline { store.isOffline = false }
            presence?.kick()
            discovery.wake()
            guard let teamID = registeredTeamID else { return }
            // Every link roams in place (one signaling socket carries them all);
            // one controller asks the dialer, the others only redial a failed link.
            focused.link.networkChanged(baseURL: api.baseURL, teamID: teamID, deviceID: identity.link)
            for session in sessions.values where session !== focused {
                session.link.send(.networkChanged)
            }
        }
    }

    // MARK: Warm start

    /// Launch with a snapshot: show the space, its Macs and their last-known
    /// workspaces (marked cached), warm the signaling socket, and dial the
    /// Mac this phone last reached, all before Stack's team list or the
    /// service's Mac list answers. Registration, Macs and presence start at
    /// once in the background and correct anything that changed.
    ///
    /// Only each Mac's first screen of rows is read here, on the way to the first frame: a Mac
    /// with 5,000 cached workspaces paints as fast as one with 20 (`workspaces_cold_paint_from_cache`
    /// in cmux-next-ios/design/instant-perf.md). The rest is read off the main thread and joins
    /// below them (`restoreRest`).
    private func restoreSnapshot() {
        guard let snapshot = snapshots.loadFirstScreen(accountID: userID) else { return }
        self.snapshot = snapshot
        store.teams = [Team(id: snapshot.teamID, name: snapshot.teamName, macs: snapshot.macs)]
        store.activeTeamID = snapshot.teamID
        var workspaces: [Workspace] = []
        var total = 0
        for mac in snapshot.macs {
            guard let saved = snapshot.workspaces[mac.id] else { continue }
            workspaces += saved.workspaces
            total += saved.total
            // Rows already in the Feed at launch whose tab closed before the app last saw the Mac
            // go before it answers (the Mac's own tree then judges every row).
            feedStore.setOpenTabs(FeedOpenTabs(workspaces: saved.workspaces, complete: false), macID: mac.id)
            store.handleMacData(.restored(count: saved.total, savedAt: saved.savedAt), macID: mac.id)
        }
        store.workspaces = workspaces
        store.teamDataState = .loaded
        ConnectTimeline.shared.mark("snapshot_restored", detail: "\(workspaces.count) of \(total) workspaces")
        if snapshot.workspaces.values.contains(where: { !$0.isComplete }) {
            let snapshots = snapshots
            let userID = userID
            restTask = Task { [weak self] in
                let rest = await snapshots.loadRest(snapshot, accountID: userID)
                self?.restoreRest(rest)
            }
        }
        // The link device was registered in this space when the snapshot was
        // saved (registration is an upsert and survives), so the socket and
        // the dial need not wait for it.
        registeredTeamID = snapshot.teamID
        idleSession.link.prewarm(baseURL: api.baseURL, teamID: snapshot.teamID, deviceID: identity.link)
        retarget()
        // Launch dials the focused Mac now, whatever the snapshot last heard from
        // presence: a cached "offline" waits for a real dial to say so.
        if let focusedMacID { sessions[focusedMacID]?.link.send(.open) }
        startedTeamID = snapshot.teamID
        feedTeamID = snapshot.teamID
        teamTask = Task { [weak self] in await self?.startTeam(snapshot.teamID, warm: true) }
    }

    /// The rest of the cached rows, read after the first screen: each Mac still showing exactly
    /// the rows restored at launch gets its whole cached list. The new rows sort below the
    /// first screen's (the head holds the list's first rows), so nothing on screen moves. A Mac
    /// that answered since (or went live and dropped again) keeps what it has.
    func restoreRest(_ rest: [String: LiveSnapshot.MacWorkspaces]) {
        restTask = nil
        guard !stopped else { return }
        var added = 0
        for (macID, list) in rest {
            guard let current = snapshot?.workspaces[macID], !current.isComplete, current.tailToken == list.tailToken,
                  current.savedAt == list.savedAt else { continue }
            snapshot?.workspaces[macID] = list
            guard store.macData[macID]?.source == .cache(savedAt: list.savedAt) else { continue }
            store.replaceWorkspaces(macID: macID, with: list.workspaces)
            feedStore.setOpenTabs(FeedOpenTabs(workspaces: list.workspaces, complete: false), macID: macID)
            if list.total != current.total { store.handleMacData(.restored(count: list.total, savedAt: list.savedAt), macID: macID) }
            added += list.workspaces.count - current.workspaces.count
        }
        ConnectTimeline.shared.mark("snapshot_rest_restored", detail: "\(added) workspaces")
    }

    /// Saves what the phone sees now (coalesced to one write per main-queue turn). `paced`: the
    /// caller is a busy Mac's rows changing in place, which saves at once when the last save is
    /// `snapshotSavePace` old, and otherwise once when it is (the newest rows, whatever came between).
    func scheduleSnapshotSave(paced: Bool = false) {
        if paced, let last = lastSnapshotSave {
            let since = ContinuousClock.now - last
            if since < Self.snapshotSavePace {
                guard pacedSnapshotSave == nil, !snapshotSavePending else { return }
                pacedSnapshotSave = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: Self.snapshotSavePace - since)
                    guard let self, !Task.isCancelled else { return }
                    pacedSnapshotSave = nil
                    saveSnapshot()
                }
                return
            }
        }
        guard !snapshotSavePending else { return }
        snapshotSavePending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            snapshotSavePending = false
            // This save holds everything the waiting one would.
            pacedSnapshotSave?.cancel()
            pacedSnapshotSave = nil
            saveSnapshot()
        }
    }

    private func saveSnapshot() {
        guard let active = store.activeTeam, registeredTeamID == active.id else { return }
        #if DEBUG
        // The stress bench's fake Mac is never saved: the next launch must not restore it.
        var team = active
        team.macs.removeAll { $0.id == PerfTools.benchMacID }
        #else
        let team = active
        #endif
        var saved = snapshot?.teamID == team.id ? snapshot?.workspaces ?? [:] : [:]
        let macIDs = Set(team.macs.map(\.id))
        saved = saved.filter { macIDs.contains($0.key) }
        // A Mac whose list is still coming in pages (`showsFirstRows`) is not saved: the next launch
        // would restore the part as its whole list.
        for mac in team.macs where store.macData[mac.id]?.source == .live && sessions[mac.id]?.showsFirstRows != true {
            saved[mac.id] = .init(workspaces: store.workspaces.filter { $0.macID == mac.id && !store.isPending($0.id) }, savedAt: Date())
        }
        let next = LiveSnapshot(teamID: team.id, teamName: team.name, macs: team.macs,
                                linkedMacID: focusedMacID ?? snapshot?.linkedMacID, workspaces: saved)
        guard next != snapshot else { return }
        snapshot = next
        lastSnapshotSave = .now
        snapshots.save(next, accountID: userID)
    }

    // MARK: Teams

    private var personal: AppStore.AccountTeam {
        AppStore.AccountTeam(id: Self.personalTeamID(userID: userID), name: "Personal")
    }

    /// Applies the account's teams (or the personal space) and starts the
    /// active one. The personal space stays listed next to Stack teams while
    /// one of the account's Macs is in it. Starts Mac discovery.
    public func applyAccountTeams(_ teams: [AppStore.AccountTeam], selectedID: String?) {
        var list = teams.isEmpty ? [personal] : teams
        let keepsPersonal = store.activeTeamID == personal.id || store.teams.contains(where: { $0.id == personal.id && !$0.macs.isEmpty })
        if !teams.isEmpty, keepsPersonal { list.append(personal) }
        // A team the phone already shows (picked, or followed to a Mac) stays active.
        let keep = list.contains { $0.id == store.activeTeamID } ? store.activeTeamID : selectedID
        store.applyLiveTeams(list, selectedID: keep)
        activeTeamChanged()
        for team in list { loadPrefs(team.id) }
        discovery.start { [weak self] in await self?.lookForMacs() }
    }

    /// The user chose their personal space (setup's "Choose a space"): it
    /// joins the list if it wasn't there and becomes the active space.
    public func selectPersonal() {
        if !store.teams.contains(where: { $0.id == personal.id }) {
            let list = store.teams.map { AppStore.AccountTeam(id: $0.id, name: $0.name) } + [personal]
            store.applyLiveTeams(list, selectedID: personal.id)
        }
        store.selectTeam(personal.id)
        activeTeamChanged(byUser: true)
    }

    /// Call after `store.selectTeam`: re-registers, reloads Macs, re-targets
    /// the link. `byUser` marks a sidebar pick, which discovery respects.
    public func activeTeamChanged(byUser: Bool = false) {
        let teamID = store.activeTeamID
        if byUser { pinnedTeamID = teamID }
        guard !teamID.isEmpty, teamID != registeredTeamID, teamID != startedTeamID else { return }
        startedTeamID = teamID
        if let feedTeamID, feedTeamID != teamID { feedStore.replaceAll([]) }
        feedTeamID = teamID
        teamTask?.cancel()
        presence?.stop()
        presence = nil
        registeredTeamID = nil
        store.teamDataState = .loading
        closeAllSessions()
        teamTask = Task { [weak self] in await self?.startTeam(teamID) }
    }

    /// Registers both device ids, then loads the Macs and starts presence.
    /// `warm`: the link is already dialing in this team from the snapshot,
    /// so nothing on screen is reset while this runs.
    private func startTeam(_ teamID: String, warm: Bool = false) async {
        do {
            // One round trip: both registrations, this team's Macs and the account's Macs.
            let asked = removedMacs.mark
            if let boot = try await api.bootstrap(teamID: teamID, devices: [
                (identity.link, "phone", deviceName), (identity.presence, "phone", "\(deviceName) (presence)"),
            ]) {
                ConnectTimeline.shared.mark("registered", detail: "bootstrap")
                guard !Task.isCancelled, store.activeTeamID == teamID else { return }
                if !warm { idleSession.link.prewarm(baseURL: api.baseURL, teamID: teamID, deviceID: identity.link) }
                registeredTeamID = teamID
                push.attach(api: api, deviceID: identity.link)
                checkRelay()
                ConnectTimeline.shared.mark("macs_loaded", detail: "\(boot.macs.count)")
                ConnectTimeline.shared.updateLaunchFacts { $0.pairedMacs = boot.macs.count }
                applyMacs(boot.macs, teamID: teamID, askedAt: asked)
                store.teamDataState = .loaded
                if let mine = boot.myMacs { applyDiscovered(mine, askedAt: asked) }
                startPresence(teamID)
                return
            }
            // A service before 0.8.0: the separate calls, both registrations at once.
            async let linkDevice: Void = api.registerDevice(id: identity.link, kind: "phone", name: deviceName, teamID: teamID)
            async let presenceDevice: Void = api.registerDevice(id: identity.presence, kind: "phone", name: "\(deviceName) (presence)", teamID: teamID)
            try await linkDevice
            if !warm {
                // The link device is registered: warm its socket while the rest loads.
                idleSession.link.prewarm(baseURL: api.baseURL, teamID: teamID, deviceID: identity.link)
            }
            try await presenceDevice
            ConnectTimeline.shared.mark("registered")
            guard !Task.isCancelled, store.activeTeamID == teamID else { return }
            registeredTeamID = teamID
            push.attach(api: api, deviceID: identity.link)
            checkRelay()
            let askedForMacs = removedMacs.mark
            let macs = try await api.macs(teamID: teamID)
            guard !Task.isCancelled, store.activeTeamID == teamID else { return }
            ConnectTimeline.shared.mark("macs_loaded", detail: "\(macs.count)")
            ConnectTimeline.shared.updateLaunchFacts { $0.pairedMacs = macs.count }
            applyMacs(macs, teamID: teamID, askedAt: askedForMacs)
            store.teamDataState = .loaded
            log.info("team \(teamID, privacy: .private) registered, \(macs.count, privacy: .public) Macs")
            startPresence(teamID)
        } catch {
            guard !Task.isCancelled else { return }
            log.error("team start failed: \(String(describing: error), privacy: .public)")
            // Failed either way: a warm start's cached rows stay on screen
            // (WorkspacesLaunchState keeps them and says they are the last known);
            // the retry below catches up.
            store.teamDataState = .failed
            // Try again on its own (the list's Retry also works).
            do { try await clock.sleep(for: .seconds(5)) } catch { return }
            guard store.activeTeamID == teamID, registeredTeamID == nil || warm else { return }
            await startTeam(teamID, warm: warm)
        }
    }

    private func startPresence(_ teamID: String) {
        let listener = PresenceListener(api: api, teamID: teamID, deviceID: identity.presence, clock: clock) { [weak self] update in
            self?.presenceUpdate(update, teamID: teamID)
        }
        listener.backgrounded = isBackgrounded
        presence = listener
        listener.start()
    }

    /// Retry after a failed team load (the Workspaces Retry button).
    public func retry() {
        registeredTeamID = nil
        startedTeamID = nil
        activeTeamChanged()
    }

    private func presenceUpdate(_ update: PresenceListener.Update, teamID: String) {
        guard store.activeTeamID == teamID else { return }
        switch update {
        case .connected(let connected):
            if presenceConnected != connected { presenceLog.info("presence socket connected=\(connected, privacy: .public)") }
            presenceConnected = connected
        case .snapshot(let macs):
            let online = macs.filter(\.online).count
            let quiet = macs.filter { $0.awake == false }.count
            presenceLog.info("presence list macs=\(macs.count, privacy: .public) online=\(online, privacy: .public) quiet=\(quiet, privacy: .public)")
            applyMacs(macs, teamID: teamID, askedAt: removedMacs.mark)
        case .mac(let mac) where mac.removed == true:
            forgetMac(mac.deviceId)
        case .mac(let mac):
            // A Mac came or went: discovery looks now (another team's Mac to follow, or the
            // fast wait again) instead of at its backed-off cadence.
            discovery.wake()
            incidents.macPresence(macID: mac.deviceId, online: mac.livenessInput.online, awake: mac.livenessInput.awake)
            var current = store.teams.first { $0.id == teamID }?.macs ?? []
            let known = current.first { $0.id == mac.deviceId }
            // A Worker that predates machine ids sends none: keep the one the list had. A
            // presence frame names no owner; the caller's hub carries only the caller's own
            // Macs (0.10.0), so a Mac new to the list is the caller's.
            let owner = othersMacs.contains(mac.deviceId) ? known?.ownerUserID : (known?.ownerUserID ?? userID)
            // An online Mac that said it sleeps is asleep (``MacPresenceReading``): nothing dials it.
            let reading = mac.reading
            let device = MacDevice(id: mac.deviceId, name: mac.name, isOnline: reading.isOnline, lastSeenAt: mac.lastSeenOrOfflineDate,
                                   ownerUserID: owner, machineID: mac.machineId ?? known?.machineID,
                                   offlineReason: reading.offlineReason)
            if let index = current.firstIndex(where: { $0.id == mac.deviceId }) { current[index] = device } else { current.append(device) }
            store.setMacs(current, teamID: teamID)
            noteStandby([mac])
            let session = sessions[mac.deviceId]
            let generationBefore = session?.link.dialGeneration
            retarget()
            // The linked Mac's signaling socket is up (again): its host may
            // have restarted under the live link. Probe it now instead of at
            // the next heartbeat (termfix-r13 D2b), or dial now if waiting.
            // A frame that says the Mac went quiet probes a live link and dials
            // nothing (``LinkMachine/presenceEvent(online:awake:)``).
            // Only when retarget() did not just dial (a Mac back from offline):
            // a second dial at once would abandon the first, whose offer the
            // host may already be answering (r13 review).
            let linked = session.map { $0.link.target?.macID == mac.deviceId } ?? false
            let dialed = session.map { $0.link.dialGeneration != generationBefore } ?? false
            let event = linked && !dialed ? LinkMachine.presenceEvent(online: reading.isOnline, awake: mac.awake) : nil
            // One row per frame: a dial that starts with no cause in the log is read against these.
            let awake = mac.awake.map { $0 ? "true" : "false" } ?? "unknown"
            let reason = reading.offlineReason?.rawValue ?? "none"
            let sent = event?.logName ?? "none"
            presenceLog.info("presence frame linked=\(linked, privacy: .public) online=\(reading.isOnline, privacy: .public) awake=\(awake, privacy: .public) ping_age_ms=\(mac.lastPingAgeMs ?? -1, privacy: .public) reason=\(reason, privacy: .public) retarget_dialed=\(dialed, privacy: .public) event=\(sent, privacy: .public)")
            if let session, let event { session.link.send(event) }
        }
    }

    /// Macs registered by another member (a shared team): listed, never
    /// dialed. Protocol v1 admits only the Mac owner's own phones.
    @ObservationIgnored private var othersMacs: Set<String> = []

    /// A Mac its owner deleted (here or on another device): gone from every
    /// team with its cached workspaces and connection state. When the link
    /// was on it, the link moves to another Mac (or to none) at once, so
    /// nothing keeps saying "Connecting…" to a Mac that no longer exists.
    func forgetMac(_ id: String) {
        let linked = sessions[id]?.link.target != nil
        // Its link closes first, and its phase change must not write data for it back.
        closeSession(id)
        parkedTerminals[id] = nil
        // Its Feed rows' open-tab record goes too: a Mac added again under this id starts from a whole tree.
        feedStore.forgetOpenTabs(macID: id)
        // So does what the phone learned of its daemon's paging: a Mac added again is asked afresh.
        WorkspaceSync.forgetPages(macID: id, in: pagesRecord)
        // Its banner, pairing prompt and Chief go with it (retarget may focus another Mac).
        if focusedMacID == id { setFocus(nil) }
        lastShown[id] = nil
        let known = store.forgetMac(id)
        othersMacs.remove(id)
        discoveredMacIDs?.remove(id)
        previouslyOnline = previouslyOnline?.filter { !$0.hasPrefix("\(id)\u{0}") }
        if snapshot?.linkedMacID == id { snapshot?.linkedMacID = nil }
        retarget()
        scheduleSnapshotSave()
        if known || linked { onMacRemoved?(id) }
    }

    private func applyMacs(_ macs: [LiveAPI.Mac], teamID: String, askedAt: Int) {
        let macs = removedMacs.filter(macs, askedAt: askedAt, id: \.deviceId)
        for mac in macs {
            if let owner = mac.ownerUserId, owner != userID { othersMacs.insert(mac.deviceId) } else { othersMacs.remove(mac.deviceId) }
        }
        store.setMacs(macs.map { mac in
            let reading = mac.reading
            return MacDevice(id: mac.deviceId, name: mac.name, isOnline: reading.isOnline, lastSeenAt: mac.lastSeenOrOfflineDate,
                             ownerUserID: mac.ownerUserId, machineID: mac.machineId, offlineReason: reading.offlineReason)
        }, teamID: teamID)
        for mac in macs { incidents.macPresence(macID: mac.deviceId, online: mac.livenessInput.online, awake: mac.livenessInput.awake) }
        noteStandby(macs)
        #if DEBUG
        if let id = dogfoodFocusMacID, macs.contains(where: { $0.deviceId.lowercased() == id.lowercased() }) {
            UserDefaults.standard.set(id, forKey: "cmuxMobile.live.mac.\(teamID)")
            dogfoodFocusMacID = nil
        }
        #endif
        retarget()
        scheduleSnapshotSave()
    }

    /// Focuses the selected Mac (remembered per team), else the first online
    /// one, and holds a link to each Mac `linkPolicy` keeps.
    func retarget() {
        guard let team = store.activeTeam, registeredTeamID == team.id else { return }
        let remembered = UserDefaults.standard.string(forKey: "cmuxMobile.live.mac.\(team.id)")
            ?? (snapshot?.teamID == team.id ? snapshot?.linkedMacID : nil)
        // The remembered Mac (one this phone picked) is the team's picked Mac: it takes the focus.
        // Every build is listed on its own (``MacRoster``).
        store.setPickedMac(remembered, teamID: team.id)
        // A Mac this phone is linked to is there, whatever presence says for a moment.
        let linked = Set(sessions.filter { $0.value.link.phase.isConnected }.keys)
        let next = LinkMachine.target(in: listedMacs(store.activeTeam ?? team), remembered: remembered, current: focusedMacID,
                                      linked: linked)
        // The focused Mac's session exists before the focus moves to it.
        if let next { _ = session(for: next) }
        let focus = focusedMacID, home = chiefHomeID
        setFocus(next?.id)
        // A pick that left the focus where it was (the picked Mac already had it) still moves Chief.
        // Nothing else here touches Chief: with the same Mac as before, its link's serving opens it.
        if focusedMacID == focus, chiefHome() != home { chiefFollowsFocus() }
        applyLinks()
    }

    /// The Mac Chief belongs to now (``LinkMachine/chiefMac(current:picked:focused:listed:)``): the
    /// one the person picked for this team, else the one it is on, else the focused one.
    func chiefHome() -> String? {
        guard let team = store.activeTeam, registeredTeamID == team.id else {
            // The team's Macs are not read yet: Chief stays where it is, or takes the focus.
            if chiefHomeID == nil { chiefHomeID = focusedMacID }
            return chiefHomeID
        }
        chiefHomeID = LinkMachine.chiefMac(
            current: chiefHomeID, picked: UserDefaults.standard.string(forKey: "cmuxMobile.live.mac.\(team.id)"),
            focused: focusedMacID, listed: Set(listedMacs(team).map(\.id)))
        return chiefHomeID
    }

    /// The name of a listed Mac, for a Mac this phone holds no session for.
    func listedMacName(_ id: String) -> String? {
        guard let team = store.activeTeam else { return nil }
        return listedMacs(team).first { $0.id == id }?.name
    }

    /// The Macs the phone focuses and the screens list: the owner's own, each
    /// build as its own Mac (``MacRoster``).
    private func listedMacs(_ team: Team) -> [MacDevice] {
        #if DEBUG
        // The stress bench's fake Mac is rows only: never focused, never dialed.
        let macs = team.macs.filter { !othersMacs.contains($0.id) && $0.id != PerfTools.benchMacID }
        #else
        let macs = team.macs.filter { !othersMacs.contains($0.id) }
        #endif
        return MacRoster(macs, preferring: team.pickedMacID).visible
    }

    /// The Macs this phone may link: every listed one (each build is listed as its
    /// own Mac); ``MacLinkPolicy`` picks which of them hold a link.
    private func dialableMacs(_ team: Team) -> [MacDevice] {
        listedMacs(team)
    }

    /// The focused Mac changed: the last one stays linked while it is recent
    /// (`MacLinkPolicy.idleAfter`), and the banner, pairing and Chief follow.
    private func setFocus(_ macID: String?) {
        guard macID != focusedMacID else { return }
        if let old = focusedMacID { lastShown[old] = instants.now() }
        focusedMacID = macID
        appearance.focus(macID: macID)
        if let macID { lastShown[macID] = instants.now() }
        publishPairing()
        chiefFollowsFocus()
        ChiefComputer.shared.macChanged()
        phaseChanged(focused)
    }

    /// The focused Mac's link changed: when it is no longer up and presence calls the Mac offline,
    /// the focus is chosen again (``LinkMachine/focusFollowsPresenceAgain(_:linkConnected:)``).
    func refocusIfFocusedLinkLost(_ session: MacSession) {
        guard session.macID == focusedMacID, let team = store.activeTeam, registeredTeamID == team.id else { return }
        let macs = listedMacs(team)
        guard LinkMachine.focusFollowsPresenceAgain(macs.first { $0.id == session.macID },
                                                    linkConnected: session.link.phase.isConnected,
                                                    standby: session.link.holdsStandby) else { return }
        // Only for another Mac that is there: with none, the focus stays where it is (its status
        // says offline, and a dial of the last known Mac keeps its target).
        guard macs.contains(where: { $0.id != session.macID && ($0.isOnline || sessions[$0.id]?.link.phase.isConnected == true) }) else { return }
        log.info("the focused Mac's link is gone and presence says offline: choosing the focus again")
        retarget()
    }

    /// Opens a link to every Mac the policy keeps and closes the others.
    func applyLinks(_ dialable: [MacDevice]? = nil) {
        guard let team = store.activeTeam, registeredTeamID == team.id else { return }
        let macs = dialable ?? dialableMacs(team)
        let now = instants.now()
        // nil (Workspaces, the Feed): every listed Mac.
        var showing = showingMacs ?? Set(listedMacs(team).map(\.id))
        // Chief's Mac is on screen in the Chief tab whatever the focus is: its link is kept (and
        // dialed again when it is back), so Chief returns with it.
        if let home = chiefHomeID { showing.insert(home) }
        for id in showing { lastShown[id] = now }
        // A live link that presence briefly calls offline (a signaling reset) ranks as online:
        // the cap never closes it for that.
        let ranked = macs.map { mac -> MacDevice in
            guard !mac.isOnline, sessions[mac.id]?.link.phase.isConnected == true else { return mac }
            var live = mac
            live.isOnline = true
            return live
        }
        let decision = linkPolicy.decide(macs: ranked, focused: focusedMacID, showing: showing, lastShown: lastShown, now: now)
        for mac in macs where decision.linked.contains(mac.id) {
            let session = session(for: mac)
            session.name = mac.name
            session.link.send(.target(LinkMachine.Target(macID: mac.id, name: mac.name, isOnline: mac.isOnline)))
        }
        for (id, session) in sessions where !decision.linked.contains(id) && session.link.target != nil {
            log.info("link to \(session.name, privacy: .private) idle: closing it")
            session.link.send(.target(nil))
        }
        expiryTask?.cancel()
        expiryTask = nil
        if let expiry = decision.nextExpiry {
            let clock = clock
            let wait = max(expiry - now, .milliseconds(1))
            expiryTask = Task { [weak self] in
                do { try await clock.sleep(for: wait) } catch { return }
                self?.applyLinks()
            }
        }
    }

    /// The screens show these Macs' data now (the Workspaces list, the Feed,
    /// a workspace of one Mac); nil: every Mac. Macs no longer shown keep
    /// their links for `linkPolicy.idleAfter`, then close; a Mac shown again
    /// is dialed then (lazy links).
    public func showing(macIDs: Set<String>?) {
        guard macIDs != showingMacs else { return }
        let now = instants.now()
        for id in showingMacs ?? Set(sessions.keys) { lastShown[id] = now }
        showingMacs = macIDs
        applyLinks()
        askAgainOnOpen(macIDs)
    }

    /// The session for `mac`, made on first use with its own link.
    private func session(for mac: MacDevice) -> MacSession {
        if let session = sessions[mac.id] { return session }
        let apiForLink = api
        let controller = LinkController(transport: transport, relayOnly: relayOnly, blockUDP: blockUDP, dialer: dialer, clock: clock,
                                        accessToken: { try await apiForLink.accessToken($0) })
        if isBackgrounded { controller.send(.background) }
        let session = MacSession(macID: mac.id, name: mac.name, link: controller, deviceID: identity.link,
                                 deviceName: deviceName, feedStore: feedStore, feedOverride: feedOverride)
        session.workspaces.pagesRecord = pagesRecord
        session.acpmux.transcriptCache = transcriptCache
        if let chatListDisk, !userID.isEmpty { session.acpmux.keepList(in: chatListDisk, account: userID, mac: mac.id) }
        session.acpmux.pageCache = pageCache
        let macID = mac.id
        // Every whole catalog the Mac answers is kept for the next new chat's picker.
        let account = userID
        session.creation.catalogRead = { [weak self] macID, catalog in
            self?.catalogCache?.save(catalog, account: account, mac: macID)
        }
        session.creation.trioRead = { [weak self] macID, catalog in
            self?.newChatTrios?.note(catalog, mac: macID)
        }
        if let kept = catalogCache?.entry(account: account, mac: macID) {
            newChatTrios?.seed(kept.catalog, mac: macID)
        }
        // The person's trio changed on the Mac (a new chat, a new last pick): the note's own trio at
        // once; a note without one (another harness change) reads the harness list again. A note
        // never stands for the catalog: one with no `harnesses` empties nothing.
        session.acpmux.onHarnessesChanged = { [weak self] params in
            self?.harnessesChanged(params, macID: macID, account: account)
        }
        session.creation.keptCatalog = { [weak self] macID in self?.catalogCache?.entry(account: account, mac: macID)?.catalog }
        session.acpmux.onStall = { [weak self] in await self?.recoverAcpmuxChannel(macID: macID) }
        session.acpmux.onDown = { [weak self] in self?.keepAgentsConnected(macID: macID) }
        // A tab that opened on a chat the Mac no longer has shows nothing of it: it closes, as a
        // tab the Mac closed does (the chat's page goes back and says so).
        session.acpmux.onChatGone = { [weak self] sessionID, nothingShown in
            if nothingShown { self?.closeTabs(ofGoneChat: sessionID, macID: macID) }
        }
        wire(session)
        sessions[mac.id] = session
        if let parked = parkedTerminals.removeValue(forKey: mac.id) {
            // Their state follows this session's link from its first phase change.
            session.terminals = parked.filter { $0.session != nil }
        }
        return session
    }

    /// Closes every tab of `macID` bound to a chat its Mac said is gone (``AcpmuxHub/onChatGone``).
    /// The Mac's next list leaves them out, which is how a chat's page learns its tab closed.
    func closeTabs(ofGoneChat sessionID: String, macID: String) {
        guard let session = sessions[macID], let tree = session.tree else { return }
        for workspace in tree.workspaces {
            for tab in workspace.tabs where tree.agentTabs[tab.id]?.session == sessionID {
                Task { try? await session.creation.closeTab(tab, in: workspace) }
            }
        }
    }

    /// Closes a Mac's link and forgets its session.
    private func closeSession(_ id: String) {
        guard let session = sessions.removeValue(forKey: id) else { return }
        // Both marks clear with the session: its Mac goes (`forgetMac`), or every Mac's rows do
        // (`closeAllSessions`: another team, sign-out, stop). A part on screen here is named.
        if session.showsFirstRows || store.macListPartial.contains(id) {
            log.notice("session closed on a part: mac=\(id, privacy: .public) rows=\(self.store.workspaces.filter { $0.macID == id }.count, privacy: .public) phase=\(String(describing: self.store.macDataPhase(id)), privacy: .public) line=\(session.workspaces.daemon != nil, privacy: .public) first_rows=\(session.showsFirstRows, privacy: .public) stopped=\(self.stopped, privacy: .public)")
        }
        store.setMacListReading(false, macID: id)
        store.setMacListPartial(false, macID: id)
        let kept = session.terminals.filter { $0.session != nil }
        if !kept.isEmpty { parkedTerminals[id] = kept }
        session.pairingRetry?.cancel()
        session.agentsKeeper.stop()
        macAccess[id] = nil
        for relay in session.cloudChats.values { relay.retire() }
        session.cloudChats.removeAll()
        session.link.send(.target(nil))
        // Its data on screen is last-known now, and nothing says it is connected.
        if session.fedData { store.handleMacData(.disconnected(at: Date()), macID: id) }
        store.macConnection[id] = nil
        if store.macLinkStatus[id] != nil { store.macLinkStatus[id] = nil }
        store.macLinkDiagnostics[id] = nil
        session.offlineTask?.cancel()
        session.workspacesTimeout?.cancel()
        // Here, not only through the link's close (`linkChanged`): a Mac removed while its link
        // proves itself (a missed probe) holds that link as standby, and no close is said for it.
        endWorkspacesRebind(session)
        endWorkspacesRefusalRetry(session)
        store.setWorkspacesRefusal(nil, macID: id)
        session.acpmux.cancelWaiters()
        // Signed out: the unbind below ends each chat's link, which saves its kept copy; nothing
        // of the account may be written back after sign-out deleted it.
        if stopped {
            session.acpmux.transcriptCache = nil
            session.acpmux.stopKeepingList()
            session.acpmux.pageCache = nil
        }
        Task {
            await session.workspaces.unbind()
            await session.acpmux.bind(nil)
        }
    }

    /// Closes every link (another team, sign-out).
    private func closeAllSessions() {
        for id in Array(sessions.keys) { closeSession(id) }
        focusedMacID = nil
        // The chrome keeps the last Mac's theme (a device look, cached), and no link changes it now.
        appearance.focus(macID: nil)
        pairingState = .idle
        // Another team or signed out: Chief has no Mac.
        chiefHomeID = nil
        chiefOffline()
        lastShown = [:]
        expiryTask?.cancel()
        expiryTask = nil
        phaseChanged(idleSession)
    }

    /// Moves the focus to a Mac and remembers it for the team (the next
    /// launch focuses it first). Its link opens if it was not up; the other
    /// Macs keep theirs. Nothing changes for a Mac this phone may not dial.
    public func select(macID: String) {
        guard let team = store.activeTeam, canLink(macID: macID) else { return }
        UserDefaults.standard.set(macID, forKey: "cmuxMobile.live.mac.\(team.id)")
        retarget()
    }

    /// Whether this phone may dial the Mac: protocol v1 admits only the
    /// Mac owner's own phones, so a teammate's Mac is listed, never dialed.
    public func canLink(macID: String) -> Bool {
        !othersMacs.contains(macID)
    }

    // MARK: Discovery across spaces

    /// One discovery look; says whether the active team has an online Mac (the poll's cadence).
    private func lookForMacs() async -> Bool {
        await discoverOnce()
        return store.activeTeam?.macs.contains(where: \.isOnline) ?? false
    }

    /// One look at the account's Macs everywhere: shows each in its team and
    /// moves to the team of an online Mac while the active team has none.
    func discoverOnce() async {
        do {
            let asked = removedMacs.mark
            let macs = try await api.myMacs()
            guard !Task.isCancelled else { return }
            discoveryFailing = false
            applyDiscovered(macs, askedAt: asked)
        } catch {
            guard !Task.isCancelled else { return }
            log.error("Mac discovery failed: \(String(describing: error), privacy: .public)")
            dialLastKnownMac()
        }
    }

    /// Discovery has failed since it last answered (reset by its next answer).
    @ObservationIgnored private var discoveryFailing = false

    /// The service could not list the account's Macs (2026-12-09: `/v1/me/macs` answered 502
    /// `membership_unavailable` 48 times in 95 minutes of one phone's log). The Macs this phone
    /// already knows stay as they are, and the focused one is dialed once even if the last thing
    /// heard about it was "offline": that word may be as stale as the list, the link does not
    /// need the list, and the Mac itself decides whether this phone may connect. Once per run of
    /// failures: a dial that fails while presence says offline goes back to offline, no loop.
    private func dialLastKnownMac() {
        guard !discoveryFailing else { return }
        discoveryFailing = true
        guard let focusedMacID, canLink(macID: focusedMacID), let session = sessions[focusedMacID],
              session.link.phase == .macOffline else { return }
        log.info("discovery failed: dialing the last known Mac anyway")
        session.link.send(.open)
    }

    /// The account's Macs everywhere (`/me/macs`, or the bootstrap's copy): shows each in its
    /// team and moves to the team of an online Mac while the active team has none.
    private func applyDiscovered(_ macs: [LiveAPI.Mac], askedAt: Int) {
        let macs = removedMacs.filter(macs, askedAt: askedAt, id: \.deviceId)
        // An own Mac the last look listed and this one does not was removed
        // on another device (the Mac app's unpair, another phone).
        let ids = Set(macs.map(\.deviceId))
        for id in (discoveredMacIDs ?? []).subtracting(ids) { forgetMac(id) }
        discoveredMacIDs = ids
        let found = macs.compactMap { mac -> DiscoveredMac? in
            guard let teamID = mac.teamId else { return nil }
            let reading = mac.reading
            return DiscoveredMac(id: mac.deviceId, name: mac.name, isOnline: reading.isOnline, lastSeenAt: mac.lastSeenOrOfflineDate,
                                 teamID: teamID, ownerUserID: mac.ownerUserId ?? userID, machineID: mac.machineId,
                                 offlineReason: reading.offlineReason)
        }
        store.mergeDiscoveredMacs(found, personal: personal)
        for mac in macs { incidents.macPresence(macID: mac.deviceId, online: mac.livenessInput.online, awake: mac.livenessInput.awake) }
        if store.accountMacCount != found.count { store.accountMacCount = found.count }
        if let team = store.teamToFollow(found, previouslyOnline: previouslyOnline, pinnedTeamID: pinnedTeamID) {
            follow(team, macName: found.first { $0.teamID == team.id && $0.isOnline }?.name ?? "Your Mac")
        }
        previouslyOnline = Set(found.filter(\.isOnline).map(\.placement))
        retarget()
    }

    private func follow(_ team: Team, macName: String) {
        log.info("following \(macName, privacy: .private) to team \(team.id, privacy: .private)")
        store.selectTeam(team.id)
        activeTeamChanged()
        followed = Followed(serial: (followed?.serial ?? 0) + 1, teamID: team.id, teamName: team.name, macName: macName)
        onFollow?(team.id)
    }

    /// Looks once per team start whether the service has a TURN relay.
    private func checkRelay() {
        Task { [weak self] in
            guard let self else { return }
            if let ice = try? await self.api.ice() { self.relayAvailable = ice.turn ?? true }
        }
    }

    // MARK: Devices (Settings → Connection) and account

    /// Every Mac and phone of this account.
    public func myDevices() async throws -> [LiveAPI.Device] {
        try await api.myDevices()
    }

    /// This phone's own device ids (link and presence).
    public var ownDeviceIDs: Set<String> { [identity.link, identity.presence] }

    /// Deletes a device of this account; a Mac leaves every list at once.
    public func removeDevice(id: String) async throws {
        do {
            try await api.deleteDevice(id: id)
        } catch let failure as LiveAPI.Failure where failure.status == 404 {
            // Already gone (removed on another device): the outcome the user asked for.
        }
        removedMacs.removed(id)
        forgetMac(id)
        // Its identity pin goes too: a re-added Mac pins its key again.
        (pairing?.pins ?? .standard).forget(id)
        pairing?.push?.forget(mac: id)
    }

    /// Signs Chief question answers for the linked Mac with this phone's
    /// approval key; nil without pairing keys or a paired Mac.
    public func chiefAnswerSigner() -> ChiefAnswerSigner? {
        // Chief's Mac, which is the focused one unless the focus fell to another (``chiefHome()``).
        let owner = chiefHomeID.flatMap { sessions[$0] } ?? focused
        guard let pairing, let macID = owner.link.target?.macID, owner.pairingState == .paired else { return nil }
        return ChiefAnswerSigner(keys: pairing.keys, macDevice: macID, phoneID: pairing.phoneID)
    }

    /// Account deletion, first step: the service forgets the account's
    /// devices, push tokens and preferences.
    public func deleteAccountData() async throws {
        try await api.deleteMe()
        forgetThisPhone()
    }

    /// Where a notification's session lives: the agent tab bound to it, or
    /// the tab the Mac named. A push includes its Mac's identity, so resolve
    /// that Mac only; the same session or workspace ids on a different Mac
    /// must never open the wrong chat. Links without a Mac keep the global lookup.
    public func destination(sessionID: String?, workspaceID: String?, tabID: String?,
                            macID: String? = nil) -> AgentChatDestination? {
        if let sessionID {
            let found: LiveFeed.Place?
            if let macID {
                found = sessions[macID]?.place(sessionID: sessionID)
            } else {
                found = place(sessionID: sessionID)
            }
            if let found {
                return AgentChatDestination(workspaceID: found.workspaceID, tabID: found.tabID)
            }
        }
        guard let workspaceID, let tabID, let workspace = store.workspace(id: workspaceID),
              (macID == nil || workspace.macID == macID),
              workspace.tabs.contains(where: { $0.id == tabID }) else { return nil }
        return AgentChatDestination(workspaceID: workspaceID, tabID: tabID)
    }

    /// Sign-out: stops discovery, presence and the link.
    public func stop() {
        stopped = true
        restTask?.cancel()
        restTask = nil
        transcriptCache = nil
        pageCache = nil
        catalogCache = nil
        newChatTrios = nil
        chatListDisk = nil
        keptSessionIDs = [:]
        ChiefSources.shared.stop()
        incidents.stop()
        networkTask?.cancel()
        networkTask = nil
        linkStatusTask?.cancel()
        linkStatusTask = nil
        discovery.stop()
        teamTask?.cancel()
        presence?.stop()
        presence = nil
        registeredTeamID = nil
        startedTeamID = nil
        closeAllSessions()
        store.readLinkReports = nil
        store.macLinkReport = [:]
        let link = idleSession.link
        Task { await link.resetWarmState() }
    }

    /// Sign-out: forget every account's snapshot on this device.
    public static func forgetSnapshots(_ snapshots: LiveSnapshotStore = .standard) {
        snapshots.removeAll()
    }

    // MARK: Prefs and invites

    private func loadPrefs(_ teamID: String) {
        Task { [weak self] in
            guard let self, let appearance = try? await self.api.prefs(teamID: teamID).appearance else { return }
            self.store.setAppearance(appearance, for: teamID)
        }
    }

    /// Saves a team's color, emoji and background locally and with `PUT /prefs`.
    public func saveAppearance(_ appearance: TeamAppearance, teamID: String) async throws {
        store.setAppearance(appearance, for: teamID)
        try await api.putPrefs(teamID: teamID, appearance: appearance)
    }

    public func invite(email: String, teamID: String) async throws {
        try await api.invite(teamID: teamID, email: email)
    }

    // MARK: Transport and lifecycle

    public func setTransport(_ transport: CmuxMobileTransport.TransportKind) {
        self.transport = transport
        for session in sessions.values { session.link.send(.transport(transport)) }
    }

    /// Debug relay-only mode (Settings → Developer); a change redials.
    public func setRelayOnly(_ relayOnly: Bool) {
        self.relayOnly = relayOnly
        incidents.simulations = Self.simulations(relayOnly: relayOnly, blockUDP: blockUDP)
        for session in sessions.values { session.link.send(.relayOnly(relayOnly)) }
    }

    /// Debug UDP-blocked mode (Settings → Developer); a change redials.
    public func setBlockUDP(_ blockUDP: Bool) {
        self.blockUDP = blockUDP
        incidents.simulations = Self.simulations(relayOnly: relayOnly, blockUDP: blockUDP)
        for session in sessions.values { session.link.send(.blockUDP(blockUDP)) }
    }

    /// Keep background work usable, but do not trust these links after suspension.
    public func background() {
        isBackgrounded = true
        backgroundedAt = instants.now()
        parkedAt = [:]
        returnedEarly = false
        // A paced save would sleep in a suspended app, and a kill there loses it: saved now.
        if pacedSnapshotSave != nil {
            pacedSnapshotSave?.cancel()
            pacedSnapshotSave = nil
            saveSnapshot()
        }
        incidents.appActive(false)
        // Each Mac's chat list as held now: a launch after a kill here follows from it.
        for session in sessions.values { session.acpmux.saveList() }
        for session in sessions.values { session.link.send(.background) }
        discovery.pause()
        presence?.backgrounded = true
    }

    /// The app's process (not a test): the connectivity incident watch follows UIKit's app state,
    /// seeded with it now (a sign-in made in front has no scene change to start it).
    public func followApplicationState() {
        incidents.followApplicationState()
        ConnectTimeline.shared.updateLaunchFacts { $0.signedIn = true }
    }

    /// Before sign-out, while the token works: open connectivity incidents end and are sent.
    public func endIncidentsBeforeSignOut() async {
        await incidents.signOut()
    }

    /// App foreground: keep the links a short suspension left alive, replace stale ones (the old
    /// link kept beside the redial), refresh presence.
    public func foreground() {
        if returnedEarly {
            returnedEarly = false
            return
        }
        let away = backgroundedAt.map { instants.now() - $0 }
        backgroundedAt = nil
        foreground(after: away)
    }

    /// The app is on its way to the front (inactive, before `.active`): the links come back now,
    /// while the system still animates the app in, and not after its first frames.
    public func willEnterForeground() {
        guard isBackgrounded else { return }
        foreground()
        returnedEarly = true
    }

    /// `away` is how long the app was in the background; nil (unknown) redials every link.
    func foreground(after away: Duration?) {
        isBackgrounded = false
        incidents.appActive(true)
        log.info("foreground: \(String(describing: self.link.phase), privacy: .public)")
        // The first activation is the launch itself, already being measured.
        if ConnectTimeline.shared.sinceProcessStart > 5 { ConnectTimeline.shared.begin("foreground") }
        if let teamID = registeredTeamID {
            idleSession.link.prewarm(baseURL: api.baseURL, teamID: teamID, deviceID: identity.link)
        }
        presence?.backgrounded = false
        presence?.kick()
        discovery.resume()
        // How long the app was away decides whether a link is kept (LinkMachine.shortSuspend).
        let now = instants.now(), parked = parkedAt
        parkedAt = [:]
        for (id, session) in sessions {
            session.link.send((parked[id].map { now - $0 } ?? away).map { .resumed(after: $0) } ?? .resume)
        }
        // A refused list's loop that waited in the background binds soon, not up to 30 s later.
        for session in sessions.values { wakeWorkspacesRefusalRetry(session) }
    }

}

/// An agent tab whose Mac has not sent its tree yet (a relaunch, the link still opening), so
/// whether it has a session is not known: the chat loads (``AgentSessionSource/loadsHistory``)
/// instead of showing the new-chat screen or saying the agent hasn't started. When the phone
/// kept the chat's records on disk, `onKept` runs once they are read (the coordinator then opens
/// the chat on that session's source, which shows them); the Mac's tree rebuilds it either way.
@MainActor
final class PendingAgentSource: AgentSessionSource {
    let summary: AgentSessionSummary
    private let cache: AgentTranscriptCache?
    private let keptKey: String?
    private var onKept: (@MainActor (String) -> Void)?
    private var continuations: [AsyncStream<AgentSessionEvent>.Continuation] = []

    init(summary: AgentSessionSummary, cache: AgentTranscriptCache?, keptKey: String?, onKept: @escaping @MainActor (String) -> Void) {
        self.summary = summary
        self.cache = cache
        self.keptKey = keptKey
        self.onKept = onKept
        guard let cache, let keptKey else { return }
        Task { [weak self] in
            guard let entry = await cache.load(keptKey), let self, let onKept = self.onKept else { return }
            self.onKept = nil
            onKept(entry.sessionID)
        }
    }

    var loadsHistory: Bool { true }

    func events() -> AsyncStream<AgentSessionEvent> {
        let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream()
        continuations.append(continuation)
        return stream
    }

    /// Nothing to send to yet: the draft comes back with why.
    func send(_ intent: AgentClientIntent) {
        let reason = "Connecting to \(summary.macName)… Send again once the chat loads."
        let event: AgentSessionEvent
        if case .prompt(let text, let attachments, _, let promptID, _) = intent {
            event = .promptNotSent(text: text, attachments: attachments, promptID: promptID, reason: reason)
        } else {
            event = .clientError(reason)
        }
        for continuation in continuations { continuation.yield(event) }
    }
}

/// A tab's start-on-send source, for the start hook made before it (its picker's harness).
@MainActor
private final class StartOnSendSourceRef {
    weak var source: StartOnSendAgentSource?
}

#endif
