import CmuxConversationCore
import CmuxMobileModel
import Foundation
import Network
import Observation
#if canImport(UIKit)
import UIKit
#endif

/// Which Chiefs Home shows. The user's Cloud Chief (``ChiefSession/cloud``,
/// the main conversation of their default Cloud Chief) is the default Chief
/// once it answers; the Mac Chief (``ChiefSession/shared``, over the Mac
/// link) stays reachable beside it while a Mac is linked. Without a Cloud
/// Chief that answers (none yet, the Cloud brain off, the service
/// unreachable) Home shows the Mac Chief as before; ``homeNote`` says why only
/// when there is something to do about it (I37, Aziz 2026-12-03: no "Chief Is
/// Off" card and no "Couldn't reach Cloud Chief" banner, ever).
@MainActor
@Observable
public final class ChiefSources {
    public static let shared = ChiefSources()

    /// The Mac Chief; `LiveCoordinator` swaps its backend as the Mac link changes.
    public let mac: ChiefSession
    /// The Cloud Chief; this object sets its backend.
    public let cloud: ChiefSession

    public enum CloudState: Equatable, Sendable {
        /// Signed out, or this build has no Cloud service address.
        case off
        case looking
        case ready(CloudChief)
        /// Why there is no Cloud Chief to talk to, and what the user can do about it.
        case unavailable(String, CloudAction?)
    }

    /// What Home offers when the Cloud Chief is unavailable.
    public enum CloudAction: Equatable, Sendable {
        /// The account has no Cloud Chief: make one (``createChief(named:)``).
        case create
        /// The chief's Cloud brain is off. Home shows nothing for it (no off card: Chief is
        /// meant to be always on); it answers once its brain is on.
        case brainOff(CloudChief)
        /// The service failed or could not be reached: the phone looks again by itself
        /// (``retryDelay(attempt:)``, the foreground, a network change, Home showing again).
        case retry
    }

    public internal(set) var cloudState: CloudState = .off
    /// The account's active Cloud Chiefs (`chief.list`), in the service's order.
    public private(set) var cloudChiefs: [CloudChief] = []
    /// Each team host's name by its id (`team.hosts.list`), read while a Cloud Chief is placed on a
    /// paired server, so Home tags that Chief with the server's name as the Mac does (its paired
    /// servers come from the same list); empty until read.
    public private(set) var serverNames: [String: String] = [:]
    private var serverNamesRead: Task<Void, Never>?
    /// A create or turn-on request is running.
    public private(set) var isChanging = false
    /// Why the last create or turn-on failed (the service's answer); nil after a success.
    public private(set) var changeError: String?
    /// This service answered a Chief brain route (403 or 200, never 404): only
    /// then does the phone offer to make a chief here.
    public private(set) var brainsAvailable = false
    /// The name of the Chief a New Chief is making, from the Create tap until the read after it
    /// lands (or the create fails): Home shows it at once instead of nothing for the seconds the
    /// create, its brain's turn-on and the read after them take.
    public private(set) var creatingChief: String?

    /// The model and effort a Chief made or turned on here runs with.
    nonisolated static let defaultModel = "claude-opus-5-5"
    nonisolated static let defaultEffort = "low"

    @ObservationIgnored var http: ChiefCloudHTTP?
    @ObservationIgnored var userID: String?
    /// The Stack project this build signs in to (``CmuxMobileAuthModel/stackProjectID``): the
    /// Cloud's user and team ids are derived from it.
    @ObservationIgnored public var stackProjectID: String?
    /// ``cloudConversation(_:)``'s sessions, by conversation id (emptied on sign-out).
    @ObservationIgnored private var cloudConversations: [String: ChiefSession] = [:]
    @ObservationIgnored private var lookup: Task<Void, Never>?
    /// The next look after a failed one (``retry``), and how many failed in a row.
    @ObservationIgnored private var retryLater: Task<Void, Never>?
    @ObservationIgnored private var failedLooks = 0
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var foregroundObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var lastPath: NWPath.Status?
    @ObservationIgnored private let selection: UserDefaults

    public init(mac: ChiefSession = .shared, cloud: ChiefSession = .cloud, selection: UserDefaults = .standard) {
        self.mac = mac
        self.cloud = cloud
        self.selection = selection
    }

    /// The chief this account last opened on this phone (``select(_:)``).
    private var selectedChiefID: String? {
        get { userID.flatMap { selection.string(forKey: "cmuxMobile.chief.cloud.selected.\($0)") } }
        set {
            guard let userID else { return }
            selection.set(newValue, forKey: "cmuxMobile.chief.cloud.selected.\(userID)")
        }
    }

    static let signedOutReason = String(localized: "Sign in to use Cloud Chief.")

    public var isCloudReady: Bool {
        if case .ready = cloudState { return true }
        return false
    }

    /// The Chief Home pins first, compose writes to and New Message names.
    public var primary: ChiefSession { showsCloudFirst ? cloud : mac }

    /// The Chief tab's badge: the main Chief's unread messages (``ChiefSession/tabBadge``), the
    /// conversation the tab shows, so opening the tab reads what the badge counts.
    public var tabBadge: Int { primary.tabBadge }

    /// The Cloud Chief is the default, unless this launch's Mac Chief is the bench under pressure.
    private var showsCloudFirst: Bool { isCloudReady && !mac.holdsBenchPressure }

    /// The authenticated account whose Chief sessions are active, or `nil` while signed out.
    public var activeUserID: String? { userID }

    /// The Mac Chief beside the Cloud Chief, while the Cloud Chief is the
    /// default. It stays reachable once a Mac was linked in this session
    /// (the link can drop; the last Mac's name is kept), and while it holds
    /// anything for the user: unread messages, an open question.
    public var secondary: ChiefSession? {
        guard showsCloudFirst else { return nil }
        let holdsSomething = mac.unreadCount > 0 || mac.openQuestion != nil
        return mac.macName != nil || holdsSomething ? mac : nil
    }

    /// What the user can do about the Cloud Chief not being the default (``homeNote``).
    public var cloudAction: CloudAction? {
        if case let .unavailable(_, action) = cloudState { return action }
        return nil
    }

    /// The line Home shows about the Cloud Chief: only when the person can do something about
    /// it (no Cloud Chief yet: Create) or it will not come (no Cloud Chief on this server).
    /// A brain that is off and a look that failed say nothing (I37, Aziz: "don't show it
    /// ever"; "chief should always be turned on"): Home shows the Mac Chief meanwhile, and a
    /// failed look is tried again by itself.
    public var homeNote: String? {
        guard case let .unavailable(reason, action) = cloudState else { return nil }
        switch action {
        case .create, nil: return reason
        case .brainOff, .retry: return nil
        }
    }

    /// The Cloud Chief Home shows, when it is ready.
    public var cloudChief: CloudChief? {
        if case let .ready(chief) = cloudState { return chief }
        return nil
    }

    #if os(iOS)
    /// The session for a route.
    public func session(for place: ChiefRoute.Place) -> ChiefSession {
        switch place {
        case .cloud: cloud
        case .mac: mac
        }
    }

    /// Where the default Chief is now, for a route pushed now.
    public var primaryPlace: ChiefRoute.Place { showsCloudFirst ? .cloud : .mac }
    #endif

    // MARK: Lifecycle

    /// Signed in: finds the user's Cloud Chief with this account's access
    /// token, and looks again whenever the app returns to the foreground
    /// while it has none.
    public func start(userID: String, config: ChiefCloudConfig?,
                      accessToken: @escaping @Sendable (_ forceRefresh: Bool) async throws -> String) {
        // No Cloud on the iPhone for now (CloudGate): the Mac Chief only, whatever config is given.
        guard CloudGate.enabled, let config else {
            stop()
            // This authenticated account still owns the Mac Chief even when
            // the build has no Cloud Chief service configured.
            self.userID = userID
            useHistory(of: userID)
            return
        }
        self.userID = userID
        useHistory(of: userID)
        http = ChiefCloudHTTP(base: config.baseURL, accessToken: accessToken, buildSpace: config.buildSpace)
        #if canImport(UIKit)
        if foregroundObserver == nil {
            foregroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.wake() }
            }
        }
        #endif
        if pathMonitor == nil {
            // A network change: the socket may have died with the old path.
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                let status = path.status
                Task { @MainActor in self?.pathChanged(status) }
            }
            monitor.start(queue: .main)
            pathMonitor = monitor
        }
        refresh()
    }

    /// The App Review demo account (server-flagged `cmuxReviewDemoContent`): its simulated Mac's Chief, which
    /// answers in the phone with written replies and sends nothing anywhere (``ReviewDemoChiefBackend``).
    /// Without it the demo account's Chief has no Mac and no Cloud, and sits offline.
    public func useReviewDemo(macName: String) {
        mac.macName = macName
        mac.status = nil
        guard !(mac.backend is ReviewDemoChiefBackend) else { return }
        mac.use(ReviewDemoChiefBackend(identity: mac.identity))
    }

    /// Back in the foreground or on a new network: a ready Cloud Chief checks
    /// its socket now; one that was not reachable is looked up again.
    func wake() {
        // A reconnect: each Chief reads what came while the phone was away.
        mac.syncHistory()
        cloud.syncHistory()
        if case .ready = cloudState, let backend = cloud.backend as? ChiefCloudBackend {
            backend.reconnectNow()
            // The chief may have been archived or its brain turned off elsewhere.
            refresh()
        } else {
            refreshIfNeeded()
        }
    }

    private func pathChanged(_ status: NWPath.Status) {
        defer { lastPath = status }
        // The first report is the current path, not a change.
        guard lastPath != nil, status == .satisfied else { return }
        wake()
    }

    /// Signed out: the Cloud Chief goes offline; Home shows the Mac Chief.
    public func stop() {
        generation += 1
        lookup?.cancel()
        lookup = nil
        retryLater?.cancel()
        retryLater = nil
        failedLooks = 0
        http = nil
        userID = nil
        for session in cloudConversations.values { session.backend.close() }
        cloudConversations = [:]
        cloudState = .off
        cloudChiefs = []
        serverNamesRead?.cancel()
        serverNamesRead = nil
        serverNames = [:]
        changeError = nil
        brainsAvailable = false
        creatingChief = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        lastPath = nil
        // Signed out: the next account starts without this one's Mac pin.
        mac.macName = nil
        // The demo account's Chief is that account's alone.
        if mac.backend is ReviewDemoChiefBackend { mac.use(ChiefSession.defaultBackend()) }
        if !(cloud.backend is ChiefOfflineBackend) {
            cloud.use(ChiefOfflineBackend(reason: Self.signedOutReason))
        }
        useHistory(of: nil)
    }

    // MARK: History

    /// Syncs every Chief history of the signed-in account into the phone (CMUX-24).
    public let historySync = ChiefHistorySync()

    /// The account whose Chief history the phone keeps, reads and syncs (nil: signed out, when
    /// no sync runs). Rows of another account never show: each account has its own store.
    private func useHistory(of account: String?) {
        if account == nil || mac.transcriptCache?.account != account { historySync.cancelAll() }
        // Both sessions rebind: they share one cache, so the first activation must not hide the
        // switch from the second.
        mac.useTranscriptAccount(account)
        cloud.useTranscriptAccount(account)
        mac.historySync = account == nil ? nil : historySync
        cloud.historySync = account == nil ? nil : historySync
        mac.syncHistory()
        cloud.syncHistory()
    }

    /// Every Cloud Chief on the account, not only the open one: each one's history comes over
    /// a backend that only reads it (it never opens the socket) and closes when done.
    private func syncCloudChiefs(userID: String, http: ChiefCloudHTTP) {
        guard let cache = cloud.transcriptCache, cloud.historySync != nil else { return }
        let open = (cloud.backend as? ChiefCloudBackend)?.conversationID
        for chief in cloudChiefs {
            guard let conversation = chief.mainConversation, conversation != open else { continue }
            let reader = ChiefCloudBackend(http: http, conversationID: conversation, identity: chief.identity(userID: userID),
                                           preferences: cloud.preferences)
            historySync.sync("cloud:\(conversation)", cache: cache, pageSize: 200, fetch: { before, limit in
                try await reader.history(beforeSeq: before, limit: limit)
            }, finished: { reader.close() })
        }
    }

    /// Looks again unless the Cloud Chief is already up or a look is running.
    public func refreshIfNeeded() {
        switch cloudState {
        case .ready, .looking: return
        case .off, .unavailable: refresh()
        }
    }

    /// Home shows again: reads `chief.list` again unless a look runs, so a
    /// Cloud Chief archived or deleted on another device leaves Home here too
    /// (a ready one is kept until the list says otherwise).
    public func recheck() {
        if case .looking = cloudState { return }
        refresh()
    }

    /// Reads `chief.list` (and the chief's brain state) and points the
    /// Cloud session at the preferred chief's main conversation.
    public func refresh() {
        guard let http, let userID else {
            // No read follows to replace the new Chief's row.
            creatingChief = nil
            return
        }
        generation += 1
        let current = generation
        lookup?.cancel()
        if !isCloudReady { cloudState = .looking }
        let selected = selectedChiefID
        lookup = Task { [weak self] in
            let found = await Self.lookUp(http, selected: selected)
            guard let self, self.generation == current, !Task.isCancelled else { return }
            self.apply(found, userID: userID, http: http)
        }
    }

    /// Reads ``serverNames`` once a listed Chief is placed on a host it has no name for.
    private func readServerNames(_ http: ChiefCloudHTTP) {
        let hosts = Set(cloudChiefs.compactMap { $0.brainPlace?.host })
        guard serverNamesRead == nil, !hosts.isSubset(of: Set(serverNames.keys)) else { return }
        serverNamesRead = Task { [weak self] in
            let value = try? await Self.read(http, "team.hosts.list", [:])
            guard let self, !Task.isCancelled else { return }
            self.serverNamesRead = nil
            if let names = value.map(Self.hostNames) { self.serverNames = names }
        }
    }

    /// `team.hosts.list`'s hosts, name by id (a host with no name is left out).
    nonisolated static func hostNames(_ value: [String: Any]) -> [String: String] {
        var names: [String: String] = [:]
        for host in value["hosts"] as? [[String: Any]] ?? [] {
            if let id = host["id"] as? String, let name = host["name"] as? String, !name.isEmpty { names[id] = name }
        }
        return names
    }

    func apply(_ found: Lookup, userID: String, http: ChiefCloudHTTP) {
        scheduleRetry(after: found)
        // Only the create's own read (after it ends) drops the new Chief's row: a wake's read
        // landing while the create runs would flash Home's old state.
        if !isChanging { creatingChief = nil }
        // A failed look (no network, a failed read) never takes down a Cloud Chief that works: only an
        // answer does (the list without it: archived or deleted; its brain turned off; no brains here).
        // (A failed look is `.retry`: with no banner for it any more, it must not flip Home to the Mac Chief.)
        if case let .ready(current) = cloudState, case let .unavailable(_, action, chiefs, brains) = found,
           action == nil || action == .retry,
           brains != false, chiefs?.contains(where: { $0.id == current.id }) ?? true {
            if let chiefs { cloudChiefs = chiefs }
            return
        }
        if let chiefs = found.chiefs { cloudChiefs = chiefs }
        readServerNames(http)
        if let available = found.brainsAvailable { brainsAvailable = available }
        defer { syncCloudChiefs(userID: userID, http: http) }
        switch found {
        case let .ready(chief, _, _):
            adopt(chief, userID: userID, http: http)
        case let .unavailable(reason, action, _, _):
            cloudState = .unavailable(reason, action)
            if !(cloud.backend is ChiefOfflineBackend) {
                cloud.use(ChiefOfflineBackend(reason: reason))
            }
        }
    }

    /// A failed look (``CloudAction/retry``) is tried again by itself, later each time in a row
    /// (``retryDelay(attempt:)``); any answer resets it. Home says nothing meanwhile.
    private func scheduleRetry(after found: Lookup) {
        retryLater?.cancel()
        retryLater = nil
        guard case .unavailable(_, .retry?, _, _) = found else {
            failedLooks = 0
            return
        }
        let delay = Self.retryDelay(attempt: failedLooks)
        failedLooks += 1
        // task-owner: one delayed look after a failed one; replaced by the next look's outcome, cancelled on sign-out
        retryLater = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.refreshIfNeeded()
        }
    }

    /// 15 s after the first failed look, doubling to at most 5 minutes.
    nonisolated static func retryDelay(attempt: Int) -> Duration {
        .seconds(min(300, 15 << min(max(attempt, 0), 5)))
    }

    /// Opens another of the account's Cloud Chiefs (``cloudChiefs``); this
    /// phone keeps the choice for the account.
    public func select(_ chief: CloudChief) {
        guard chief.id != cloudChief?.id else { return }
        changeError = nil
        selectedChiefID = chief.id
        refresh()
    }

    /// Makes a Cloud Chief for this account (`chief.create`) and turns its
    /// Cloud brain on (``defaultModel``, ``defaultEffort``), then opens it.
    public func createChief(named name: String) async {
        guard let http, !isChanging, brainsAvailable else { return }
        isChanging = true
        changeError = nil
        defer { isChanging = false }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let display = trimmed.isEmpty ? String(localized: "Chief") : trimmed
        // Home shows the new Chief at once; the read after the turn-on replaces it (``apply``).
        creatingChief = display
        let chief: CloudChief
        do {
            chief = try await Self.create(http, displayName: display, first: cloudChiefs.isEmpty)
        } catch {
            creatingChief = nil
            changeError = Self.changeMessage(error)
            refresh()
            return
        }
        // Open the new chief even if its brain then refuses to turn on: Home shows no off
        // card for it (I37), and the read after says whether it answers.
        selectedChiefID = chief.id
        try? await Self.turnOn(http, chiefID: chief.id)
        refresh()
    }

    /// Make Primary Chief (the Mac's `home.setPrimaryChief`): the chief texts to the cmux line
    /// reach. `chief.update {is_default: true}` at the chief's revision, as the account's own
    /// write; the service clears the flag on every other chief. One revision conflict reads the
    /// list again and tries once more.
    public func makePrimary(_ chief: CloudChief) async {
        guard let http, !isChanging else { return }
        isChanging = true
        changeError = nil
        defer { isChanging = false }
        do {
            try await Self.makePrimary(http, chief: chief)
            refresh()
        } catch {
            changeError = Self.changeMessage(error)
        }
    }

    nonisolated static func makePrimary(_ http: ChiefCloudHTTP, chief: CloudChief) async throws {
        var record = chief
        for attempt in 0..<2 {
            if record.isDefault { return }
            let body = try ChiefCloudHTTP.json([
                "op": "chief.update", "origin": "user",
                "idempotency_key": "chief-primary-\(record.id)-\(record.rev)-\(UUID().uuidString.lowercased())",
                "params": ["chief": record.id, "expected_rev": record.rev, "is_default": true],
            ])
            do {
                _ = try ChiefCloudHTTP.value(try await http.send("POST", "/v1/ops", body: body))
                return
            } catch let ChiefCloudError.refused(_, code, _) where code == "revision.conflict" {
                guard attempt == 0 else { break }
                guard let fresh = try await listed(http).first(where: { $0.id == chief.id }) else {
                    throw ChiefCloudError.badReply(String(localized: "This Chief is no longer on your account."))
                }
                record = fresh
            }
        }
        throw ChiefCloudError.badReply(String(localized: "This Chief changed on another device. Try again."))
    }

    private func adopt(_ chief: CloudChief, userID: String, http: ChiefCloudHTTP) {
        guard let conversation = chief.mainConversation else { return }
        let identity = chief.identity(userID: userID)
        let unchanged: Bool
        if case .ready = cloudState, let backend = cloud.backend as? ChiefCloudBackend {
            // A renamed chief takes a new identity (and backend) too.
            unchanged = backend.conversationID == conversation && cloud.identity == identity
        } else {
            unchanged = false
        }
        cloudState = .ready(chief)
        guard !unchanged else { return }
        cloud.status = nil
        let backend = ChiefCloudBackend(
            http: http, conversationID: conversation, identity: identity, preferences: cloud.preferences,
            refused: { [weak self] _ in
                Task { @MainActor [weak self] in self?.refused(conversation: conversation) }
            }
        )
        cloud.use(backend, identity: identity)
    }

    /// This account's Cloud participant id, as the Cloud derives it (the Mac's
    /// `CloudIdentity.workerUserID`); nil without a project or a signed-in account.
    public var cloudUserID: String? {
        guard let stackProjectID, let userID else { return nil }
        return CloudIDs.user(project: stackProjectID, stackUser: userID)
    }

    /// The Cloud's team id for a Stack team (`x-cmux-team`; the Mac's `CloudIdentity.workerTeamID`),
    /// or nil for the personal space or without a project.
    public func cloudTeamID(stackTeamID: String) -> String? {
        guard let stackProjectID, !stackTeamID.hasPrefix("personal-") else { return nil }
        return CloudIDs.team(project: stackProjectID, stackTeam: stackTeamID)
    }

    #if DEBUG
    package static var developmentHomeStatus: String {
        String(localized: "mobile.chief.developmentHome.status",
               defaultValue: "Development Home found. Only commands are supported.", bundle: .module)
    }

    /// A signed-in device can read this identity without a paired Mac.
    /// It confers no terminal, machine or conversation attachment.
    package struct DevelopmentHome: Equatable, Sendable {
        let homeID: String
        let epoch: Int
    }

    /// An explicit lookup for the selected shared team. Do not acquire consent,
    /// start a machine, or fall through to another account when it fails.
    package func discoverDevelopmentHome(stackTeamID: String) async throws -> DevelopmentHome? {
        guard CloudGate.enabled, let http, let space = http.buildSpace.space,
              CloudBackendOverride.allowed(http.base.absoluteString) != nil,
              !stackTeamID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let team = cloudTeamID(stackTeamID: stackTeamID), let user = cloudUserID else { return nil }
        let current = generation
        try Task.checkCancellation()
        let reply = try await http.send("GET", "/v1/cloud/v2/v1/cloud-v3/home", team: team)
        try Task.checkCancellation()
        guard current == generation, user == cloudUserID, team == cloudTeamID(stackTeamID: stackTeamID),
              self.http?.buildSpace == http.buildSpace, self.http?.base == http.base else { throw CancellationError() }
        if reply.status == 404 { return nil }
        guard reply.status == 200 else {
            throw AccountCloud.Failure.refused(status: reply.status, code: "http_\(reply.status)", message: "")
        }
        struct Discovery: Decodable {
            struct Home: Decodable {
                let homeId: String
                let homeEpoch: Int
            }
            struct Access: Decodable {
                let kind: String
                let mode: String
                let team: String
                let user: String
                let space: String
            }
            let home: Home
            let homeAccess: Access?
        }
        let data = try JSONDecoder().decode(Discovery.self, from: reply.body)
        guard let access = data.homeAccess else { return nil }
        guard access.kind == "dedicated-development-home-v1", access.mode == "command_only",
              access.team == team, access.user == user, access.space == space.headerValue,
              !data.home.homeId.isEmpty, data.home.homeEpoch > 0 else { throw AccountCloud.Failure.badReply }
        return DevelopmentHome(homeID: data.home.homeId, epoch: data.home.homeEpoch)
    }
    #endif

    /// A Cloud conversation other than the open Cloud Chief's (a teammate DM or
    /// group New Message made, another Cloud Chief's main conversation), with
    /// this account's token. One session per conversation while signed in to
    /// the same account; nil when signed out or the build has no Cloud.
    public func cloudConversation(_ route: CloudConversationRoute) -> ChiefSession? {
        if let session = cloudConversations[route.conversationID] { return session }
        let identity = ChiefIdentity(meID: userID.map { $0.hasPrefix("user_") ? $0 : "user_\($0)" } ?? "user_local",
                                     chiefID: route.chief ?? "agent_unknown", title: route.title, avatar: homeInitials(route.title))
        let backend: any ConversationBackend
        if let http {
            backend = ChiefCloudBackend(http: http, conversationID: route.conversationID, identity: identity, preferences: cloud.preferences)
        } else {
            #if DEBUG
            guard DeveloperOptions.mockContentEnabled else { return nil }
            // A conversation with people starts empty and nobody answers in the demo.
            backend = ChiefMockBackend(identity: identity, quiet: route.chief == nil)
            #else
            return nil
            #endif
        }
        let session = ChiefSession(backend: backend, identity: identity)
        cloudConversations[route.conversationID] = session
        return session
    }

    /// The service refused the Cloud Chief's conversation: Home falls back to
    /// the Mac Chief, and the next foreground or Home visit looks again.
    private func refused(conversation: String) {
        guard let backend = cloud.backend as? ChiefCloudBackend, backend.conversationID == conversation else { return }
        let reason = String(localized: "Cloud Chief couldn't open your conversation.")
        cloudState = .unavailable(reason, nil)
        cloud.use(ChiefOfflineBackend(reason: reason))
    }

    #if DEBUG
    /// Demo and UI tests only: a ready Cloud Chief named `name` over the mock
    /// Chief, with no Cloud service, so Home shows it beside the Mac Chief.
    public func showDemoCloudChief(named name: String, brains: Bool = false) {
        if brains { brainsAvailable = true }
        let chief = CloudChief(id: "agent_demo_cloud", displayName: name, isDefault: true,
                               mainConversation: "conv_demo_cloud", rev: 1, brainPlace: nil)
        let identity = chief.identity(userID: "user_demo")
        cloudChiefs = [chief]
        cloudState = .ready(chief)
        cloud.use(ChiefMockBackend(identity: identity), identity: identity)
    }

    /// Demo only (`chief-list` scenes): the account's Cloud Chiefs `chiefs`, `open` the one this phone has open,
    /// over the mock Chief, so Home lists every one of them as the Mac's list does.
    public func showDemoCloudChiefs(_ chiefs: [(name: String, isDefault: Bool, server: String?)], open: Int) {
        let records = chiefs.enumerated().map { index, chief in
            CloudChief(id: "agent_demo_cloud_\(index)", displayName: chief.name, isDefault: chief.isDefault,
                       mainConversation: "conv_demo_cloud_\(index)", rev: 1,
                       brainPlace: chief.server.map { CloudChief.BrainPlace(host: $0, install: "demo") })
        }
        guard records.indices.contains(open) else { return }
        let identity = records[open].identity(userID: "user_demo")
        cloudChiefs = records
        cloudState = .ready(records[open])
        cloud.use(ChiefMockBackend(identity: identity), identity: identity)
    }
    #endif

    // MARK: Lookup

    enum Lookup: Sendable {
        case ready(CloudChief, chiefs: [CloudChief], brains: Bool?)
        /// `chiefs` nil: the list was not read (keep the last one). `brains`
        /// nil: no brain route was read.
        case unavailable(String, CloudAction?, chiefs: [CloudChief]?, brains: Bool?)

        var chiefs: [CloudChief]? {
            switch self {
            case let .ready(_, chiefs, _): chiefs
            case let .unavailable(_, _, chiefs, _): chiefs
            }
        }

        var brainsAvailable: Bool? {
            switch self {
            case let .ready(_, _, brains): brains
            case let .unavailable(_, _, _, brains): brains
            }
        }
    }

    nonisolated static let notOnThisServer = String(localized: "Cloud Chief is not available on this server.")
    /// The service failed (a 5xx, an unexpected status, a refused read): no status code, and a Try Again.
    nonisolated static let unavailableNow = String(localized: "Cloud Chief isn't available right now. Try again in a moment.")

    /// A well-formed agent id no account owns: the brain route answers it
    /// 403 (forbidden) where Chief brains run, and 404 where they do not.
    nonisolated static let probeAgent = "agent_00000000000000000000000000"

    /// The user's Cloud Chief to open (`selected`, else the default one),
    /// when it answers: placed on a server (that server's brain answers), or
    /// its Cloud brain is on. A service without Chief brains answers the
    /// brain routes 404.
    nonisolated static func lookUp(_ http: ChiefCloudHTTP, selected: String?) async -> Lookup {
        // The list once read: a later step that fails still says which chiefs there are.
        var listed: [CloudChief]?
        do {
            let body = try ChiefCloudHTTP.json(["op": "chief.list", "params": [String: Any]()])
            let reply = try await http.send("POST", "/v1/read", body: body)
            let chiefs = CloudChief.parseList(try ChiefCloudHTTP.value(reply))
            listed = chiefs
            let reachable = chiefs.filter { $0.mainConversation != nil }
            guard let chief = reachable.first(where: { $0.id == selected }) ?? CloudChief.preferred(in: chiefs) else {
                // No chief yet: offer to make one only where Chief brains run
                // (403 for an id nobody owns); never on a 404 or a failed probe.
                let probe = try await http.send("GET", "/v1/chiefs/\(probeAgent)/brain")
                switch probe.status {
                case 404: return .unavailable(notOnThisServer, nil, chiefs: chiefs, brains: false)
                case 403: return .unavailable(String(localized: "You don't have a Cloud Chief yet."), .create, chiefs: chiefs, brains: true)
                default:
                    return .unavailable(unavailableNow, .retry, chiefs: chiefs, brains: nil)
                }
            }
            // A chief placed on a server: that server's brain answers on the
            // conversation socket; the Cloud brain route is not involved.
            if chief.brainPlace != nil { return .ready(chief, chiefs: chiefs, brains: nil) }
            let brain = try await http.send("GET", "/v1/chiefs/\(chief.id)/brain")
            if brain.status == 404 { return .unavailable(notOnThisServer, nil, chiefs: chiefs, brains: false) }
            let status = try ChiefCloudHTTP.value(brain) as? [String: Any]
            let enabled = (status?["config"] as? [String: Any])?["enabled"] as? Bool ?? false
            return enabled ? .ready(chief, chiefs: chiefs, brains: true)
                : .unavailable(String(localized: "Cloud Chief is turned off."), .brainOff(chief), chiefs: chiefs, brains: true)
        } catch let error as ChiefCloudError {
            // No Home routes at all on this service.
            if error.status == 404 { return .unavailable(notOnThisServer, nil, chiefs: listed, brains: false) }
            // The service's own sentence for a refusal (not a 5xx); never a status or a code.
            let said = (error.status ?? 500) < 500 && UserFacingError.isProse(error.message)
            return .unavailable(said ? String(localized: "Cloud Chief couldn't load: \(error.message)") : unavailableNow, .retry,
                                chiefs: listed, brains: nil)
        } catch {
            // No network or no answer: Home says nothing (``homeNote``) and the phone looks again.
            return .unavailable(UserFacingError.message(error, fallback: unavailableNow), .retry, chiefs: listed, brains: nil)
        }
    }

    /// `chief.create {display_name}`: the new chief (with its main conversation).
    /// The account's first chief uses the catalog's key `chief-default`, so
    /// the phone and another device never both make one. The owner answers a
    /// key it has seen with that first create's stored result, so once that
    /// chief was archived or deleted the key hands it back: its id, its main
    /// conversation and all of its history (CMUX-40: New Chief after Delete
    /// Chief reopened the deleted one). A chief the account no longer lists is
    /// never the new one: a fresh key makes a new one. So does the key's refusal
    /// for another name (`idempotency.conflict`: the ledger keys the params too).
    /// `first` is this phone's view (``cloudChiefs`` is empty until a list loads),
    /// so the account may well have chiefs, the replayed one deleted since.
    nonisolated static func create(_ http: ChiefCloudHTTP, displayName: String, first: Bool) async throws -> CloudChief {
        let key = first ? "chief-default" : "chief-create-\(UUID().uuidString)"
        let body = try ChiefCloudHTTP.json([
            "op": "chief.create", "params": ["display_name": displayName], "idempotency_key": key, "origin": "user",
        ])
        let reply = try await http.send("POST", "/v1/ops", body: body)
        let value: Any?
        do {
            value = try ChiefCloudHTTP.value(reply)
        } catch let ChiefCloudError.refused(_, code, _) where first && code == "idempotency.conflict" {
            return try await create(http, displayName: displayName, first: false)
        }
        guard let chief = CloudChief.parse(value) else {
            throw ChiefCloudError.badReply(String(localized: "The service made no chief."))
        }
        if first, !(try await listed(http)).contains(where: { $0.id == chief.id }) {
            return try await create(http, displayName: displayName, first: false)
        }
        return chief
    }

    /// The account's active chiefs now (`chief.list`).
    nonisolated static func listed(_ http: ChiefCloudHTTP) async throws -> [CloudChief] {
        let body = try ChiefCloudHTTP.json(["op": "chief.list", "params": [String: Any]()])
        return CloudChief.parseList(try ChiefCloudHTTP.value(try await http.send("POST", "/v1/read", body: body)))
    }

    /// `PUT /v1/chiefs/<chief>/brain {enabled, model, effort}`.
    nonisolated static func turnOn(_ http: ChiefCloudHTTP, chiefID: String) async throws {
        let body = try ChiefCloudHTTP.json(["enabled": true, "model": defaultModel, "effort": defaultEffort])
        let reply = try await http.send("PUT", "/v1/chiefs/\(chiefID)/brain", body: body)
        if reply.status == 404 { throw ChiefCloudError.badReply(notOnThisServer) }
        _ = try ChiefCloudHTTP.value(reply)
    }

    /// The service's answer to a create or Make Primary, for the user.
    static func changeMessage(_ error: any Error) -> String {
        switch error {
        case let error as ChiefCloudError: error.message
        default: UserFacingError.message(error)
        }
    }
}
