import CmuxAgentQuestion
import CmuxConnectivityTelemetry
import CmuxMobileAgentChat
import CmuxMobileArtifacts
import struct CmuxMobileModel.DevSwitch
import class CmuxMobileModel.TabLaunchTrace
import enum CmuxMobileModel.UserFacingError
import CmuxMobileTransport
import Foundation
import Observation
import OSLog
import UniformTypeIdentifiers

private let log = Logger(subsystem: "dev.cmux.mobile", category: "acpmux")

/// The app's acpmux client for the connected Mac. It outlives links: each
/// new link binds a fresh `acpmux` channel, runs `initialize` and
/// `_acpmux/watch`, and re-attaches every open chat from its last seq.
@MainActor
@Observable
public final class AcpmuxHub {
    /// Where chats keep messages the Mac has not recorded yet across an app close (`PendingPromptStore`).
    @ObservationIgnored public var pendingPrompts = PendingPromptStore.appDefault()
    /// How old a message kept across an app close may be and still go by itself when its chat
    /// opens again; older, it comes back to the composer.
    @ObservationIgnored public var pendingResendWindow: Duration = .seconds(300)
    /// How long a message written to a live link may go unrecorded before its working row says
    /// it waits for the Mac.
    @ObservationIgnored public var unrecordedNoticeAfter: Duration = .seconds(15)

    /// The chats the watch reported, newest page first (`AcpmuxHub+SessionPages.swift`): ready
    /// with the first page, the rest read after it. At most ``AcpmuxSessionCap/limit`` of them
    /// (`AcpmuxHub+SessionCap.swift`): open, pinned and waiting chats, then the newest.
    public internal(set) var sessions: [String: AcpmuxSession] = [:] {
        didSet {
            // Rows let go for the cap are no change of any chat (``capSessions(protecting:)``).
            guard !evicting else { return }
            listRevision &+= 1
            sessionChanges.note(listRevision, noting)
            noting = nil
        }
    }
    /// Moves on every change of `sessions`: a list of the hub's chats (Agent Chats) asks
    /// ``changedSessions(since:)`` which ones changed.
    public private(set) var listRevision = 0
    /// Which chat each `listRevision` was about (``changedSessions(since:)``).
    @ObservationIgnored private var sessionChanges = AcpmuxSessionChanges()
    /// The one chat the write of `sessions` under way is about (``setSession(_:_:)``); nil: a page
    /// or a whole list.
    @ObservationIgnored private var noting: String?

    /// Writes one chat's row (nil: lets it go), noted as a change of that chat alone.
    func setSession(_ id: String, _ session: AcpmuxSession?) {
        noting = id
        sessions[id] = session
    }

    /// The chats `sessions` changed for after `revision` (a past ``listRevision``): what a list that
    /// shows them patches by id. Nil when that can't be said (a page or a whole list landed since,
    /// or it is older than what is kept): the list takes every row it shows again.
    public func changedSessions(since revision: Int) -> Set<String>? {
        sessionChanges.since(revision)
    }
    public private(set) var isReady = false
    /// A failure binding the channel (shown in diagnostics).
    public private(set) var lastError: String?
    /// The link the channel rides on (artifact previews open `file` channels on it).
    @ObservationIgnored public var macLink: (any MacLink)?

    @ObservationIgnored var connection: AcpmuxConnection?
    /// Recovers this hub's channel when a read stalls on it (`AcpmuxHub+Steady.swift`): the live
    /// coordinator opens a fresh `acpmux` channel on the same link and binds it. Nil: no recovery,
    /// a stalled read fails at its deadline as before.
    @ObservationIgnored public var onStall: (@MainActor () async -> Void)?
    /// The channel failed to bind or closed under a link that may still be up (I62: agents stayed
    /// "not connected" until the person retried or the link redialed). The live coordinator opens a
    /// fresh `acpmux` channel on the same link, again with backoff, until one is ready. Not said for
    /// an unbind, a newer bind, a cancelled bind, or a pairing that failed. Nil: nothing reopens it.
    @ObservationIgnored public var onDown: (@MainActor () -> Void)?
    /// The last channel ended because the Mac's acpmux daemon is being taken over (Close 1012,
    /// ``AcpmuxConnection/endedByRestart``): ``onDown`` reopens at once, not on its backoff
    /// (RFD 0082 path 5). Cleared by the next bind.
    @ObservationIgnored public internal(set) var downByRestart = false
    /// A chat with a tab here turned out to be gone from the Mac (`AcpmuxHub+ChatPresence.swift`).
    /// `nothingShown`: its tab never showed a record of it (a tab opened on a chat already gone).
    @ObservationIgnored public var onChatGone: (@MainActor (_ sessionID: String, _ nothingShown: Bool) -> Void)?
    /// The Mac's agents changed (`_acpmux/harnesses_changed`): a profile, a probe, or the person's
    /// New Agent Chat trio (`{newChatTrio}` alone). The params as sent; none names the whole catalog.
    @ObservationIgnored public var onHarnessesChanged: (@MainActor (_ params: JSONValue) -> Void)?
    /// The one recovery running now; every stalled read waits on it rather than starting its own.
    @ObservationIgnored var recovering: Task<Void, Never>?
    /// The probe of a stalled channel under way (`AcpmuxHub+Steady.swift`), shared by every read
    /// that stalled on that channel.
    @ObservationIgnored var probing: (channel: ObjectIdentifier, task: Task<Bool, Never>)?
    /// Requests ride out a reconnect (wait for the next ready channel) and retry an idempotent read
    /// once on a fresh channel. False: the old behavior, failing at once (the bench's baseline).
    @ObservationIgnored var steadyReads = true
    /// How long a request waits for a channel that is coming back before it says offline.
    @ObservationIgnored var readyGrace: Duration = AcpmuxHub.defaultReadyGrace
    /// How long a read's channel may go silent before it is probed (``stallWindow``).
    @ObservationIgnored var stallAfter: Duration = AcpmuxHub.defaultStallAfter
    /// Recoveries since a read was last answered within ``stallAfter`` (``stallWindow``).
    @ObservationIgnored var stallStrikes = 0
    /// Probes the stall watch sent on this hub (tests: a healthy path sends none).
    @ObservationIgnored var stallProbes = 0
    @ObservationIgnored var steadyClock: any Clock<Duration> = ContinuousClock()
    /// Callers of `waitUntilReady` (a Feed answer whose Mac's link is opening).
    @ObservationIgnored private var readyWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    @ObservationIgnored private var pumpTask: Task<Void, Never>?
    @ObservationIgnored private var sources: [String: [WeakSource]] = [:]
    /// Sessions this phone started (New Task, New Agent Chat), newest last: their chat's
    /// loading state says "Starting <agent>…" until its first records, not "Loading chat…".
    @ObservationIgnored private(set) var startedHere: [String] = []

    func forgetStartedHere(_ sessionID: String) { startedHere.removeAll { $0 == sessionID } }
    /// The Mac's refusals of picks for chats not open here yet (``noteRefusedPicks(_:session:)``).
    @ObservationIgnored var refusedPicks: [(session: String, messages: [String])] = []
    /// Whether a chat of `sessionID` is open now (one of its sources has a reader).
    func isOpen(_ sessionID: String) -> Bool { (sources[sessionID] ?? []).contains { $0.source?.hasReaders == true } }

    /// The chats open now, as the Mac was last told (nil: not on this link yet), and whether a
    /// telling is on its way.
    @ObservationIgnored private var openTold: Set<String>?
    @ObservationIgnored private var tellingOpen = false
    /// The chats with a reader now: the ones on screen, and any kept running behind them.
    var openChats: Set<String> { Set(sources.keys.filter(isOpen)) }

    /// Tells the Mac which chats are open (`_cmux/open_chats`): it sends every row of those as
    /// it comes and the rows of the others at most once every few seconds (cmux-mobile-host
    /// `acpmux_row_pace.rs`), and a chat named here gets its held row at once. Runs when a chat
    /// gains its first reader or loses its last, and when the link comes up with a chat on it
    /// (`again`: its chats attach again). A Mac
    /// from before this answers "Method not found", which changes nothing: it treats every chat
    /// this phone attached as open.
    func openChatsChanged(again: Bool = false) {
        // A new link with no chat on it yet has nothing to say: the Mac treats a chat as open
        // only once this phone attaches or names it, and none is attached on a new channel.
        if again { openTold = liveSources.isEmpty ? [] : nil }
        guard !tellingOpen, isReady, connection != nil, openChats != openTold else { return }
        tellingOpen = true
        Task { [weak self] in
            // The newest set last: a change during a telling is told after it, in order.
            while let self, self.isReady, let connection = self.connection {
                let open = self.openChats
                if open == self.openTold { break }
                self.openTold = open
                _ = try? await connection.request(Self.openChatsMethod, .object(["sessionIds": .array(open.sorted().map(JSONValue.string))]))
                // The channel read that hint: the chats it left on the wrong connection move.
                self.moveChats()
            }
            self?.tellingOpen = false
        }
    }

    static let openChatsMethod = "_cmux/open_chats"

    /// Sessions whose first message this phone is sending (New Task), until that send ends
    /// (its turn finished, or it failed). Observed: the chat leaves its starting state with it.
    private(set) var firstPromptsInFlight: [String] = []
    func beginFirstPrompt(_ sessionID: String) {
        // Bounded, the oldest going first (a send whose reply never comes).
        firstPromptsInFlight.removeAll { $0 == sessionID }
        firstPromptsInFlight.append(sessionID)
        if firstPromptsInFlight.count > 32 { firstPromptsInFlight.removeFirst(firstPromptsInFlight.count - 32) }
    }
    func endFirstPrompt(_ sessionID: String) { firstPromptsInFlight.removeAll { $0 == sessionID } }

    /// Notes a session this phone started (`session/new`, or the Mac's app-tab start); the newest
    /// 32 are kept. A message sent to it before its attach catches up shows at once (I62).
    public func noteStartedHere(_ sessionID: String) {
        startedHere.removeAll { $0 == sessionID }
        startedHere.append(sessionID)
        if startedHere.count > 32 { startedHere.removeFirst(startedHere.count - 32) }
    }
    /// The read of the list's later pages on the current connection (`AcpmuxHub+SessionPages.swift`).
    @ObservationIgnored var restOfList: Task<Void, Never>?
    /// Chats a `session_changed` told since this connection's watch began: newer than any page row.
    @ObservationIgnored var toldSinceWatch: Set<String> = []
    /// Chats purged since this connection's watch began: a later page must not bring them back.
    @ObservationIgnored var purgedSinceWatch: Set<String> = []
    /// acpmux dropped notices since this connection's watch began (`_acpmux/lagged` with
    /// `dropped`): a chat's notice may be lost, so the rest's end lets no chat go on its account.
    @ObservationIgnored var droppedSinceWatch = false
    /// Every chat of the Mac is in `sessions` (the whole list was read on this connection, and
    /// none let go for the cap since). A chat not in `sessions` otherwise may be one of the older
    /// ones still being read, or one the cap let go (``isMissing(_:)`` says it is gone).
    public internal(set) var listWhole = false
    /// The position the chat list held is current to (``AcpmuxListCursor``,
    /// `AcpmuxHub+ListFollow.swift`): the next connection's watch follows from it instead of reading
    /// the list again. Nil until a list is read to its end from a Mac that follows, and while one
    /// is being read.
    @ObservationIgnored var listCursor: AcpmuxListCursor? {
        didSet { listCursorChanged(from: oldValue) }
    }
    /// Where this hub's list is kept across relaunches (`AcpmuxHub+ListDisk.swift`); nil: nowhere.
    @ObservationIgnored var listKeeper: ListKeeper?
    /// The read of the copy kept on disk, until it lands: the first bind waits for it.
    @ObservationIgnored var listRestoring: Task<Void, Never>?
    /// The position being set is the one read from disk: not a new one to write.
    @ObservationIgnored var restoringList = false
    /// The rows of the copy kept on disk, until the Mac answers this run's first watch: a follow
    /// takes them into `sessions`, a list lets them go.
    @ObservationIgnored var restoredRows: [AcpmuxSession]?
    /// Names the list this hub keeps to the Mac's phone host (``followParams(_:)``).
    @ObservationIgnored var listHolder = UUID().uuidString
    /// The position of the first page of the list being read on this connection: ``listCursor``
    /// once the rest is read.
    @ObservationIgnored var readingCursor: AcpmuxListCursor?
    /// Whether the list was whole, and the kept chats the Mac had none of, when the connection
    /// before went: a follow changes neither, so they stand again once it is applied.
    @ObservationIgnored var followKeeps: (whole: Bool, missing: Set<String>)?
    /// The follow a refresh asked for and has not read yet (``followList(timeout:)``): one at a time.
    @ObservationIgnored var listFollowing: Task<Bool, any Error>?
    /// Chats a notice told since that follow was asked (nil: none is out): newer than its rows.
    @ObservationIgnored var toldSinceFollow: Set<String>?
    /// The hub holds at most ``AcpmuxSessionCap/limit`` chats (MEM-CAP). Off for a Cloud machine's
    /// hub, whose Cloud chats list draws every row it holds.
    @ObservationIgnored public var capsSessions = true
    /// The list's later pages are being read on this connection (``readRest(after:on:firstPage:timeout:)``):
    /// pinned chats wait for its end, which reads the ones it did not list.
    @ObservationIgnored var readingRest = false
    /// The write of `sessions` under way only lets rows go for the cap (``capSessions(protecting:)``).
    @ObservationIgnored var evicting = false
    /// Rows let go for the cap since launch (tests, telemetry).
    @ObservationIgnored var evictedCount = 0
    /// When a notice last told the hub of each held chat: the cap keeps what it heard of last.
    @ObservationIgnored var heard: [String: Date] = [:]
    /// The ids screens pin (``pin(_:for:)``).
    @ObservationIgnored var pins = AcpmuxSessionPins()
    /// Pinned ids the Mac has no chat for (``isMissing(_:)``); observed: a screen says so.
    var missingIDs: Set<String> = []
    /// Pinned ids being read by id (``isResolving(_:)``); observed: a screen waits on them.
    var resolvingIDs: Set<String> = []
    /// Pinned ids whose last read by id failed, and when: a pass waits
    /// ``AcpmuxSessionCap/unreadRetry`` before asking again.
    @ObservationIgnored var unreadSince: [String: Date] = [:]
    /// Where each chat keeps its newest records on this phone (nil: none kept, as in tests and
    /// Cloud chats). Set by the live coordinator before any chat opens.
    @ObservationIgnored public var transcriptCache: AgentTranscriptCache?
    /// Where each open chat's older pages are kept ahead on this phone (`ChatPagePrefetcher`;
    /// nil: none, as in tests and Cloud chats). Set by the live coordinator before any chat opens.
    @ObservationIgnored public var pageCache: AgentChatPageCache?
    /// What else wants this Mac's link now (the Workspaces list's full read, the link's round
    /// trip): the read-ahead of older pages waits for it. Set by the Mac's session.
    @ObservationIgnored public var prefetchSignals: (@MainActor () -> ChatPrefetchConditions)?
    /// The phone's own word on background reads: Low Power Mode and Low Data Mode (tests say their own).
    @ObservationIgnored var prefetchDevice: @MainActor () -> (lowPower: Bool, lowData: Bool) = {
        (ProcessInfo.processInfo.isLowPowerModeEnabled, NetworkPathMonitor.isConstrained)
    }
    /// Watch-level events for the Feed: `(sessionId, notification)`.
    @ObservationIgnored public var onWatchEvent: (@MainActor (AcpmuxHub.WatchEvent) -> Void)?
    /// Signs an Allow or an answer with the phone's approval key
    /// (verify/phone-approvals.md); nil while this phone is not paired.
    @ObservationIgnored public var approver: Approver?
    /// The daemon run that approvals bind (`initialize` `_meta.acpmux.personInstance`).
    @ObservationIgnored private var personInstance: String?
    /// The protocol surfaces the Mac's acpmux serves (`initialize` `_meta.acpmux.capabilities`,
    /// acpmux `capabilities.rs`); empty until this connection initializes.
    @ObservationIgnored private(set) var capabilities: Set<String> = []
    /// Only the local app lane may read routes. The daemon rechecks access for each request.
    @ObservationIgnored private(set) var canListAccounts = false
    /// What the Mac's acpmux lists in `initialize` `_meta.acpmux.features` (acpmux `peer_features.rs`).
    @ObservationIgnored private(set) var features: Set<String> = []
    /// This connection's compact chunks and row patches, read back into whole records and rows
    /// (``AcpmuxDeltas``); a new one per connection, as the Mac keeps its side per connection.
    @ObservationIgnored var deltas = AcpmuxDeltas()
    /// The connection a row gap already recovered (``rowGap(_:)``): the gaps after the first on
    /// it wait for that recovery, never start another.
    @ObservationIgnored private weak var rowGapRecovered: AcpmuxConnection?
    /// The chats whose whole row was asked for after a gap (``rowGap(_:)``), until it comes: the
    /// patches that come before it are gaps too and ask nothing more.
    @ObservationIgnored private var rowResyncs: Set<String> = []
    /// The refusal reasons the Mac's acpmux names (`initialize` `_meta.acpmux.reasons`): one that
    /// names `device.replaced` says `device.revoked` only for a phone the person removed
    /// (``mayBeRefusedChannel(_:)``). Empty until this connection initializes, and from an older Mac.
    @ObservationIgnored private(set) var reasons: Set<String> = []
    /// The Mac's refusal of the last channel bound (its `initialize` or first page refused with a
    /// reason), nil once a bind starts: an older Mac's `device.revoked` read again on a fresh
    /// channel the Mac refused the same way is the removal, not offline (``steady(_:stallWatch:_:)``).
    @ObservationIgnored var refusedBind: AcpmuxConnection.RPCError?

    /// The phone's approval signer for the linked Mac.
    public struct Approver: Sendable {
        /// The phone's link device id, as the Mac paired it.
        public var phoneID: String
        /// The Mac's mobile device id.
        public var macDevice: String
        /// Returns the approval signer (`reason` says what is approved). The
        /// payload, and so its expiry, is made only after it returns, so a slow
        /// signer never lets an answer expire on the way.
        public var authorize: @Sendable (_ reason: String) async throws -> Signer
        public var now: @Sendable () -> Date

        /// Signs one message with the unlocked approval key.
        public typealias Signer = @Sendable (_ message: Data) throws -> Data

        public init(phoneID: String, macDevice: String, now: @escaping @Sendable () -> Date = { Date() },
                    authorize: @escaping @Sendable (_ reason: String) async throws -> Signer) {
            self.phoneID = phoneID
            self.macDevice = macDevice
            self.authorize = authorize
            self.now = now
        }
    }

    /// The Mac's acpmux predates phone approvals (its prompts carry no
    /// `decisionNonce`): a paired phone's Allow cannot count there.
    public struct ApproverUnsupported: Error, Equatable {
        public init() {}
    }

    /// An answer a peer never counts from this phone (acpmux `mac_approvers::may_allow`): anything but a
    /// one-time allow. Thrown before the approval key is asked, so the person is not asked to sign it.
    public struct PeerAllowOnceOnly: Error, Equatable {
        public init() {}
    }

    public enum WatchEvent: Sendable {
        case sessionChanged(AcpmuxSession, recordKind: String, seq: Int)
        case permissionPending(sessionID: String, permissionID: String, request: JSONValue)
        case permissionResolved(sessionID: String)
        /// Every session, as the watch reported them on (re)connecting.
        case sessionsLoaded([AcpmuxSession])
        /// Sessions read by id because a screen pinned them (``AcpmuxHub/pin(_:for:)``): their rows
        /// as the Mac has them now. Not news about them (the Feed adds no card); every other
        /// session stands.
        case sessionsRead([AcpmuxSession])
    }

    /// The bound channel when it gives the open chats a connection of their own. It reads
    /// which chats are open from ``openChatsChanged(again:)``'s own message.
    @ObservationIgnored private var onScreenChannel: (any OnScreenChats)?

    /// The chats the channel says are on the wrong connection attach again from their last
    /// record (``AcpmuxSessionSource/refill()``): that attach moves a chat's records to the
    /// connection for open chats, or back, with none lost, doubled or out of order
    /// (cmux-mobile-link `chat_split`, "Handover").
    private func moveChats() {
        guard let channel = onScreenChannel else { return }
        Task { [weak self] in
            let moved = Set(await channel.chatsToMove())
            guard let self, self.onScreenChannel === channel, !moved.isEmpty else { return }
            for source in self.liveSources where moved.contains(source.sessionID) { source.refill() }
        }
    }

    private struct WeakSource { weak var source: AcpmuxSessionSource? }
    /// A chat with an expired replay cache may still have an open reader. Keep routing
    /// to it while a new reader loads its own complete snapshot from the Mac.
    var liveSources: [AcpmuxSessionSource] {
        sources.values.flatMap { $0.compactMap(\.source) }
    }

    public init() {}

    /// Binds a new `acpmux` channel (nil unbinds after a link drop).
    /// `gate`: a channel opened behind `auth` before its pairing finished. `initialize` and the first
    /// page go out at once (the Mac holds them until pairing passes, so they ride beside its last
    /// round trip), but nothing the Mac sends is applied, and no reply's timeout starts, until
    /// `gate` says this phone's own check of the Mac passed; when it fails the channel just closes.
    public func bind(_ channel: (any LinkChannel)?, requestTimeout: Duration = .seconds(20),
                     until gate: (@Sendable () async -> Bool)? = nil) async {
        // The list kept by the last run is read first (a launch's first bind only): the watch
        // below follows from its position.
        if channel != nil, let restoring = listRestoring { await restoring.value }
        pumpTask?.cancel()
        restOfList?.cancel()
        restOfList = nil
        // A follow keeps what the last connection knew of the list (set once: an unbind comes first).
        if listCursor != nil, followKeeps == nil { followKeeps = (listWhole, missingIDs) }
        if listCursor == nil { followKeeps = nil }
        readingCursor = nil
        listFollowing?.cancel()
        listFollowing = nil
        toldSinceFollow = nil
        toldSinceWatch = []
        purgedSinceWatch = []
        droppedSinceWatch = false
        listWhole = false
        readingRest = false
        // Reads by id under way belong to the old connection: this one reads its pins again.
        if !resolvingIDs.isEmpty { resolvingIDs = [] }
        // What the old connection found missing may have come back while the phone was away:
        // this connection's list read (or a read by id) says again.
        if !missingIDs.isEmpty { missingIDs = [] }
        unreadSince = [:]
        deltas = AcpmuxDeltas()
        rowResyncs = []
        if let old = connection { Task { await old.close() } }
        connection = nil
        isReady = false
        lastError = nil
        refusedBind = nil
        downByRestart = false
        for source in liveSources { source.linkDown() }
        onScreenChannel = channel as? any OnScreenChats
        guard let channel else { return }
        let connection = AcpmuxConnection(channel: channel, held: gate != nil)
        self.connection = connection
        await connection.start()
        let notifications = connection.notifications
        pumpTask = Task { [weak self] in
            // Notifications wait, bounded, in the connection until the pairing passed (`admit`).
            if let gate, !(await gate()) { return }
            for await notification in notifications {
                guard self?.connection === connection else { return }
                self?.handle(notification)
            }
            let restarting = await connection.endedByRestart
            guard !Task.isCancelled, let self, self.connection === connection else { return }
            self.connection = nil
            self.isReady = false
            self.downByRestart = restarting
            self.lastError = self.lastError ?? "acpmux channel closed"
            ConnectivityTelemetry.shared.record(.hub, "channel_closed", outcome: .failure,
                                                fields: ["last_error": .text(self.lastError ?? ""),
                                                         "restarting": .flag(restarting)])
            for source in self.liveSources { source.linkDown() }
            self.onDown?()
        }
        do {
            // `initialize` and the first page go out together: acpmux answers a connection's
            // requests in order and the page needs nothing from `initialize`, so the chat list is
            // one round trip away, not two (ask-48f698fc26). The newest page only (CMUX-563): a
            // Mac with hundreds of chats sent its whole list (megabytes) before the phone was
            // ready. The rest is read after ready, below.
            let initializeID = try await connection.submit("initialize", .object([
                "protocolVersion": .number(1),
                "clientInfo": .object(["name": .string("cmux-ios"), "version": .string("1")]),
                "clientCapabilities": .object([:]),
                // Streamed text and row changes in their compact forms (`AcpmuxDeltas`), and no time
                // breakdown: the phone draws none in any attach or chat row on this connection (acpmux
                // `server/requests/time_breakdown_gate.rs`). A Mac that predates a key ignores it and
                // sends that part whole, as before.
                "_meta": .object(["acpmux": .object(AcpmuxDeltas.initializeMeta.merging(["omitTimeBreakdown": .bool(true)]) { $1 })]),
            ]), timeout: requestTimeout)
            // The list this hub already holds is followed from its position, not read again
            // (`AcpmuxHub+ListFollow.swift`); a Mac that cannot follow it answers the first page.
            let pageID = try await connection.submit("_acpmux/watch", watchParams, timeout: requestTimeout)
            if let gate, !(await gate()) {
                // The pairing failed: nothing this Mac sent is applied, and nothing is said here
                // (the pairing says why).
                if self.connection === connection { self.connection = nil }
                await connection.close()
                return
            }
            await connection.admit()
            let initialized = try await Self.reply(connection, initializeID, "initialize", timeout: requestTimeout)
            personInstance = initialized["_meta"]?["acpmux"]?["personInstance"]?.stringValue
            canListAccounts = initialized["_meta"]?["acpmux"]?["origin"] == .string("local")
            capabilities = Set((initialized["_meta"]?["acpmux"]?["capabilities"]?.arrayValue ?? []).compactMap(\.stringValue))
            features = Set((initialized["_meta"]?["acpmux"]?["features"]?.arrayValue ?? []).compactMap(\.stringValue))
            reasons = Set((initialized["_meta"]?["acpmux"]?["reasons"]?.arrayValue ?? []).compactMap(\.stringValue))
            var page = try await Self.reply(connection, pageID, "_acpmux/watch", timeout: requestTimeout)
            guard !(await connection.isClosed), self.connection === connection else { return }
            // A follow: the rows changed and gone since the position held, and nothing else read.
            var followed: (rows: Int, gone: Int)?
            if let keeps = followKeeps, AcpmuxListFollow(page) != nil {
                // The rows the last run kept are what this follow continues.
                takeRestoredRows()
                if listWhole != keeps.whole { listWhole = keeps.whole }
                if missingIDs != keeps.missing { missingIDs = keeps.missing }
                switch try await readFollow(page, on: connection, told: { [weak self] in self?.toldSinceWatch ?? [] },
                                            timeout: requestTimeout) {
                case let .followed(rows, gone): followed = (rows, gone)
                // The Mac's log moved past the position between two follows: its list, as below.
                case let .list(reply): page = reply
                }
                guard !(await connection.isClosed), self.connection === connection else { return }
            }
            followKeeps = nil
            // The Mac answered its list: the rows the last run kept are not this list's.
            restoredRows = nil
            var first: (rows: [JSONValue], cursor: String?) = ([], nil)
            var firstIDs: Set<String> = []
            if followed == nil {
                // The list is read from its first page: no position is held until its end.
                listCursor = nil
                if listWhole { listWhole = false }
                if !missingIDs.isEmpty { missingIDs = [] }
                first = (rows: try AcpmuxConnection.pageRows(page), cursor: try AcpmuxConnection.nextCursor(page))
                firstIDs = applyFirstPage(first.rows, whole: first.cursor == nil)
                readingCursor = capabilities.contains(Self.followCapability) ? AcpmuxListCursor(page) : nil
            }
            let next = sessions
            isReady = true
            lastError = nil
            let waiters = readyWaiters
            readyWaiters = [:]
            for waiter in waiters.values { waiter.resume(returning: true) }
            log.info("acpmux ready, \(next.count, privacy: .public) sessions")
            ConnectivityTelemetry.shared.record(.hub, "ready", outcome: .success, fields: [
                "sessions": .number(Double(next.count)),
                // The Mac's own Full-access setting for this phone, for diagnosis only: the phone
                // filters nothing by it (T45); the Mac decides each request.
                "full_access": .flag(initialized["_meta"]?["acpmux"]?["fullAccess"] == .bool(true)),
                "capabilities": .number(Double(capabilities.count)),
                // The list was followed from the position held, not read (`list_follow` has the rows).
                "followed": .flag(followed != nil),
            ], detail: capabilities.sorted().joined(separator: ","))
            for source in liveSources { source.linkUp() }
            openChatsChanged(again: true)
            onWatchEvent?(.sessionsLoaded(Array(next.values)))
            if let followed {
                log.info("acpmux list followed, \(followed.rows, privacy: .public) rows, \(followed.gone, privacy: .public) gone")
                ConnectivityTelemetry.shared.record(.hub, "list_follow", outcome: .success, fields: [
                    "rows": .number(Double(followed.rows)), "gone": .number(Double(followed.gone)), "refresh": .flag(false),
                ])
                // A kept chat the follow did not bring: missing when the list is whole, else read by id.
                resolvePins()
            } else if let cursor = first.cursor {
                readingRest = true
                restOfList = Task { [weak self] in
                    await self?.readRest(after: cursor, on: connection, firstPage: firstIDs, timeout: requestTimeout)
                }
            } else {
                // The whole list: a pinned chat it does not hold is missing.
                listRead(from: readingCursor)
                resolvePins()
            }
            // With a cursor, only the page's chats: older rows kept from the last connection carry
            // a stale `lastSeq`; the rest seeds the others once read. After a follow every row
            // held is current, so every waiting chat is seeded.
            await seedPending(connection, requestTimeout: requestTimeout, among: first.cursor == nil ? nil : firstIDs)
            try Task.checkCancellation()
        } catch {
            guard self.connection === connection else { return }
            self.connection = nil
            readingRest = false
            restOfList?.cancel()
            isReady = false
            lastError = LinkController.reason(error)
            // The Mac refused the fresh channel as a removal too: the messages held for an older
            // Mac's `device.revoked` come back with it (``AcpmuxSessionSource/reopenRefused(_:)``).
            refusedBind = error as? AcpmuxConnection.RPCError
            if let refused = refusedBind, refused.reason == AgentStartCopy.removedReason {
                for source in liveSources { source.reopenRefused(refused) }
            }
            for source in liveSources { source.linkDown() }
            await connection.close()
            log.error("acpmux bind failed: \(String(describing: error), privacy: .public)")
            // A bind cancelled by a newer link is not a failure.
            if !Task.isCancelled, !(error is CancellationError) {
                let code: ConnectivityEvent.Value = (error as? LinkError).map { ConnectivityEvent.Value.safeCode($0.code) } ?? .code("other")
                ConnectivityTelemetry.shared.record(.hub, "bind_failed", outcome: .failure,
                                                    fields: ["error_code": code, "reason": .text(lastError ?? "")],
                                                    detail: String(describing: error))
                onDown?()
            }
        }
    }

    /// Asks that were already open before this connection watched: acpmux
    /// notifies `permission_pending` only for new ones, so read each waiting
    /// session's permission records and report those with no decision.
    /// `among`: only those chats (nil: every chat).
    /// In list order, newest first (``seedOrder(_:)``): the Feed puts each ask it is told of above
    /// the ones before it, so the same chats make the same Feed on every launch.
    func seedPending(_ connection: AcpmuxConnection, requestTimeout: Duration, among: Set<String>? = nil) async {
        let waiting = sessions.values.filter { session in session.pendingPermissions > 0 && among.map({ $0.contains(session.id) }) != false }
        for session in Self.seedOrder(waiting) {
            guard !Task.isCancelled, self.connection === connection else { return }
            guard let page = try? await connection.request("_acpmux/events", .object([
                "sessionId": .string(session.id),
                "beforeSeq": .number(Double(session.lastSeq + 1)),
                "limit": .number(200),
                "kinds": .array([.string("permission_request"), .string("permission_decision")]),
            ]), timeout: requestTimeout) else { continue }
            let records = page["events"]?.arrayValue ?? []
            let decided = Set(records.compactMap { record -> String? in
                record["kind"]?.stringValue == "permission_decision" ? record["msg"]?["permissionId"]?.stringValue : nil
            })
            for record in records where record["kind"]?.stringValue == "permission_request" {
                guard let id = record["msg"]?["permissionId"]?.stringValue, !decided.contains(id),
                      let request = record["msg"]?["request"] else { continue }
                onWatchEvent?(.permissionPending(sessionID: session.id, permissionID: id, request: request))
            }
        }
    }

    /// Chats in the order acpmux lists them, newest first (`updatedAt`, then the turn's end; ties
    /// by id). The hub holds its rows in a dictionary, whose order changes from launch to launch.
    static func seedOrder(_ sessions: [AcpmuxSession]) -> [AcpmuxSession] {
        sessions.sorted { lhs, rhs in
            let l = lhs.updatedAt ?? lhs.lastTurnEndedAt ?? .distantPast
            let r = rhs.updatedAt ?? rhs.lastTurnEndedAt ?? .distantPast
            return l != r ? l > r : lhs.id < rhs.id
        }
    }

    /// Waits until a channel is bound and watched (`isReady`), for at most
    /// `timeout` on `clock`. False on timeout or cancellation.
    public func waitUntilReady(timeout: Duration, clock: any Clock<Duration>) async -> Bool {
        if isReady { return true }
        let id = UUID()
        let timer = Task { @MainActor [weak self] in
            try? await clock.sleep(for: timeout)
            self?.resumeWaiter(id, false)
        }
        defer { timer.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if isReady || Task.isCancelled {
                    continuation.resume(returning: isReady)
                } else {
                    readyWaiters[id] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resumeWaiter(id, false) }
        }
    }

    /// The Mac's session is gone (another team, the Mac removed): nobody waits on it.
    public func cancelWaiters() {
        let waiters = readyWaiters
        readyWaiters = [:]
        for waiter in waiters.values { waiter.resume(returning: false) }
    }

    private func resumeWaiter(_ id: UUID, _ ready: Bool) {
        readyWaiters.removeValue(forKey: id)?.resume(returning: ready)
    }

    /// A request on the current channel. While the channel is coming back it waits for it
    /// (``readyGrace``); an idempotent read that stalls or loses its channel is retried once on a
    /// fresh one (`AcpmuxHub+Steady.swift`), so a blip never reaches the person as an error.
    public func request(_ method: String, _ params: JSONValue) async throws -> JSONValue {
        try await steady(method, stallWatch: true) { try await $0.request(method, params) }
    }

    public func request(_ method: String, _ params: JSONValue, timeout: Duration) async throws -> JSONValue {
        try await steady(method, stallWatch: true) { try await $0.request(method, params, timeout: timeout) }
    }

    /// One request on the channel as it is: no wait, no retry, no recovery. For probes of the
    /// channel itself (the Feed's Retry), which must not recover the channel they test.
    public func requestOnce(_ method: String, _ params: JSONValue, timeout: Duration) async throws -> JSONValue {
        guard let connection else { throw LinkError(code: "offline", message: "Not connected to the Mac") }
        return try await connection.request(method, params, timeout: timeout)
    }

    /// ``AcpmuxConnection/wholeList(_:_:timeout:)`` on the current connection. A long list
    /// takes as long as it takes (no stall watch); a lost channel is retried once.
    public func wholeList(_ method: String, _ params: [String: JSONValue], timeout: Duration) async throws -> [JSONValue] {
        try await steady(method, stallWatch: false) { try await $0.wholeList(method, params, timeout: timeout) }
    }

    /// ``AcpmuxConnection/submit(_:_:)`` on the current connection: returns once the request
    /// is written, with the connection that answers it. Waits for a channel that is coming back;
    /// never retried (a submit is a send).
    public func submit(_ method: String, _ params: JSONValue) async throws -> (AcpmuxConnection, Int) {
        let connection = try await readyConnection()
        return (connection, try await connection.submit(method, params))
    }

    public func notify(_ method: String, _ params: JSONValue) async throws {
        let connection = try await liveConnection()
        try await connection.notify(method, params)
    }

    /// Reuse a complete replay; after its budget expires, a new reader gets a fresh
    /// attach instead of a suffix whose first deltas have no message to append to.
    public func source(sessionID: String, summary: AgentSessionSummary) -> AcpmuxSessionSource {
        let existing = (sources[sessionID] ?? []).compactMap(\.source)
        if let source = existing.last(where: { !$0.replay.requiresResync }) { return source }
        let source = AcpmuxSessionSource(hub: self, sessionID: sessionID, summary: summary)
        sources[sessionID] = (existing + [source]).map { WeakSource(source: $0) }
        // An open chat stays held (MEM-CAP): one the hub does not hold is read by id.
        if sessions[sessionID] == nil { resolvePins() }
        return source
    }

    // A retained source can have readers using a freshly attached replay generation.
    // Session actions must reach them as well as readers of the original generation.
    func emitLocal(_ event: AgentSessionEvent, sessionID: String) {
        for entry in sources[sessionID] ?? [] { entry.source?.receiveLocal(event) }
    }

    fileprivate func refreshPermissions(sessionID: String) {
        for entry in sources[sessionID] ?? [] { entry.source?.refill() }
    }

    fileprivate func loadEarlierHistory(sessionID: String) {
        for entry in sources[sessionID] ?? [] { entry.source?.loadEarlierHistoryPage() }
    }

    /// `_acpmux/permission_respond`. Throws the server's refusal (a remote
    /// connection may deny or cancel; an allow needs the Mac's person proof).
    public func respond(sessionID: String, permissionID: String, optionID: String?, answers: JSONValue? = nil) async throws {
        var params: [String: JSONValue] = ["sessionId": .string(sessionID), "permissionId": .string(permissionID)]
        if let optionID { params["optionId"] = .string(optionID) }
        if let answers { params["answers"] = answers }
        if let optionID, let meta = try await signedMeta(sessionID: sessionID, permissionID: permissionID,
                                                         optionID: optionID, answers: answers) {
            params["_meta"] = meta
        }
        _ = try await request("_acpmux/permission_respond", .object(params))
    }

    /// The sudo card's answer (acpmux hub/elevation.rs): `_acpmux/secret_submit` with the
    /// password and this phone's signature over the card's id, `card_provide` and the card's
    /// nonce (acpmux `Hub::card_answer_signed`); a Deny sends no value and needs no signature.
    /// The password goes in the request only, never in a log line or an error.
    public func answerElevation(sessionID: String, ask: AgentElevationAsk, password: AgentSecretText?) async throws {
        var params: [String: JSONValue] = ["sessionId": .string(sessionID), "secretId": .string(ask.id)]
        if let password {
            guard let approver else { throw ApproverUnsupported() }
            let sign = try await approver.authorize("Run \(ask.commandLine) as root")
            let expiresAt = Int(approver.now().timeIntervalSince1970 + ApprovalPayload.lifetime)
            let payload = ApprovalPayload(
                instance: ask.instance, macDevice: approver.macDevice, approver: approver.phoneID,
                session: sessionID, permission: ask.id, option: Self.elevationOption, nonce: ask.nonce,
                expiresAt: expiresAt)
            params["_meta"] = payload.meta(signature: try sign(payload.message))
            params["value"] = .string(password.value)
        }
        _ = try await request("_acpmux/secret_submit", .object(params))
    }

    /// The option a phone signs for a sudo card's Approve (acpmux `secrets::CARD_PROVIDE`).
    static let elevationOption = "card_provide"

    /// Answers a question with the harness-shaped reply, signed like an Allow.
    public func answer(_ question: AgentQuestion, with answer: AgentQuestionAnswer) async throws {
        let reply = try question.reply(answer)
        var params = try AcpmuxRecords.convert(reply.params, to: JSONValue.self)
        if case .object(var object) = params, let session = object["sessionId"]?.stringValue,
           let permission = object["permissionId"]?.stringValue, let option = object["optionId"]?.stringValue,
           let meta = try await signedMeta(sessionID: session, permissionID: permission, optionID: option,
                                           answers: object["answers"], reason: Self.answerReason(question, answer)) {
            object["_meta"] = meta
            params = .object(object)
        }
        _ = try await request("_acpmux/permission_respond", params)
    }

    /// `_meta` for an Allow or an answer signed with the approval key; nil for a reject option (never signed), an unpaired phone or a
    /// prompt that is no longer pending (acpmux then refuses or not-founds it).
    func signedMeta(sessionID: String, permissionID: String, optionID: String, answers: JSONValue?,
                    reason answerReason: String? = nil) async throws -> JSONValue? {
        guard let approver else { return nil }
        let info = try await request("_acpmux/info", .object(["sessionId": .string(sessionID)]))
        guard let pending = info["pending"]?.arrayValue?.first(where: { $0["permissionId"]?.stringValue == permissionID }) else {
            return nil
        }
        let options = pending["request"]?["options"]?.arrayValue ?? []
        let kind = options.first { $0["optionId"]?.stringValue == optionID }?["kind"]?.stringValue ?? ""
        if kind.hasPrefix("reject") { return nil }
        // A prompt with no nonce comes from an acpmux before phone approvals: an unsigned
        // Allow would only be refused with advice that does not apply to a paired phone.
        guard let nonce = pending["decisionNonce"]?.stringValue,
              let instance = pending["personInstance"]?.stringValue ?? personInstance else { throw ApproverUnsupported() }
        // A prompt of another daemon run than this Mac's is a peer's (a chat opened with `--host`), as the
        // Mac app decides. The peer counts only a one-time allow from this phone, as the Mac's own signer
        // checks first (`signPeerAllow`): anything else is refused here, before the key is asked.
        let peer = personInstance.map { instance != $0 } ?? false
        if peer, !Self.peerMayAllow(pending["request"], optionID: optionID) { throw PeerAllowOnceOnly() }
        let title = pending["request"]?["toolCall"]?["title"]?.stringValue ?? ""
        // What is approved: the chosen answers, or the Mac's own title (review M1, L3).
        let reason = answers != nil ? (answerReason ?? "Send your answer to the agent") : Self.allowReason(title: title)
        let sign = try await approver.authorize(reason)
        // The expiry starts once the signer returned.
        let expiresAt = Int(approver.now().timeIntervalSince1970 + ApprovalPayload.lifetime)
        // The peer checks it as one of this Mac's enrolled phones, against its own run.
        if peer {
            let payload = PeerApprovalPayload(
                instance: instance, approver: PeerApprovalPayload.peerID(macDevice: approver.macDevice, phone: approver.phoneID),
                session: info["sessionId"]?.stringValue ?? sessionID, permission: permissionID,
                toolCall: pending["request"]?["toolCall"]?["toolCallId"]?.stringValue ?? "", option: optionID, nonce: nonce,
                expiresAt: expiresAt, answers: answers)
            return payload.meta(signature: try sign(payload.message))
        }
        let payload = ApprovalPayload(
            instance: instance, macDevice: approver.macDevice, approver: approver.phoneID,
            session: info["sessionId"]?.stringValue ?? sessionID, permission: permissionID, option: optionID, nonce: nonce,
            expiresAt: expiresAt, answers: answers)
        return payload.meta(signature: try sign(payload.message))
    }

    /// Whether a peer could count this phone's signature for `optionID` (acpmux `mac_approvers::may_allow`): the
    /// option offered once, as a one-time allow, of a prompt that is not a plan or a mode switch (each widens
    /// what runs). The peer still checks the rest; this only keeps the phone from asking for a signature that
    /// can never count.
    nonisolated static func peerMayAllow(_ request: JSONValue?, optionID: String) -> Bool {
        let offered = (request?["options"]?.arrayValue ?? []).filter { $0["optionId"]?.stringValue == optionID }
        guard offered.count == 1, offered.first?["kind"]?.stringValue == "allow_once" else { return false }
        let tool = request?["toolCall"]
        let widens = tool?["kind"]?.stringValue == "switch_mode"
            || tool?["_meta"]?["claude"]?["tool"]?.stringValue == "ExitPlanMode"
        return !widens
    }

    /// The approval reason of an answer: the labels (and free text) chosen, so
    /// the person approves what is sent, not what a notification said.
    nonisolated static func answerReason(_ question: AgentQuestion, _ answer: AgentQuestionAnswer) -> String {
        var parts: [String] = []
        for item in question.items {
            guard let selection = answer.selections[item.id] else { continue }
            parts += item.options.filter { selection.optionIDs.contains($0.id) }.map(\.label)
            if let other = selection.other { parts.append(other) }
        }
        guard !parts.isEmpty else { return "Send your answer to the agent" }
        return "Answer “\(cut(parts.joined(separator: ", "), 80))”"
    }

    /// The approval reason of an Allow: the Mac's own title, marked when cut.
    nonisolated static func allowReason(title: String) -> String {
        title.isEmpty ? "Allow the agent's request" : "Allow “\(cut(title, 80))”"
    }

    private nonisolated static func cut(_ text: String, _ max: Int) -> String {
        text.count <= max ? text : String(text.prefix(max - 1)) + "…"
    }

    /// Records the person's Trust Folder for `cwd` (acpmux `acp.trust.set`, level `trusted`), the
    /// answer to the trust question the Mac's pane asks before an agent starts in a folder nobody
    /// answered for. The phone answers it itself (T45); a refusal the Mac sends is thrown as it comes.
    /// `homeConfirmed`: the person chose the home folder itself as the chat's folder ("Start in your
    /// home folder?"), sent only then; acpmux refuses the home folder without it
    /// (`trust.home_unconfirmed`), and one that predates that rule reads `cwd` and `level` only.
    public func trustFolder(_ cwd: String, homeConfirmed: Bool = false) async throws {
        var params: [String: JSONValue] = ["cwd": .string(cwd), "level": .string("trusted")]
        if homeConfirmed { params["homeConfirmed"] = .bool(true) }
        _ = try await request("acp.trust.set", .object(params))
    }

    /// `cwd` as the Mac keys its folder trust (acpmux `acp.trust.get`'s `cwd`: links, `.` and `..`
    /// resolved, no last `/`), so a link to `/` or to the home folder is judged as that folder; nil
    /// when the Mac doesn't say.
    public func resolvedFolder(_ cwd: String) async -> String? {
        guard let answer = try? await request("acp.trust.get", .object(["cwd": .string(cwd)])),
              let resolved = answer["cwd"]?.stringValue, resolved.hasPrefix("/") else { return nil }
        return resolved
    }

    /// Whether the person marked `cwd` Don't Trust (acpmux `acp.trust.get`: its own decision,
    /// `untrusted`); the phone's trust question is then the Mac's receipt for that answer, with
    /// Trust Folder still offered, as the Mac's pane does (T45).
    public func isMarkedUntrusted(_ cwd: String) async throws -> Bool {
        let answer = try await request("acp.trust.get", .object(["cwd": .string(cwd)]))
        guard case .bool(true)? = answer["decided"] else { return false }
        return answer["level"]?.stringValue == "untrusted"
    }

    /// Declines a question (its reject option). A phone may always decline,
    /// while an answer needs the Mac's person proof.
    public func decline(_ question: AgentQuestion) async throws {
        guard let reply = question.declineReply() else {
            throw AcpmuxConnection.RPCError(code: 0, message: "This question can't be declined", reason: nil)
        }
        let params = try AcpmuxRecords.convert(reply.params, to: JSONValue.self)
        _ = try await request("_acpmux/permission_respond", params)
    }

    private func handle(_ notification: AcpmuxConnection.Notification) {
        let params = notification.params
        let sessionID = params["sessionId"]?.stringValue
        switch notification.method {
        case "_acpmux/event":
            let params = deltas.event(params)
            if let sessionID {
                for entry in sources[sessionID] ?? [] { entry.source?.receive(record: params) }
            }
        case "_acpmux/chunk":
            switch deltas.chunk(params) {
            case let .event(sessionID, params):
                for entry in sources[sessionID] ?? [] { entry.source?.receive(record: params) }
            case .unknownRef:
                // Its full event never came here (dropped, or from before this connection), and a
                // compact chunk does not say whose it is: every open chat reads on from its last
                // record, as for a lag. Attaching again has the Mac send the next chunk whole.
                ConnectivityTelemetry.shared.record(.hub, "chunk_unknown_ref", outcome: .failure)
                for source in liveSources { source.refill() }
            }
        case "_acpmux/session_patch":
            switch deltas.patch(params) {
            case let .changed(changed):
                sessionChanged(changed)
            case let .gap(sessionID):
                rowGap(sessionID)
            }
        case "_acpmux/session_changed":
            // A whole row: what a resync waited for, if one was asked.
            if !rowResyncs.isEmpty, let key = AcpmuxDeltas.key(params) { rowResyncs.remove(key) }
            sessionChanged(deltas.changed(params))
        case "_acpmux/harnesses_changed":
            onHarnessesChanged?(params)
        case "_acpmux/permission_pending":
            guard let sessionID, let permissionID = params["permissionId"]?.stringValue, let request = params["request"] else { return }
            onWatchEvent?(.permissionPending(sessionID: sessionID, permissionID: permissionID, request: request))
        case "_acpmux/lagged":
            if (params["dropped"]?.numberValue ?? 0) > 0 { droppedSinceWatch = true }
            // A list reply that went out after a `session_changed` (acpmux `send_serialized`,
            // `list_changed`) dropped nothing: that notice came before it and is applied above,
            // so nothing is read again, neither the list nor an open chat's history. Asking
            // again sent another whole list, which a busy acpmux followed with the same lag: a
            // 25 MB list about every minute without end, which held up the Mac's own chats
            // (2026-11-06; the Mac pane stops the same way, direct.ts `resyncAfterLag`).
            if params["reason"]?.stringValue == "list_changed", (params["dropped"]?.numberValue ?? 0) <= 0 { return }
            // Missed notifications: attached chats fill their gap, and watch runs again. The
            // chats first, before the next notification: a record after the dropped ones must
            // be held for the refill, not applied ahead of it.
            for source in liveSources { source.refill() }
            // The watch runs again; its reply is not read, so one row is asked for, not the list.
            Task { [weak self] in
                guard let self, let connection = self.connection else { return }
                _ = try? await connection.request("_acpmux/watch", .object(["enabled": .bool(true), "limit": .number(1)]))
            }
        default:
            break
        }
    }

    /// A chat row's mode: its `currentModeId`, else its `modes`' (the Mac's composer reads the
    /// row the same way, direct.ts `liveModes`). Nil when the row names none.
    nonisolated static func rowModeID(_ row: JSONValue) -> String? {
        let mode = row["currentModeId"]?.stringValue ?? row["modes"]?["currentModeId"]?.stringValue
        return mode?.isEmpty == false ? mode : nil
    }

    /// A chat's row, whole (`session_changed`, or a patch applied to the row held).
    private func sessionChanged(_ params: JSONValue) {
        guard let value = params["session"], let session = AcpmuxSession(value) else { return }
        let changed = sessions[session.id] != session
        let added = sessions[session.id] == nil
        setSession(session.id, session)
        toldSinceWatch.insert(session.id)
        toldSinceFollow?.insert(session.id)
        heard[session.id] = Date()
        if missingIDs.contains(session.id) { missingIDs.remove(session.id) }
        // A chat the hub did not hold (new, or one the cap let go): the oldest go past the cap.
        // Not for a purge: its row leaves below, so the held rows did not grow.
        if added, params["kind"]?.stringValue != "purged" { capSessions() }
        let kind = params["recordKind"]?.stringValue ?? params["kind"]?.stringValue ?? ""
        let seq = Int(params["seq"]?.numberValue ?? 0)
        // A title generated after the chat opened names it in the open chat too.
        if changed, let name = session.chatName { emitLocal(.update(.sessionInfo(title: name)), sessionID: session.id) }
        // The mode the chat runs in, as its row says (what the Mac's composer shows): a pick from
        // this phone, the Mac or a policy writes a `mode` record, which the chat's own stream never
        // carries (acpmux leaves it out of `transcript`); its row comes here.
        if let mode = Self.rowModeID(value) {
            for entry in sources[session.id] ?? [] { entry.source?.follow(modeID: mode) }
        }
        onWatchEvent?(.sessionChanged(session, recordKind: kind, seq: seq))
        if params["kind"]?.stringValue == "permission_resolved" { onWatchEvent?(.permissionResolved(sessionID: session.id)) }
        if params["kind"]?.stringValue == "purged" {
            setSession(session.id, nil)
            heard[session.id] = nil
            purgedSinceWatch.insert(session.id)
            if kept.contains(session.id) { missingIDs.insert(session.id) }
        }
    }

    /// A patch whose base is not the row held (one before it never came: acpmux dropped it for a
    /// slow connection, or let the row go). The row shown stays the last one applied, and the
    /// chat's row is asked for whole (`_acpmux/session_resync`, acpmux `server/session_patch.rs`):
    /// one row, once per chat until it comes; the patches after it build on it. Nothing else on
    /// the channel is read again.
    ///
    /// A Mac that cannot send it (one from before `session-changed-delta-v2` refuses the method;
    /// or the ask fails) leaves only a new connection to reset its side, so the channel is
    /// recovered once, as for a stalled read. The ask is made whatever the Mac said it serves: a
    /// gap can come before this connection's `initialize` reply is read.
    /// A hub with nothing to recover its channel (``onStall`` nil: Cloud chats, tests) keeps the
    /// row until the chat's next whole one (an attach, a detach).
    private func rowGap(_ sessionID: String) {
        guard let connection, !sessionID.isEmpty else { return }
        guard !rowResyncs.contains(sessionID) else { return }
        ConnectivityTelemetry.shared.record(.hub, "row_patch_gap", outcome: .failure)
        rowResyncs.insert(sessionID)
        Task { [weak self] in
            let reply = try? await connection.request("_acpmux/session_resync", .object(["sessionId": .string(sessionID)]))
            guard let self, self.connection === connection else { return }
            // Sent: the whole row came before this reply and took the chat out of `rowResyncs`.
            if reply?["sent"] == .bool(true) { return }
            self.rowResyncs.remove(sessionID)
            self.recoverRowGap(on: connection)
        }
    }

    private func recoverRowGap(on connection: AcpmuxConnection) {
        guard onStall != nil, rowGapRecovered !== connection else { return }
        rowGapRecovered = connection
        Task { [weak self] in
            await self?.recover(from: connection, why: "row_gap", method: "_acpmux/session_patch")
        }
    }
}

/// `AgentSessionSource` over acpmux: attach with the event stream, page
/// history back, then stream live records; intents become acpmux calls.
@MainActor
public final class AcpmuxSessionSource: AgentSessionSource {
    public private(set) var summary: AgentSessionSummary
    let sessionID: String
    public var boundSessionID: String? { sessionID }
    private weak var hub: AcpmuxHub?
    private let records: AcpmuxRecords
    private var continuations: [UUID: AsyncStream<AgentSessionEvent>.Continuation] = [:]
    /// Readers whose stream is still open (``events()``): a chat closing ends its stream, and
    /// with none left nothing waits for an older page (``readerLeft()``).
    private var readers = 0
    var hasReaders: Bool { readers > 0 }
    fileprivate var replay = AcpmuxReplay<AgentSessionEvent>(limit: AcpmuxSessionSource.replayEventLimit)
    /// The older turns longer than a page shown without their middle, by turn id, and what of
    /// each middle is read (`AcpmuxSessionSource+LongTurn.swift`).
    var longTurnFills: [String: AcpmuxLongTurnFill] = [:]
    private var lastSeq = 0
    /// The chat keeps the name its chat showed (acpmux titles.rs `KEPT`, a fork's title): its agent's own
    /// title events never rename it here, as acpmux never takes them for it.
    private var keepsName = false
    private var attached = false
    /// The phone started this session moments ago (``AcpmuxHub/noteStartedHere(_:)``).
    public var isStarting: Bool { hub?.startedHere.contains(sessionID) == true }
    public var awaitsFirstPrompt: Bool { hub?.firstPromptsInFlight.contains(sessionID) == true }
    /// The hub's link to the Mac is down (it is reconnecting): observed through `isReady`.
    public var isOffline: Bool { hub?.isReady != true }
    /// Sends a composer attachment into the session's folder as it is added (the chip's ring),
    /// waiting for the Mac's link when it is coming back; ``promptBlocks`` then links the path.
    public var attachmentUploader: AttachmentUploads.Uploader? {
        let cwd = baseDirectory
        let macName = summary.macName
        return { [weak hub] payload, name, progress in
            guard let hub, await hub.waitUntilReady(timeout: .seconds(120), clock: ContinuousClock()),
                  let link = hub.macLink else {
                throw LinkUpload.Failure(code: "offline", message: "Connect to \(macName) to send \(name).")
            }
            try Task.checkCancellation()
            let resume = LinkUpload.Resume { [weak hub] in
                guard let hub, await hub.waitUntilReady(timeout: .seconds(120), clock: ContinuousClock()) else { return nil }
                return await hub.macLink
            }
            return try await Self.upload(payload, name: name, cwd: cwd, link: link, macName: macName, resume: resume,
                                         progress: progress)
        }
    }
    private var attaching = false
    /// Records that arrive while attaching are applied after the attach page.
    private var held: [JSONValue] = []
    private var questions: [String: AgentQuestion] = [:]
    /// The raw records applied to this chat, newest 500 (the Event Inspector).
    let journal = AgentEventJournal()
    /// Replay is a cache, independent of how the Mac pages history.
    /// Keep enough room for a tail-first reattach's bounded pages and their record metadata.
    /// A prompt and result each add a sequence marker to the replay, so a 300-turn gap can
    /// legitimately exceed two thousand events even though it is only three wire pages.
    /// The cache remains bounded; once this budget is exhausted a later reader resyncs.
    static let replayEventLimit = 4_096
    /// The most records one history read returns.
    static let pageSize = 400
    /// Where a page record starts in the log: its own seq, or for a streamed reply's chunks that
    /// acpmux joined into one record (`joinChunks`, cmux-tui acpmux `hub/chunk_join.rs`) the seq
    /// of the first of them. The page before a record ends before this. The open and the older
    /// pages ask for joined chunks: as logged, a few words a record, the open's page of a chat
    /// whose newest turn was short after one long answer held that short turn alone (Aziz,
    /// 2026-12-06). An older Mac ignores the ask and sends each chunk, as before.
    static func firstSeq(_ record: JSONValue) -> Double? {
        record["msg"]?["_joinedFrom"]?.numberValue ?? record["seq"]?.numberValue
    }
    /// The open's byte cap, as the Mac's agent pane opens: a long chat draws its newest records
    /// after one small read. It used to read 2000 records in five round trips first (1.3-4.3 MB
    /// on the Mac's long chats), and a page that timed out threw the whole read away.
    static let openBytes = 128 * 1024
    /// Each older page's byte cap (``loadEarlierHistory()``, as the reader scrolls up).
    static let olderBytes = 256 * 1024
    /// A tool call record past this goes in a page with its output cut to its head
    /// (`toolOutputMaxBytes`, cmux-tui acpmux `hub/tool_output_cut.rs`), and is read whole when
    /// the person opens the output (``fullToolOutput(_:)``). A page always carries its records
    /// whole, so one 2 MB command log was a page nine times its byte cap, on the wire and in the
    /// parse. An older Mac ignores it and sends the record whole, as before.
    static let toolOutputMaxBytes = 64 * 1024
    /// The records a chat shows: acpmux's `transcript`, and by name the queue changes
    /// (Edit queued prompt, Move up / down, a held queue) that an older Mac's
    /// `transcript` leaves out, so the queue rows follow the Mac's queue; and Claude Code's API
    /// retries (a harness record, never `transcript`), so a retrying turn says so; and its
    /// `bookmarks` record, so a bookmark or pin made on the Mac shows here; and the agent's
    /// slash commands (`available_commands_update`, not `transcript` in acpmux `hub/paging.rs`),
    /// as the Mac's pane asks for them (webviews `attachParams.ts` `COMMANDS_KIND`): a list the
    /// agent sends after the chat opened (Claude Code's skills with its first turn, Codex's
    /// `$skill`s once its thread knows its folder, a skill added on disk) reaches the composer.
    /// Eight names: an older Mac refuses more.
    static let chatKinds: JSONValue = .array(
        ["transcript", "queue_updated", "queue_order", "queue_paused", "queue_resumed", "claude.system.api_retry", "bookmarks",
         "available_commands_update"]
            .map { .string($0) })
    /// The sudo card's records (acpmux `hub/elevation.rs`), asked for only from a Mac whose acpmux
    /// serves `elevation-cards-v1`: an older one refuses an attach with more than 8 kinds.
    static let elevationCapability = "elevation-cards-v1"
    static let chatKindsWithElevation: JSONValue = .array(
        (chatKinds.arrayValue ?? []) + [.string("elevation_request"), .string("elevation_decision")])

    /// For `AcpmuxSessionSource+LongTurn.swift`: the hub, the record mapper and the pages kept ahead.
    var linkHub: AcpmuxHub? { hub }
    var recordMapper: AcpmuxRecords { records }
    var keptAhead: ChatPagePrefetcher? { pagesAhead }

    /// Gives every reader `event` (none is kept for a reader that comes later).
    func yieldToReaders(_ event: AgentSessionEvent) {
        for continuation in continuations.values { continuation.yield(event) }
    }

    /// The kinds this chat's reads ask the Mac for.
    static func kinds(_ hub: AcpmuxHub) -> JSONValue {
        hub.capabilities.contains(elevationCapability) ? chatKindsWithElevation : chatKinds
    }
    /// A Mac that serves lean history pages (acpmux `events-lean-v1`): with `lean: true` a page
    /// leaves out what the chat never draws (output increments of calls whose output is in the
    /// same read, repeated chat names and limits, the record envelope's session id). Drawn the
    /// same as a whole page; the tap-to-load-full read stays whole.
    static let leanCapability = "events-lean-v1"
    /// `params` with `lean: true` when the Mac serves it: the history reads (older pages, a long
    /// turn's middle and ends), never the one-record full-output read.
    static func lean(_ params: [String: JSONValue], _ hub: AcpmuxHub) -> [String: JSONValue] {
        guard hub.capabilities.contains(leanCapability) else { return params }
        var params = params
        params["lean"] = .bool(true)
        return params
    }

    init(hub: AcpmuxHub, sessionID: String, summary: AgentSessionSummary) {
        self.hub = hub
        self.sessionID = sessionID
        self.summary = summary
        records = AcpmuxRecords(sessionID: sessionID)
        restoredPending = hub.pendingPrompts.load(pendingKey)
        keptPending = restoredPending
        restoreKept()
        if hub.isReady { linkUp() } else { sayNoLinkAtOpen() }
    }

    /// A chat opened with no link (a relaunch offline, the Mac asleep) that shows the turns this
    /// phone kept says so, as ``linkDown()`` does for a chat whose link drops while it is open:
    /// the chat's one line is then "Connecting to {Mac}…" with Retry. It said nothing, and the
    /// chat read its wait for history as a read in flight: "Updating…" for as long as the link
    /// stayed down (verdict V2b, 2026-12-13). The attach that lands says the session's own status.
    private func sayNoLinkAtOpen() {
        guard lastSeq > 0, !attached, !attaching else { return }
        emit(.status(.disconnected))
    }

    /// Reads the chat's history before its records come (``AgentSessionSource/loadsHistory``):
    /// until an attach catches up, the chat shows what this phone kept, or a loading state.
    public var loadsHistory: Bool { !attached }

    // MARK: Kept transcript (AgentTranscriptCache)

    /// The chat's key in the phone's transcript cache; nil when it keeps none (no account).
    private var keptKey: String? {
        AgentTranscriptCache.key(accountID: summary.accountID, macID: summary.macID, tabID: summary.id)
    }
    /// The newest records applied, oldest first, from a prompt: what the cache keeps.
    private var kept: [JSONValue] = []
    /// The Mac holds records older than `kept`'s first.
    private var keptEarlier = false
    /// The read of the whole kept copy behind a reopened chat's first frame (`restoreKept`). An
    /// older read with the link down waits for it: a scroll up right after the reopen finds the
    /// turns above the first frame, where it would have found neither them nor a page on disk.
    private var wholeKept: Task<Void, Never>?
    /// The kept records are being read from disk: the attach waits, so it reads on from them.
    private var restoring = false
    /// The chat shows restored kept records and has not caught up since (``CatchUpRead/fromKept``).
    private var keptRestored = false
    /// Kept records are being applied: their asks are not shown (they may have been answered
    /// since); the attach reply's pending list brings back the ones still open.
    private var applyingKept = false

    /// Shows the records this phone kept for the chat at once (from memory in the same turn,
    /// else after a read off the main thread), so the attach that follows reads only what came
    /// after them (`lastSeq`), as a reattach does.
    private func restoreKept() {
        guard let cache = hub?.transcriptCache, let key = keptKey else { return }
        if let entry = cache.cached(key) {
            restore(entry)
            return
        }
        // The newest kept turns from the head file in this turn, so the reopened chat's first
        // frame draws them; the whole kept copy is read off the main thread only to keep saving
        // it whole (its older turns come from the Mac as the reader scrolls up, as for any page).
        if let head = cache.firstScreen(key) {
            restore(head)
            guard head.earlier, keptRestored else { return }
            let headSeq = head.lastSeq
            wholeKept = Task { [weak self] in
                guard let whole = await cache.load(key), let self, self.keptRestored, whole.sessionID == self.sessionID,
                      whole.lastSeq == headSeq, whole.records.count > head.records.count else { return }
                let newer = self.kept.filter { Int($0["seq"]?.numberValue ?? 0) > headSeq }
                self.kept = whole.records + newer
                self.keptEarlier = whole.earlier
                // With no link, the turns above the first frame come from these.
                self.notKeptBefore = nil
            }
            return
        }
        restoring = true
        Task { [weak self] in
            let entry = await cache.load(key)
            guard let self else { return }
            self.restoring = false
            if let entry { self.restore(entry) }
            if self.hub?.isReady == true { self.linkUp() } else { self.sayNoLinkAtOpen() }
        }
    }

    /// Applies kept records as the chat's history (one batch), when they are this session's and
    /// nothing was applied yet.
    private func restore(_ entry: AgentTranscriptEntry) {
        guard entry.sessionID == sessionID, lastSeq == 0, !attaching, !entry.records.isEmpty else { return }
        log.info("restore \(self.sessionID, privacy: .public): \(entry.records.count, privacy: .public) kept records through \(entry.lastSeq, privacy: .public)")
        beginHistory()
        emit(.earlierHistory(entry.earlier))
        earlierBefore = entry.earlier ? entry.records.first(where: Self.isPrompt)?["seq"]?.numberValue.map { Int($0) } : nil
        earlierCarry = []
        heldEarlier = nil
        dropFirstPage()
        keptEarlier = entry.earlier
        keptRestored = true
        applyingKept = true
        for record in entry.records { apply(record: record) }
        applyingKept = false
        endHistory()
    }

    /// Why the turns this chat shows can't be caught up from (the kept copy is "too old", or the
    /// Mac's log "rewound" past them), while the newest page is read to take their place. They stay
    /// on screen until that page is here (``dropKept(because:)`` then runs in the turn that applies
    /// it): dropped when the gap was found, the rebuilt chat had nothing to draw and said
    /// "Loading chat…" for the length of that read, over a transcript already drawn (a launch,
    /// 2026-12-04).
    private var staleKept: String?

    /// The kept copy is too old to catch up from (or the Mac's log went back past it): this source
    /// forgets it and everything it applied, its readers stop (a store showing the kept turns would
    /// otherwise get the newest page on top of them) and the chat's store is rebuilt. Called with the
    /// newest page in hand (``staleKept``), which the caller applies next in the same turn, so the
    /// rebuilt store opens on it.
    private func dropKept(because why: String = "too old") {
        staleKept = nil
        log.info("kept copy of \(self.sessionID, privacy: .public) \(why, privacy: .public) at \(self.lastSeq, privacy: .public): opening on the newest page")
        keptRestored = false
        gapTask?.cancel()
        gapTask = nil
        gapFill = nil
        gapCost = nil
        gapFailures = 0
        lastSeq = 0
        // What the person saw is counted again on the log it opens on.
        seenEpoch += 1
        seenSent = 0
        seenWaiting = 0
        replay = AcpmuxReplay<AgentSessionEvent>(limit: Self.replayEventLimit)
        openChunk = nil
        openChunkText = ""
        kept = []
        keptEarlier = false
        earlierBefore = nil
        earlierCarry = []
        stopEarlier()
        for fill in longTurnFills.values { fill.task?.cancel() }
        longTurnFills = [:]
        pagesAhead?.forget()
        dropFirstPage()
        seenPermissions = []
        listedPermissions = []
        questions = [:]
        if let key = keptKey { hub?.transcriptCache?.forget(key) }
        if let key = firstPageKey { hub?.transcriptCache?.forget(key) }
        for continuation in continuations.values { continuation.finish() }
        continuations = [:]
        readers = 0
        onReset?()
    }

    /// Runs when the source dropped its kept copy (``dropKept()``): the chat's store is built again
    /// on it. Set by the coordinator; tests read it.
    var onReset: (@MainActor () -> Void)?

    /// Records kept in memory past the cache's own bound before they are cut (the cache cuts
    /// its copy again by bytes).
    private var keptLimit: Int { hub?.transcriptCache?.recordLimit ?? 600 }

    private func keep(_ record: JSONValue) {
        guard hub?.transcriptCache != nil, keptKey != nil else { return }
        kept.append(record)
        if kept.count > keptLimit * 2 {
            kept = AgentTranscriptCache.fromPrompt(Array(kept.suffix(keptLimit)))
            keptEarlier = true
        }
    }

    /// Hands the kept records to the cache (it writes them to disk shortly after, bounded).
    private func saveKept() {
        guard let cache = hub?.transcriptCache, let key = keptKey, !kept.isEmpty else { return }
        cache.save(key, sessionID: sessionID, earlier: keptEarlier, records: kept)
    }

    public func events() -> AsyncStream<AgentSessionEvent> { reader(holdingFirst: false).later }

    /// The batch a reader starts from comes back as `held`, for the chat store to apply in its
    /// own init: a reopened chat's first frame draws the turns this phone kept.
    public func openEvents() -> (held: [AgentSessionEvent], later: AsyncStream<AgentSessionEvent>) {
        reader(holdingFirst: true)
    }

    /// A new reader: the batch it starts from (yielded first, or returned as `held`) and its stream.
    private func reader(holdingFirst: Bool) -> (held: [AgentSessionEvent], later: AsyncStream<AgentSessionEvent>) {
        let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream(bufferingPolicy: .unbounded)
        // Flushing can exhaust the cache: decide whether to resync afterwards.
        flushOpenChunk()
        if replay.requiresResync {
            guard let hub else {
                continuation.yield(.clientError("Reconnect to load this chat."))
                continuation.finish()
                return ([], stream)
            }
            let source = hub.source(sessionID: sessionID, summary: summary)
            let opened = holdingFirst ? source.openEvents() : (held: [], later: source.events())
            let upstream = opened.later
            let task = Task {
                defer { withExtendedLifetime(source) {} }
                for await event in upstream { continuation.yield(event) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
            return (opened.held, stream)
        }
        // A reader made after the attach caught up starts current in the same batch. A message
        // waiting for the link shows after what the Mac sent (``ShownPrompt``).
        let waitingRows = shownEvents()
        var first: AgentSessionEvent?
        if !replay.events.isEmpty || !waitingRows.isEmpty {
            first = .batch(replay.events + waitingRows + (attached ? [.historyLoading(false)] : []))
        } else if attached {
            first = .historyLoading(false)
        }
        var start: [AgentSessionEvent] = []
        if !accountChoices.isEmpty { continuation.yield(.accountsAvailable(accountChoices)) }
        if let first {
            if holdingFirst { start = [first] } else { continuation.yield(first) }
        }
        let id = UUID()
        continuations[id] = continuation
        readers += 1
        // An earlier run's messages wait for a reader (one that comes back goes to its composer).
        if attached, !restoredPending.isEmpty { Task { @MainActor [weak self] in self?.resumePending() } }
        if readers == 1 {
            hub?.openChatsChanged()
            pagesAhead?.readerCame()
            if attached { refreshAccounts() }
        }
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.continuations.removeValue(forKey: id)
                self?.readerLeft()
            }
        }
        // The Mac refused a pick made before the chat opened here (its start's): the first reader says why.
        if let refused = hub?.takeRefusedPicks(sessionID) { continuation.yield(.clientError(refused)) }
        // A read that is failing now: this reader shows it until it is taken back.
        if let loadFailure { continuation.yield(.loadFailed(loadFailure)) }
        return (start, stream)
    }

    /// A reader's stream ended (its chat closed, or ``dropKept()`` ended it): with no reader left,
    /// the older read on the wire is cancelled and the page held ahead is let go. A chat that
    /// opens again asks for its own.
    private func readerLeft() {
        readers -= 1
        guard readers <= 0 else { return }
        readers = 0
        accountRefreshTask?.cancel()
        stopEarlier()
        pagesAhead?.readersLeft()
        hub?.openChatsChanged()
    }

    /// Keep route changes ordered with messages, including when an attachment is uploading.
    /// A send made during a failed change gets its draft back instead of using the old account.
    private func queueAccountSwitch(_ id: String?, stopWork: Bool, hub: AcpmuxHub) {
        let previous = promptChain
        let pending = accountSwitch
        let request = Task<AccountSwitchOutcome, Never> { [weak self] in
            await previous?.value
            _ = await pending?.value
            guard let self, !Task.isCancelled, hub.isReady, hub.canListAccounts else {
                return .refused(String(localized: "mobile.live.accountSwitch.macUnavailable", defaultValue: "The account could not be changed while the Mac was unavailable.", bundle: .module))
            }
            return await self.switchAccount(id, stopWork: stopWork, hub: hub)
        }
        accountSwitch = request
        Task { [weak self] in
            let outcome = await request.value
            guard let self else { return }
            // A fork was made whatever was picked since: it is always shown.
            if case .forked(let fork) = outcome { self.emitLocal(.continuedInFork(fork)) }
            guard self.accountSwitch == request else { return }
            self.accountSwitch = nil
            if case .refused(let reason) = outcome { self.emitLocal(.clientError(reason)) }
            self.refreshAccounts()
        }
    }

    enum AccountSwitchOutcome: Sendable {
        case switched
        /// The chat goes on in this fork (``AgentSessionEvent/continuedInFork(_:)``).
        case forked(String)
        case refused(String)

        /// Why a message sent after the pick comes back to the composer.
        var heldPromptReason: String? {
            switch self {
            case .switched: nil
            case .forked: String(localized: "mobile.live.accountSwitch.continued", defaultValue: "This chat continues in a copy on the new account. Open it from Chats.", bundle: .module)
            case .refused(let reason): reason
            }
        }
    }

    private func switchAccount(_ id: String?, stopWork: Bool, hub: AcpmuxHub) async -> AccountSwitchOutcome {
        let session = JSONValue.string(sessionID)
        let route = id.map(JSONValue.string) ?? .null
        do {
            var params: [String: JSONValue] = ["sessionId": session, "routeId": route,
                                               "when": .string(stopWork ? "now" : "after-turn")]
            if stopWork { params["stopWork"] = .bool(true) }
            let reply = try await hub.request("_acpmux/chat/route.set", .object(params))
            guard reply["routeId"] == route else {
                return .refused(String(localized: "mobile.live.accountSwitch.unconfirmed", defaultValue: "The Mac did not confirm the account change.", bundle: .module))
            }
            return .switched
        } catch let error as AcpmuxConnection.RPCError where error.reason == "route.account_home_mismatch" {
            // The accounts keep their sessions in separate folders: the chat goes on in a fork, as
            // on the Mac's pane. When clearing a chat override ("Mac default"), fork onto the
            // resolved workspace/family/global default rather than always sending `null` (which
            // forks onto the built-in CLI login). Its own turn stops only once the fork exists.
            let forkRoute: JSONValue
            if let id {
                forkRoute = .string(id)
            } else if error.hasTargetRouteID {
                forkRoute = error.targetRouteID.map(JSONValue.string) ?? .null
            } else {
                forkRoute = inheritedDefaultRouteID.map(JSONValue.string) ?? .null
            }
            do {
                let reply = try await hub.request("acp.session.fork", .object(["sessionId": session, "live": .bool(true), "routeId": forkRoute]),
                                                  timeout: .seconds(60))
                guard let fork = reply["sessionId"]?.stringValue, !fork.isEmpty else {
                    return .refused(String(localized: "mobile.live.accountSwitch.unconfirmed", defaultValue: "The Mac did not confirm the account change.", bundle: .module))
                }
                if stopWork { try? await hub.notify("session/cancel", .object(["sessionId": session])) }
                return .forked(fork)
            } catch {
                return .refused(Self.message(error, macName: summary.macName))
            }
        } catch {
            return .refused(Self.message(error, macName: summary.macName))
        }
    }

    public func send(_ intent: AgentClientIntent) {
        guard let hub else { return }
        let session = JSONValue.string(sessionID)
        if case .prompt(let text, let attachments, let steer, let promptID, let resend) = intent {
            // Every message shows at once, where the Mac's record of it will draw (Aziz, 2026-12-11:
            // "I want to see my message appear in the gui instantly", not once the Mac has answered):
            // the chat's new turn, a steer in the running turn, or a row of its queue. The Mac's own
            // record takes its place in one change (``swapShown``); one that never goes comes back to
            // the composer (``giveBack``). Before, only a message that would wait showed (the link
            // down, or a chat this phone just started: I62), and one sent on a live link drew nothing
            // until the Mac's record came back over the link.
            show(text: text, attachments: attachments, promptID: promptID, steer: steer)
            // Messages reach the Mac in the order they were sent: each waits for the one before
            // it to be written (or held) before its own goes (an upload can take a while).
            let sentAt = now()
            let previous = promptChain
            let routeSwitch = accountSwitch
            promptChain = Task { [weak self] in
                await previous?.value
                let refusal = await routeSwitch?.value.heldPromptReason
                guard let self else { return }
                if let refusal {
                    self.giveBack(text: text, attachments: attachments, promptID: promptID, reason: refusal)
                    return
                }
                let blocks: [JSONValue]
                do {
                    blocks = try await self.promptBlocks(text: text, attachments: attachments, hub: hub)
                } catch {
                    // Stopped while it uploaded: it came back to the composer already.
                    if self.stoppedPromptIDs.remove(promptID) != nil { return }
                    self.giveBack(text: text, attachments: attachments, promptID: promptID,
                                  reason: AcpmuxSessionSource.message(error, macName: self.summary.macName))
                    return
                }
                await self.sendPrompt(HeldPrompt(text: text, attachments: attachments, promptID: promptID,
                                                 steer: steer, resend: resend, blocks: blocks, at: sentAt))
            }
            return
        }
        // Stop on the turn shown for a message still waiting for the link: it never reached the
        // Mac, so it and the ones after it come back to the composer and nothing is sent.
        if case .cancel = intent, let first = shown.first, first.asTurn, !hub.isReady {
            let back = shown
            let ids = Set(back.map(\.promptID))
            // One still uploading when Stop came is dropped when its upload ends (``sendPrompt``).
            stoppedPromptIDs.formUnion(ids.subtracting(heldPrompts.map(\.promptID)))
            heldPrompts.removeAll { ids.contains($0.promptID) }
            for prompt in back {
                giveBack(text: prompt.text, attachments: prompt.attachments, promptID: prompt.promptID,
                         reason: AgentStartCopy.offline(summary.macName))
            }
            return
        }
        // Enqueue this synchronously before the next prompt can capture the chain. The request
        // itself still runs asynchronously, but a tap followed immediately by Send observes it.
        if case .setAccount(let id, let stopWork) = intent {
            queueAccountSwitch(id, stopWork: stopWork, hub: hub)
            return
        }
        Task {
            do {
                switch intent {
                case .prompt:
                    break // sent above
                case .retryFailedTurn:
                    _ = try await hub.request("_acpmux/retry", .object(["sessionId": session]))
                case .cancel:
                    try await hub.notify("session/cancel", .object(["sessionId": session]))
                case .respondPermission(let permissionID, let optionID):
                    try await hub.respond(sessionID: sessionID, permissionID: permissionID, optionID: optionID)
                case .answerElevation(let ask, let password):
                    try await hub.answerElevation(sessionID: sessionID, ask: ask, password: password)
                case .answerQuestion(let questionID, let answer):
                    guard let question = questions[questionID] else {
                        self.emitLocal(.clientError("This question is no longer open on \(self.summary.macName)."))
                        return
                    }
                    try await hub.answer(question, with: answer)
                case .setModel(let id):
                    _ = try await hub.request("session/set_model", .object(["sessionId": session, "modelId": .string(id)]))
                    // The menu's check follows the pick (no record carries the model change).
                    if !self.knownModels.isEmpty { self.emitLocal(.modelsAvailable(self.knownModels, current: id)) }
                case .setAccount:
                    // Account picks are queued synchronously above.
                    break
                case .setHarness, .setFolder:
                    // A started chat keeps its agent and its folder: the composer opens a new chat
                    // on another agent, and shows no folder chip once the chat started.
                    break
                case .retryWithModel(let model, let text, let attachments, let promptID):
                    // As the Mac's Retry with another model: the move first; a refusal (acpmux's
                    // own words, e.g. a Claude chat the Mac started) sends nothing.
                    _ = try await hub.request("session/set_model", .object(["sessionId": session, "modelId": .string(model)]))
                    if !self.knownModels.isEmpty { self.emitLocal(.modelsAvailable(self.knownModels, current: model)) }
                    self.send(.prompt(text: text, attachments: attachments, steer: false, promptID: promptID, resend: false))
                case .setMode(let id):
                    _ = try await hub.request("session/set_mode", .object(["sessionId": session, "modeId": .string(id)]))
                case .setConfigOption(let id, let value):
                    _ = try await hub.request("session/set_config_option", .object(["sessionId": session, "configId": .string(id), "value": .string(value)]))
                case .removeQueued(let promptID):
                    _ = try await hub.request("_acpmux/queue_remove", .object(["sessionId": session, "promptId": .string(promptID)]))
                case .editQueued(let promptID, let text):
                    _ = try await hub.request("_acpmux/queue_edit", .object([
                        "sessionId": session, "promptId": .string(promptID), "op": .string("update"), "text": .string(text),
                    ]))
                case .sendQueuedNow(let promptID):
                    _ = try await hub.request("_acpmux/queue_edit", .object([
                        "sessionId": session, "promptId": .string(promptID), "op": .string("send_now"),
                    ]))
                case .moveQueued(let promptID, let index):
                    _ = try await hub.request("_acpmux/queue_edit", .object([
                        "sessionId": session, "promptId": .string(promptID), "op": .string("move"), "index": .number(Double(index)),
                    ]))
                case .resumeQueue:
                    // `resume` names no prompt: it lets the whole held queue go (hub/queue_edit.rs).
                    _ = try await hub.request("_acpmux/queue_edit", .object(["sessionId": session, "op": .string("resume")]))
                }
            } catch {
                let said = AcpmuxSessionSource.message(error, macName: self.summary.macName)
                switch intent {
                case .setModel, .setMode, .setConfigOption:
                    // A pick a new chat got before it opened here (StartOnSend's late picks) shows when it opens.
                    hub.noteRefusedPicks([said], session: self.sessionID)
                default:
                    self.emitLocal(.clientError(said))
                }
            }
        }
    }

    // MARK: Prompts across a blip

    /// A prompt on its way to the Mac: its blocks (attachments already uploaded) and when it
    /// was sent.
    struct HeldPrompt {
        var text: String
        var attachments: [AgentAttachment]
        var promptID: String
        var steer: Bool
        var resend: Bool
        var blocks: [JSONValue]
        /// When it was sent: its place among the held prompts.
        var at: ContinuousClock.Instant
        /// When it began to wait for the link (its send, or the drop that lost it): its age.
        var waitingSince: ContinuousClock.Instant? = nil
        var waitStart: ContinuousClock.Instant { waitingSince ?? at }
        /// An older Mac refused it once with `device.revoked`, which may have been a credential
        /// its Mac app replaced (``AcpmuxHub/mayBeRefusedChannel(_:)``): refused so again, or the
        /// fresh channel refused, it comes back with the removal.
        var revokedOnce = false
    }

    /// Prompts the link lost or could not take (a blip), oldest first: they go again once
    /// the link is back, in order, each under its own id (acpmux runs a `promptId` once, and
    /// `resend` checks the session log), while younger than ``heldPromptWindow``. Older,
    /// they come back to the composer with what happened (``expireHeldPrompts()``).
    private(set) var heldPrompts: [HeldPrompt] = []
    /// The held prompts are being written to a new link.
    private var flushingHeld = false
    /// How long a prompt may wait for the link before it comes back to the composer: the
    /// terminal's key hold (`DaemonTerminalSession.inputHoldLimit`), so a blip is ridden out
    /// the same way in both (Leo, 2026-11-12, on LTE: "thjs chatters too often with connectivity").
    var heldPromptWindow: Duration = .seconds(10)
    /// The clock prompts are aged on (tests inject one).
    var now: () -> ContinuousClock.Instant = { ContinuousClock.now }

    /// The last message's send, which the next one waits for (``send(_:)``).
    private var promptChain: Task<Void, Never>?

    /// Sends a prompt now, or after the ones held before it (the Mac gets them in order).
    /// Returns once it is written or held; its answer is awaited apart.
    private func sendPrompt(_ prompt: HeldPrompt) async {
        guard let hub else { return }
        // Stopped while it uploaded: it came back to the composer already.
        if stoppedPromptIDs.remove(prompt.promptID) != nil { return }
        if !heldPrompts.isEmpty || flushingHeld || !hub.isReady {
            // Its wait for the link starts now, not at its send (an upload may have taken long).
            var waiting = prompt
            waiting.waitingSince = now()
            hold(waiting)
            return
        }
        let params = Self.promptParams(prompt, session: sessionID)
        do {
            let (connection, id) = try await hub.submit("session/prompt", params)
            TabLaunchTrace.shared.mark(sessionID, "prompt_written")
            Task { [weak self] in await self?.awaitPromptReply(prompt, connection: connection, id: id) }
            noteUnrecorded(prompt.promptID)
        } catch {
            promptFailed(prompt, error, written: false)
        }
    }

    /// A message written to a live link whose record has not come after `unrecordedNoticeAfter`:
    /// its working row says it waits for the Mac. It is not taken back: the Mac may be slow, and a
    /// link that died under it is found by the link itself (the message is then held and resent).
    private func noteUnrecorded(_ promptID: String) {
        let wait = hub?.unrecordedNoticeAfter ?? .seconds(15)
        Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard let self, self.hub?.isReady == true,
                  let prompt = self.shown.first(where: { $0.promptID == promptID }), prompt.asTurn else { return }
            let row = AgentSessionEvent.startState(turnId: prompt.turnID, label: AgentStartCopy.waiting(self.summary.macName))
            for continuation in self.continuations.values { continuation.yield(.batch([row])) }
        }
    }

    static func promptParams(_ prompt: HeldPrompt, session: String) -> JSONValue {
        .object([
            "sessionId": .string(session), "prompt": .array(prompt.blocks),
            "_meta": .object(["acpmux": .object([
                "promptId": .string(prompt.promptID), "steer": .bool(prompt.steer), "resend": .bool(prompt.resend),
            ])]),
        ])
    }

    /// A written prompt's answer (its turn's end); a link that drops first holds it again.
    private func awaitPromptReply(_ prompt: HeldPrompt, connection: AcpmuxConnection, id: Int) async {
        do {
            _ = try await connection.reply(to: id)
        } catch {
            // A channel the Mac refused (which may stay open until the Mac closes it) is replaced
            // now, so the prompt held for the next one goes.
            if promptFailed(prompt, error, written: true) { await hub?.recoverRefused(connection, error) }
        }
    }

    /// The link lost the prompt (it may have reached the Mac: it goes again as a resend, which
    /// acpmux runs at most once), or the Mac refused the channel and not the prompt (a replaced
    /// credential, a changed Full access: ``AcpmuxHub/isChannelFailure``; an older Mac's first
    /// `device.revoked`: ``AcpmuxHub/mayBeRefusedChannel(_:)``), so it goes on the next one; or
    /// the Mac refused the prompt (the draft comes back with the reason). True when it is held
    /// for a channel the Mac refused, which the hub replaces: the message shows in the chat
    /// meanwhile, its working row saying "Reconnecting to <Mac>…" (``reconnectingRefused``).
    @discardableResult
    private func promptFailed(_ prompt: HeldPrompt, _ error: any Error, written: Bool) -> Bool {
        let refused = error is AcpmuxConnection.RPCError
        let firstRevoked = !prompt.revokedOnce && hub?.mayBeRefusedChannel(error) == true
        guard !refused || AcpmuxHub.isChannelFailure(error) || firstRevoked else {
            giveBack(text: prompt.text, attachments: prompt.attachments, promptID: prompt.promptID,
                     reason: Self.message(error, macName: summary.macName))
            return false
        }
        var again = prompt
        if firstRevoked { again.revokedOnce = true }
        if written {
            // It may have run: sent again it is a resend (acpmux checks its log).
            again.resend = true
            // A link that dropped under it ages it from the drop, not from a send a long turn ago.
            // A channel the Mac refused ran nothing: its wait starts at the first refusal and is
            // never started again, so refusals that repeat end within its window.
            if !refused || again.waitingSince == nil { again.waitingSince = now() }
        }
        if refused {
            // Before, nothing showed it: the message left the composer and the chat drew nothing
            // until the fresh channel's record of it came. Shown before it is held, so a hold that
            // ends its window at once takes it away again with the draft.
            reconnectingRefused = true
            show(text: prompt.text, attachments: prompt.attachments, promptID: prompt.promptID)
            shownLinkChanged()
        }
        hold(again)
        return refused
    }

    /// Prompts wait for a channel to replace one the Mac refused (its credential replaced, its
    /// Full access changed: ``AcpmuxHub/isChannelFailure``), which the hub is opening: their
    /// shown turns say "Reconnecting to <Mac>…" until a channel is ready.
    private(set) var reconnectingRefused = false

    /// The Mac refused the fresh channel too, with `device.revoked`: the prompts held for an
    /// older Mac's first `device.revoked` (``HeldPrompt/revokedOnce``) were a removal after all,
    /// and all the held prompts come back with it, in order (none goes after one that did not).
    func reopenRefused(_ error: AcpmuxConnection.RPCError) {
        guard heldPrompts.contains(where: \.revokedOnce) else { return }
        let dropped = heldPrompts
        heldPrompts = []
        reconnectingRefused = false
        let reason = Self.message(error, macName: summary.macName)
        for prompt in dropped {
            giveBack(text: prompt.text, attachments: prompt.attachments, promptID: prompt.promptID, reason: reason)
        }
    }

    /// Keeps a prompt for the next link, in the order it was sent; it comes back to the
    /// composer if the link is not back within ``heldPromptWindow`` of its send.
    private func hold(_ prompt: HeldPrompt) {
        let index = heldPrompts.firstIndex { $0.at > prompt.at } ?? heldPrompts.endIndex
        heldPrompts.insert(prompt, at: index)
        guard !expireHeldPrompts() else { return }
        let wait = max(.zero, prompt.waitStart + heldPromptWindow - now())
        Task { [weak self] in
            try? await Task.sleep(for: wait)
            self?.expireHeldPrompts()
        }
        // The next link's `linkUp` writes them; a link that is up now gets them after a short
        // pause (not at once: one that just failed would be written to again in a loop).
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            self?.flushHeldPrompts()
        }
    }

    /// Held prompts older than ``heldPromptWindow``: all of them come back to the composer
    /// (none goes after an earlier one that did not), each with what happened. True when
    /// they did.
    @discardableResult
    private func expireHeldPrompts() -> Bool {
        let window = heldPromptWindow
        let instant = self.now()
        guard heldPrompts.contains(where: { instant - $0.waitStart >= window }) else { return false }
        let dropped = heldPrompts
        heldPrompts = []
        reconnectingRefused = false
        let seconds = max(1, Int(window.components.seconds))
        let reason = AgentChatStore.unreachableNotSentReason(macName: summary.macName, seconds: seconds)
        log.notice("\(dropped.count, privacy: .public) held prompt(s) of \(self.sessionID, privacy: .public) not sent: the link was down past the window")
        for prompt in dropped {
            giveBack(text: prompt.text, attachments: prompt.attachments, promptID: prompt.promptID, reason: reason)
        }
        return true
    }

    // MARK: Messages shown while they wait (I62)

    /// A message sent while the link was down (or to a chat this phone just started, before its
    /// records come), shown in the chat at once: the chat's turn, its working row "Waiting for
    /// <Mac>…" while the link is down (or, under a running turn, in its queue), as a chat the phone
    /// starts shows its first message (``StartOnSendAgentSource``). The Mac's own record of it takes
    /// its place in the same change; one that never goes comes back to the composer. A chat rebuilt
    /// meanwhile (the start that handed it over, I51) shows it too (``events()``): it never leaves
    /// the screen behind "Connecting to <Mac>…".
    struct ShownPrompt {
        var text: String
        var attachments: [AgentAttachment]
        var promptID: String
        var at: Date
        /// The chat's newest turn; false: it waits in the queue under a running turn, or steers it.
        var asTurn: Bool
        /// The running turn it steers (drawn in that turn, where the Mac's record of a steer draws);
        /// nil: a turn of its own or a queue row.
        var steers: String? = nil
        var turnID: String { AcpmuxSessionSource.shownTurnID(promptID) }
    }

    private(set) var shown: [ShownPrompt] = [] {
        didSet { keepPending() }
    }

    // MARK: Messages kept across an app close (PendingPromptStore)

    /// Messages this chat sent in an earlier run of the app that the Mac had not recorded when it
    /// closed, until `resumePending` has dealt with them.
    private var restoredPending: [PendingPromptStore.Entry] = []
    private var keptPending: [PendingPromptStore.Entry]?

    /// The chat's key among the kept messages.
    private var pendingKey: String { keptKey ?? "\(summary.macID)/\(sessionID)" }

    /// Writes the messages still waiting for the Mac's record (the shown ones, and an earlier
    /// run's not dealt with yet) when they changed.
    private func keepPending() {
        guard let hub else { return }
        let entries = restoredPending + shown.filter { $0.attachments.isEmpty }.map {
            PendingPromptStore.Entry(promptID: $0.promptID, text: $0.text, steer: $0.steers != nil, at: $0.at)
        }
        guard entries != (keptPending ?? []) || (keptPending == nil && !entries.isEmpty) else { return }
        keptPending = entries
        hub.pendingPrompts.save(pendingKey, entries)
    }

    /// The chat is caught up with the Mac and someone reads it: an earlier run's messages the Mac
    /// never recorded go again (as resends, each under its id) or come back to the composer.
    private func resumePending() {
        guard attached, hasReaders, !restoredPending.isEmpty, let hub else { return }
        let pending = restoredPending
        restoredPending = []
        let window = hub.pendingResendWindow
        let limit = Double(window.components.seconds) + Double(window.components.attoseconds) / 1e18
        for entry in pending {
            // The Mac has it: its record is the message.
            if replay.events.contains(where: { Self.promptID(of: $0) == entry.promptID }) { continue }
            if Date().timeIntervalSince(entry.at) <= limit, hub.isReady {
                log.notice("resending a message of \(self.sessionID, privacy: .public) the app closed under")
                send(.prompt(text: entry.text, attachments: [], steer: entry.steer, promptID: entry.promptID, resend: true))
            } else {
                giveBack(text: entry.text, attachments: [], promptID: entry.promptID,
                         reason: "Not sent: cmux closed before \(summary.macName) had this message. Send again.")
            }
        }
        keepPending()
    }
    /// Shown messages Stop gave back while their upload ran: never sent.
    private var stoppedPromptIDs: Set<String> = []

    nonisolated static func shownTurnID(_ promptID: String) -> String { "held-\(promptID)" }

    private func show(text: String, attachments: [AgentAttachment], promptID: String, steer: Bool = false) {
        guard !shown.contains(where: { $0.promptID == promptID }) else { return }
        // A message sent again whose first send the Mac recorded shows as that record already.
        guard !replay.events.contains(where: { Self.promptID(of: $0) == promptID }) else { return }
        let open = openTurnID
        var prompt = ShownPrompt(text: text, attachments: attachments, promptID: promptID, at: Date(),
                                 asTurn: shown.isEmpty && open == nil)
        // A steer of the Mac's running turn draws in it, as the Mac's record of one will. Behind
        // a message still waiting it would run after that one: it waits in the queue row instead.
        if steer, shown.isEmpty, let open, hub?.isReady == true { prompt.steers = open }
        shown.append(prompt)
        let events = shownEvents(prompt, at: shown.count - 1)
        for continuation in continuations.values { continuation.yield(.batch(events)) }
    }

    /// What shows `prompt`, the `index`th message waiting.
    private func shownEvents(_ prompt: ShownPrompt, at index: Int) -> [AgentSessionEvent] {
        if let turn = prompt.steers {
            // The store draws a message for a running turn under another prompt id as a steer.
            return [.userMessage(text: prompt.text, promptId: prompt.promptID, turnId: turn, attachments: prompt.attachments, at: prompt.at)]
        }
        guard prompt.asTurn else { return [.queued(text: prompt.text, promptId: prompt.promptID, position: index)] }
        return [
            .userMessage(text: prompt.text, promptId: prompt.promptID, turnId: prompt.turnID, attachments: prompt.attachments, at: prompt.at),
            .turnStarted(turnId: prompt.turnID, at: prompt.at),
            .startState(turnId: prompt.turnID, label: shownLabel),
        ]
    }

    /// A shown turn's working row: "Reconnecting to <Mac>…" while a channel the Mac refused is
    /// replaced (``reconnectingRefused``), what it waits for while the link is down, else "Working".
    private var shownLabel: String? {
        if reconnectingRefused { return LinkError.reconnectingLine(macName: summary.macName) }
        return hub?.isReady == true ? nil : AgentStartCopy.waiting(summary.macName)
    }

    /// Every message waiting, for a reader that comes now (``events()``).
    private func shownEvents() -> [AgentSessionEvent] {
        shown.enumerated().flatMap { shownEvents($1, at: $0) }
    }

    /// The Mac's record of the newest turn says it is still running (a message then steers or
    /// queues; it is not a turn of its own).
    private var turnOpen: Bool { openTurnID != nil }

    /// The Mac's running turn, by its record (nil: the newest turn ended, or there is none).
    private var openTurnID: String? {
        for event in replay.events.reversed() {
            switch event {
            case .turnResult: return nil
            case .userMessage(_, _, let turnId, _, _): return turnId
            case .turnStarted(let turnId, _): return turnId
            default: continue
            }
        }
        return nil
    }

    /// The prompt a record of the Mac's shows: its turn's message or its queue row.
    nonisolated static func promptID(of event: AgentSessionEvent) -> String? {
        switch event {
        case .userMessage(_, let promptId, _, _, _), .queued(_, let promptId, _): promptId
        default: nil
        }
    }

    /// The link came or went: a shown turn's working row says what it waits for now.
    private func shownLinkChanged() {
        let label = shownLabel
        let rows = shown.filter(\.asTurn).map { AgentSessionEvent.startState(turnId: $0.turnID, label: label) }
        guard !rows.isEmpty else { return }
        for continuation in continuations.values { continuation.yield(.batch(rows)) }
    }

    /// The Mac's record of a shown message (`events`, one record's) takes its place in one change,
    /// marked as already seen, so the bubble neither blinks nor fades in again.
    private func swapShown(_ gone: AgentSessionEvent, for events: [AgentSessionEvent]) {
        if history != nil {
            history?.append(gone)
            history?.append(contentsOf: events)
            return
        }
        for event in events { record(replay: event) }
        for continuation in continuations.values { continuation.yield(.batch([gone] + events)) }
    }

    /// The event that takes `promptID`'s shown turn or queue row away, if it is shown.
    /// - Parameter replaced: the Mac's record of it follows in the same change.
    private func unshow(_ promptID: String, replaced: Bool = false) -> AgentSessionEvent? {
        guard let index = shown.firstIndex(where: { $0.promptID == promptID }) else { return nil }
        let prompt = shown.remove(at: index)
        if prompt.steers != nil {
            // A steer drawn in the running turn stays where it is when the Mac's record of it comes
            // (the store keeps one steer per prompt id, so the record adds none): taken out and put
            // back it would move under what the agent wrote meanwhile. One that never went leaves.
            return replaced ? .batch([]) : .steerWithdrawn(promptId: promptID)
        }
        return .startWithdrawn(turnId: prompt.turnID, promptIDs: [promptID])
    }

    /// A message that won't go: out of the chat (if it showed) and back to the composer, in one change.
    private func giveBack(text: String, attachments: [AgentAttachment], promptID: String, reason: String) {
        let back = AgentSessionEvent.promptNotSent(text: text, attachments: attachments, promptID: promptID, reason: reason)
        guard let gone = unshow(promptID) else {
            emit(back)
            return
        }
        for continuation in continuations.values { continuation.yield(.batch([gone, back])) }
    }

    /// Writes the held prompts to the link, oldest first, each once written before the next
    /// (their answers come at their turns' ends, awaited apart). A link that drops again
    /// keeps the rest for the next one.
    func flushHeldPrompts() {
        guard !flushingHeld, !heldPrompts.isEmpty, let hub, hub.isReady else { return }
        // A link back after the app was suspended may come before the expiry timer runs:
        // nothing older than the window is sent.
        guard !expireHeldPrompts() else { return }
        flushingHeld = true
        Task { [weak self] in
            while true {
                guard let self, !self.heldPrompts.isEmpty else { break }
                let prompt = self.heldPrompts.removeFirst()
                do {
                    let (connection, id) = try await hub.submit("session/prompt", Self.promptParams(prompt, session: self.sessionID))
                    Task { [weak self] in await self?.awaitPromptReply(prompt, connection: connection, id: id) }
                } catch {
                    self.flushingHeld = false
                    // Not written: held again (first, its order kept), for the next link.
                    self.promptFailed(prompt, error, written: false)
                    return
                }
            }
            self?.flushingHeld = false
            // A send or a `linkUp` that came while this ran is not left waiting.
            self?.flushHeldPrompts()
        }
    }

    /// ACP prompt content: the text, then per attachment
    /// - an image: an `image` block (base64 data and its MIME type);
    /// - a file: uploaded to the Mac over the link's `upload` service into the
    ///   session's folder (`.cmux/attachments`, next to acpmux's own), then a
    ///   `resource` block with its text when it is UTF-8 text up to 256 KiB, or
    ///   a `resource_link` to the uploaded path (the agent reads it there).
    /// A failed upload throws, so nothing is sent without its attachments.
    func promptBlocks(text: String, attachments: [AgentAttachment], hub: AcpmuxHub) async throws -> [JSONValue] {
        // A file's upload goes on over the Mac's next link when this one drops mid-file.
        let resume = LinkUpload.Resume { [weak hub] in
            guard let hub, await hub.waitUntilReady(timeout: .seconds(120), clock: ContinuousClock()) else { return nil }
            return await hub.macLink
        }
        return try await Self.promptBlocks(text: text, attachments: attachments, link: hub.macLink, cwd: baseDirectory,
                                           macName: summary.macName, resume: resume)
    }

    /// A prompt's content for any session in `cwd`, without a chat source: PDFs inline when
    /// they fit, other files uploaded to `cwd` (or the Mac's uploads folder) and linked.
    static func promptBlocks(text: String, attachments: [AgentAttachment], link: (any MacLink)?, cwd: String?,
                             macName: String, resume: LinkUpload.Resume? = nil) async throws -> [JSONValue] {
        var uploaded: [String: String] = [:]
        // A PDF small enough goes whole as a `document` block (the Mac's), read here, not uploaded;
        // past the prompt's inline budget the rest go as links to their uploaded copies.
        let attachments = await Self.inlinePDFs(attachments)
        let inline = Self.inlineDocuments(attachments)
        for attachment in attachments where attachment.imageMIMEType == nil && !inline.contains(attachment.id) {
            let payload: LinkUpload.Payload
            if let path = attachment.macPath {
                // On the Mac already: uploaded as the composer took it (``AttachmentUploads``), or a
                // recorded video (Retry of an earlier prompt). Its link goes, not its bytes again.
                uploaded[attachment.id] = path
                continue
            }
            if let data = attachment.data {
                payload = .data(data)
            } else if let url = attachment.fileURL {
                payload = .file(url)
            } else {
                throw AgentFeatureUnavailable("\(attachment.name) has no contents to send. Attach it again.")
            }
            guard let link else { throw LinkError(code: "offline", message: "Connect to \(macName) to send \(attachment.name).") }
            uploaded[attachment.id] = try await Self.upload(payload, name: attachment.name, cwd: cwd, link: link, macName: macName,
                                                            resume: resume)
        }
        // Base64 of PDFs and video frames (megabytes) is made off the main actor.
        return await Task.detached(priority: .userInitiated) {
            Self.promptBlocks(text: text, attachments: attachments, uploaded: uploaded, inlineDocuments: inline)
        }.value
    }

    /// The most PDF bytes one prompt carries inline: their base64 stays well under acpmux's
    /// one-message bound (31 MiB) with room for the text and images.
    nonisolated static let inlineDocumentBudget = 16 << 20

    /// The PDFs that go as `document` blocks: each one up to its cap, in order, while the
    /// prompt's total stays within `inlineDocumentBudget`.
    nonisolated static func inlineDocuments(_ attachments: [AgentAttachment]) -> Set<String> {
        var total = 0
        var ids: Set<String> = []
        for attachment in attachments {
            guard let data = documentData(attachment), total + data.count <= inlineDocumentBudget else { continue }
            total += data.count
            ids.insert(attachment.id)
        }
        return ids
    }

    /// Uploads into the session's folder; a folder the Mac won't write to
    /// (not one of its tabs' folders) falls back to its uploads folder.
    static func upload(_ payload: LinkUpload.Payload, name: String, cwd: String?, link: any MacLink, macName: String,
                       resume: LinkUpload.Resume? = nil, progress: LinkUpload.OnProgress? = nil) async throws -> String {
        do {
            return try await LinkUpload.upload(payload, name: name, cwd: LinkUpload.folder(cwd), over: link, resume: resume,
                                               progress: progress)
        } catch let failure as LinkUpload.Failure where failure.code == "forbidden" || failure.code == "not_found" {
            return try await LinkUpload.upload(payload, name: name, cwd: nil, over: link, resume: resume, progress: progress)
        } catch let failure as LinkUpload.Failure {
            throw AgentFeatureUnavailable("Couldn't send \(name) to \(macName): \(failure.message)")
        }
    }

    /// Each PDF up to `AgentAttachment.maxDocumentBytes` that the composer kept by its URL, with
    /// its bytes read (off the main actor, inside its security scope); the rest as they were.
    nonisolated static func inlinePDFs(_ attachments: [AgentAttachment]) async -> [AgentAttachment] {
        guard attachments.contains(where: { $0.isPDF && $0.data == nil && $0.fileURL != nil }) else { return attachments }
        return await Task.detached(priority: .userInitiated) {
            attachments.map { attachment in
                guard attachment.isPDF, attachment.data == nil, let url = attachment.fileURL,
                      (attachment.byteCount ?? .max) <= AgentAttachment.maxDocumentBytes,
                      let data = ScopedFile(url).withAccess({ try? Data(contentsOf: $0, options: .mappedIfSafe) }),
                      data.count <= AgentAttachment.maxDocumentBytes else { return attachment }
                var read = attachment
                read.data = data
                return read
            }
        }.value
    }

    /// A PDF's bytes when it goes as a `document` block: its own, up to the cap.
    nonisolated static func documentData(_ attachment: AgentAttachment) -> Data? {
        guard attachment.isPDF, let data = attachment.data, data.count <= AgentAttachment.maxDocumentBytes,
              data.starts(with: Array("%PDF".utf8)) else { return nil }
        return data
    }

    /// The blocks for `text` and `attachments`, with each file's path on the Mac. A video's
    /// link is followed by its frames note and each frame (label, then image), as the Mac sends it.
    nonisolated static func promptBlocks(text: String, attachments: [AgentAttachment], uploaded: [String: String] = [:],
                                         inlineDocuments: Set<String>? = nil) -> [JSONValue] {
        let inline = inlineDocuments ?? Self.inlineDocuments(attachments)
        var blocks: [JSONValue] = []
        if !text.isEmpty { blocks.append(.object(["type": .string("text"), "text": .string(text)])) }
        for attachment in attachments {
            if let mime = attachment.imageMIMEType, let data = attachment.data {
                blocks.append(.object(["type": .string("image"), "mimeType": .string(mime), "data": .string(data.base64EncodedString())]))
            } else if inline.contains(attachment.id), let data = documentData(attachment) {
                blocks.append(.object(["type": .string("document"), "mimeType": .string("application/pdf"),
                                       "data": .string(data.base64EncodedString()), "name": .string(attachment.name)]))
            } else if let path = uploaded[attachment.id] {
                let uri = URL(fileURLWithPath: path).absoluteString
                let mime = Self.mimeType(name: attachment.name)
                if let data = attachment.data, data.count <= 256 << 10, let contents = String(data: data, encoding: .utf8),
                   !contents.contains("\u{0}") {
                    blocks.append(.object(["type": .string("resource"), "resource": .object([
                        "uri": .string(uri), "mimeType": .string(mime), "text": .string(contents),
                    ])]))
                } else {
                    var link: [String: JSONValue] = ["type": .string("resource_link"), "uri": .string(uri),
                                                     "name": .string(attachment.name), "mimeType": .string(mime)]
                    if let size = attachment.data?.count ?? attachment.byteCount { link["size"] = .number(Double(size)) }
                    blocks.append(.object(link))
                    if let video = attachment.video, !video.frames.isEmpty {
                        blocks.append(.object(["type": .string("text"), "text": .string(video.framesNote(name: attachment.name))]))
                        for frame in video.frames {
                            let name = AgentVideo.frameName(attachment.name, atMs: frame.atMs)
                            blocks.append(.object(["type": .string("text"), "text": .string(name)]))
                            blocks.append(.object(["type": .string("image"), "mimeType": .string("image/jpeg"),
                                                   "data": .string(frame.jpeg.base64EncodedString()), "name": .string(name)]))
                        }
                    }
                }
            }
        }
        if blocks.isEmpty { blocks.append(.object(["type": .string("text"), "text": .string("")])) }
        return blocks
    }

    nonisolated static func mimeType(name: String) -> String {
        let ext = (name as NSString).pathExtension
        return UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
    }

    // MARK: Parity

    public func checkpoints() async throws -> [AgentCheckpoint] {
        throw AgentFeatureUnavailable("Checkpoints are kept by cmux on \(summary.macName). Open Changes on the Mac to restore one.")
    }

    public func restore(_ checkpoint: AgentCheckpoint) async throws -> String {
        throw AgentFeatureUnavailable("Restore checkpoints from the cmux app on \(summary.macName).")
    }

    /// `/status`: acpmux's detail of the session (`_acpmux/info`, which this phone already
    /// reads for approvals), as the Mac's Session status card labels it.
    public func sessionStatus() async throws -> AgentSessionStatus {
        guard let hub else { throw AgentFeatureUnavailable("Status is unavailable for this chat.") }
        do {
            let info = try await hub.request("_acpmux/info", .object(["sessionId": .string(sessionID)]))
            return Self.sessionStatus(info, macName: summary.macName, fallbackHarness: summary.agentName)
        } catch let error as AcpmuxConnection.RPCError {
            throw AgentFeatureUnavailable(error.shownMessage(mac: summary.macName))
        }
    }

    /// The card's fields from an `_acpmux/info` reply (webviews acpmux/HarnessStatusCard.tsx): only
    /// labels and the agent's own auth-source label are read, never another value of `agentInfo`
    /// (arbitrary keys there may hold a credential).
    nonisolated static func sessionStatus(_ info: JSONValue, macName: String, fallbackHarness: String) -> AgentSessionStatus {
        let agent = info["agentInfo"] ?? .null
        func text(_ value: JSONValue?) -> String? {
            guard let value = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
            return value
        }
        let notReported = String(localized: "Not reported")
        let version = text(agent["version"]) ?? notReported
        let model = text(info["model"]) ?? text(info["models"]?["currentModelId"]) ?? notReported
        let effortOption = info["configOptions"]?.arrayValue?.first { option in
            ["effort", "reasoning_effort", "thought_level"].contains(option["id"]?.stringValue ?? "")
        }
        let effort = text(info["effort"]) ?? text(effortOption?["currentValue"]) ?? notReported
        let auth = text(agent["authSource"]) ?? text(info["authSource"]) ?? notReported
        var routing = text(agent["routeName"]) ?? text(agent["route"]) ?? text(info["route"])
        if routing == nil, let base = text(agent["baseUrl"]) ?? text(agent["baseURL"]) ?? text(info["baseUrl"]) {
            if let url = URL(string: base), let scheme = url.scheme, let host = url.host {
                routing = "\(scheme)://\(host)" + (url.port.map { ":\($0)" } ?? "")
            } else {
                routing = String(localized: "Reported endpoint")
            }
        }
        let settings = (agent["settingsSources"] ?? info["settingsSources"])?.arrayValue?.compactMap { text($0) } ?? []
        var context = notReported
        if let used = info["usage"]?["used"]?.numberValue, let size = info["usage"]?["size"]?.numberValue, size > 0, used >= 0 {
            let percent = Int((min(1, max(0, used / size)) * 100).rounded())
            context = String(localized: "\(percent)% (\(Int(used).formatted()) / \(Int(size).formatted()) tokens)")
        }
        let limits = ((agent["usageLimits"] ?? info["usageLimits"])?["windows"]?.arrayValue ?? []).compactMap { window -> String? in
            guard let id = text(window["id"]), let used = window["usedPercent"]?.numberValue else { return nil }
            let name = switch id {
            case "session": String(localized: "Session")
            case "weekly": String(localized: "Weekly")
            case "weekly_opus": String(localized: "Weekly (Opus)")
            case "weekly_sonnet": String(localized: "Weekly (Sonnet)")
            default: id
            }
            return "\(name) \(Int(min(100, max(0, used)).rounded()))%"
        }
        let fields: [AgentSessionStatus.Field] = [
            .init(label: String(localized: "Version"), value: version),
            .init(label: String(localized: "Session"), value: text(info["sessionId"]) ?? notReported),
            .init(label: String(localized: "CWD"), value: text(info["cwd"]) ?? notReported),
            .init(label: String(localized: "Host"), value: text(info["host"]) ?? text(info["peer"]) ?? macName),
            .init(label: String(localized: "Model"), value: model),
            .init(label: String(localized: "Effort"), value: effort),
            .init(label: String(localized: "Auth source"), value: auth),
            .init(label: String(localized: "Routing"), value: routing ?? notReported),
            .init(label: String(localized: "Settings"), value: settings.isEmpty ? notReported : settings.joined(separator: ", ")),
            .init(label: String(localized: "Context"), value: context),
            .init(label: String(localized: "Usage limits"), value: limits.isEmpty ? notReported : limits.joined(separator: ", ")),
        ]
        return AgentSessionStatus(harness: text(info["harness"]) ?? fallbackHarness, fields: fields)
    }

    // MARK: Chat polish parity

    /// Copy rows and Session Info: `_acpmux/info`, the same read `/status` makes.
    public func sessionDetails() async throws -> AgentSessionDetails {
        let info = try await call("_acpmux/info", ["sessionId": .string(sessionID)])
        return Self.sessionDetails(info, sessionID: sessionID, macName: summary.macName, fallbackHarness: summary.agentName)
    }

    nonisolated static func sessionDetails(_ info: JSONValue, sessionID: String, macName: String, fallbackHarness: String) -> AgentSessionDetails {
        func text(_ value: JSONValue?) -> String? {
            guard let value = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
            return value
        }
        return AgentSessionDetails(
            name: text(info["name"]),
            sessionID: text(info["sessionId"]) ?? sessionID,
            harnessSessionID: text(info["agentSessionId"]) ?? text(info["agent_session_id"]),
            cwd: text(info["cwd"]),
            // A chat on an acpmux peer runs there; otherwise on this Mac (`machine`, its name).
            host: text(info["peer"]) ?? text(info["machine"]) ?? text(info["host"]) ?? macName,
            status: sessionStatus(info, macName: macName, fallbackHarness: fallbackHarness))
    }

    public func bookmarks() async throws -> [Int] {
        Self.marks(try await call("_acpmux/bookmark_get", ["sessionId": .string(sessionID)]))
    }

    public func setBookmark(seq: Int, bookmarked: Bool) async throws -> [Int] {
        Self.marks(try await call("_acpmux/bookmark_set", [
            "sessionId": .string(sessionID), "seq": .number(Double(seq)), "bookmarked": .bool(bookmarked),
        ]))
    }

    nonisolated static func marks(_ reply: JSONValue) -> [Int] {
        (reply["bookmarks"]?.arrayValue ?? []).compactMap { $0.numberValue.map { Int($0) } }
    }

    public func chatPermissions() async throws -> AgentChatPermissions {
        Self.permissions(try await call("_acpmux/permission_groups", ["sessionId": .string(sessionID)]))
    }

    /// `_acpmux/permission_groups`: `chatAllowance.active` and the groups still waiting.
    nonisolated static func permissions(_ reply: JSONValue) -> AgentChatPermissions {
        let open = (reply["groups"]?.arrayValue ?? []).filter { group in
            !["resolved", "cancelled"].contains(group["state"]?.stringValue ?? "")
        }
        return AgentChatPermissions(allowedForChat: reply["chatAllowance"]?["active"] == .bool(true), openGroups: open.count)
    }

    public func revokeChatPermission() async throws {
        let reply = try await call("_acpmux/permission_chat_revoke", ["sessionId": .string(sessionID)])
        // acpmux answers `{active: false}` and nothing else (the Mac's client checks the same).
        guard reply["active"] == .bool(false) else {
            throw AgentFeatureUnavailable(String(localized: "\(summary.macName) didn't confirm the revoke. Refresh and try again."))
        }
    }

    /// Reads the open asks again: a reattach from the last record applied, whose reply lists
    /// every permission still waiting (`applyState`).
    public func refreshPermissions() {
        hub?.refreshPermissions(sessionID: sessionID)
    }

    /// The newest seq the Mac's acpmux was told this phone's person saw (`_acpmux/seen`).
    private var seenSent = 0
    /// A seq the person read while a `_acpmux/seen` was on its way: sent after it, as it was
    /// then (never the records that came once they stopped reading).
    private var seenWaiting = 0
    /// A `_acpmux/seen` is on its way: one at a time.
    private var seenInFlight = false
    /// Moves when this source forgets what it applied (``dropKept(because:)``): an answer for the
    /// log before is not counted against the new one.
    private var seenEpoch = 0
    /// The Mac's acpmux has no `_acpmux/seen` (an older Mac), or refused it again and again: the
    /// phone stops asking for this chat.
    private var seenUnsupported = false
    /// The Mac's refusals of `_acpmux/seen` in a row (it answered, but not with a cursor).
    private var seenRefusals = 0
    /// The person read while the link was down (or the request was lost with it): told when the
    /// chat attaches again. Cleared once a seen goes, and when the person stops reading.
    private var seenOwed = false

    /// The person reads the chat on this phone (``AgentChatStore/reading``: on screen, the app
    /// active, at its newest row): tells the Mac's acpmux they saw it through the newest record
    /// applied (`_acpmux/seen {sessionId, seq}`, acpmux `server/view.rs` `seen`), as the Mac's page
    /// does (direct.ts `markSeenThrough`). The Mac then draws no "new since" line for what was read
    /// here. One request at a time, each seq once; a read while one is on its way goes after it.
    /// The Mac's refusal is final for that seq (three in a row stop it for the chat); a dropped
    /// link waits for the next read, which the reattach's events bring while the person reads.
    public func markSeen() {
        guard !seenUnsupported, lastSeq > seenSent else { return }
        // A Mac that lists its surfaces and not this one has no `_acpmux/seen` (capabilities.rs).
        if let hub, !hub.capabilities.isEmpty, !hub.capabilities.contains("read-through-v1") { return }
        guard !seenInFlight else {
            seenWaiting = max(seenWaiting, lastSeq)
            return
        }
        sendSeen(lastSeq)
    }

    public func stoppedReading() {
        seenOwed = false
    }

    private func sendSeen(_ seq: Int) {
        guard let hub, hub.isReady, attached else {
            seenOwed = true
            return
        }
        seenOwed = false
        let sessionID = sessionID, epoch = seenEpoch
        seenInFlight = true
        seenWaiting = 0
        Task { [weak self] in
            var told = true
            do {
                _ = try await hub.request("_acpmux/seen", .object([
                    "sessionId": .string(sessionID), "seq": .number(Double(seq)),
                ]))
                self?.seenRefusals = 0
            } catch let error as AcpmuxConnection.RPCError {
                // The Mac answered: no `_acpmux/seen` there, or it refused this seq. Not asked again.
                if let self {
                    self.seenRefusals += 1
                    if error.code == -32601 || self.seenRefusals >= 3 { self.seenUnsupported = true }
                }
            } catch {
                told = false // the link dropped: the reattach sends it again (`seenOwed`)
                self?.seenOwed = true
            }
            guard let self else { return }
            self.seenInFlight = false
            guard epoch == self.seenEpoch else { return }
            if told {
                self.seenSent = max(self.seenSent, seq)
                log.info("seen \(sessionID, privacy: .public) through \(seq, privacy: .public)")
            }
            let waiting = self.seenWaiting
            self.seenWaiting = 0
            if told, !self.seenUnsupported, waiting > self.seenSent { self.sendSeen(waiting) }
        }
    }

    public var eventJournal: AgentEventJournal? { journal }

    /// The most records Replay reads (pages of `pageSize`).
    static let replayLimit = 20_000

    /// Replay Conversation: the chat's `transcript` records from its start, as the Mac's replay
    /// reads them (`_acpmux/events {kinds: ["transcript"]}`), mapped to chat events.
    public func replayRecording() async throws -> AgentReplayRecording {
        var records: [JSONValue] = []
        var after = 0
        var more = true
        while more, records.count < Self.replayLimit {
            let page = try await call("_acpmux/events", [
                "sessionId": .string(sessionID), "afterSeq": .number(Double(after)),
                "limit": .number(Double(Self.pageSize)), "kinds": .array([.string("transcript")]),
            ])
            let events = page["events"]?.arrayValue ?? []
            records += events
            guard let newest = events.last?["seq"]?.numberValue else { break }
            after = Int(newest)
            more = page["hasMore"] == .bool(true)
        }
        let mapper = AcpmuxRecords(sessionID: sessionID)
        let steps = records.map { record in
            let events = mapper.map(record)
            let at = record["at"]?.numberValue.map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date()
            let isTool = events.contains { event in
                if case .update(.toolCall(_)) = event { return true }
                return false
            }
            return (at: at, events: events, isToolCall: isTool)
        }
        return AgentReplayRecording.build(steps, truncated: more)
    }

    /// One request to this chat's acpmux, its refusal as the Mac's own words.
    private func call(_ method: String, _ params: [String: JSONValue]) async throws -> JSONValue {
        let ready: Bool
        // A channel left down with nothing reopening it is asked to come back (I62), and the
        // request waits for it as a new chat's start does (``LiveWorkspaceCreationBackend/agentsWait``)
        // rather than saying at once that agents aren't connected.
        if let hub, !hub.isReady, hub.connection == nil { hub.onDown?() }
        if let hub {
            ready = hub.isReady ? true : await hub.waitUntilReady(timeout: max(hub.readyGrace, LiveWorkspaceCreationBackend.agentsWait),
                                                                  clock: ContinuousClock())
        } else { ready = false }
        guard let hub, ready else {
            throw AgentFeatureUnavailable(String(localized: "Can't reach agents on \(summary.macName) right now. Make sure cmux is open on it, then try again."))
        }
        do {
            return try await hub.request(method, .object(params))
        } catch let error as AcpmuxConnection.RPCError {
            throw AgentFeatureUnavailable(error.shownMessage(mac: summary.macName))
        } catch {
            throw AgentFeatureUnavailable(Self.message(error, macName: summary.macName))
        }
    }

    public func handoffTargets() async throws -> [AgentHandoffTarget] {
        guard let hub else { throw LinkError(code: "offline", message: "Not connected to the Mac") }
        // A workspace tab's folder is the Mac's as the sidebar spells it (`~/code/app`); acpmux
        // takes only an absolute one, and lists every harness without it.
        let params: JSONValue = summary.cwd.hasPrefix("/") ? .object(["cwd": .string(summary.cwd)]) : .object([:])
        do {
            let reply = try await hub.request("_acpmux/harnesses", params)
            return Self.handoffTargets(reply, excluding: summary.harness)
        } catch let error as AcpmuxConnection.RPCError {
            throw AgentFeatureUnavailable(error.shownMessage(mac: summary.macName))
        }
    }

    /// `_acpmux/harnesses` → targets: every harness but the session's own; unavailable ones keep their reason.
    static func handoffTargets(_ reply: JSONValue, excluding harness: String) -> [AgentHandoffTarget] {
        guard case .object(let harnesses)? = reply["harnesses"] else { return [] }
        return harnesses.keys.sorted().compactMap { id in
            guard id != harness, let entry = harnesses[id] else { return nil }
            let name = entry["displayName"]?.stringValue ?? entry["title"]?.stringValue ?? entry["name"]?.stringValue ?? id
            let reason = entry["unavailable"]?.stringValue ?? entry["unavailable"]?["reason"]?.stringValue ?? entry["probeError"]?.stringValue
            return AgentHandoffTarget(id: id, name: name, family: entry["family"]?.stringValue, unavailableReason: reason)
        }
    }

    public func prepareHandoff(to target: AgentHandoffTarget) async throws -> AgentHandoffDraft {
        guard let hub else { throw LinkError(code: "offline", message: "Not connected to the Mac") }
        do {
            let reply = try await hub.request("_acpmux/handoff_prepare", .object([
                "sessionId": .string(sessionID), "harness": .string(target.id),
                "handoffKey": .string("ios-\(sessionID)-\(target.id)"),
            ]))
            guard let draft = Self.handoffDraft(reply, target: target) else {
                throw AgentFeatureUnavailable("\(summary.macName) sent a continuation this app can't read.")
            }
            return draft
        } catch let error as AcpmuxConnection.RPCError {
            throw AgentFeatureUnavailable(Self.handoffMessage(error, macName: summary.macName))
        }
    }

    static func handoffDraft(_ value: JSONValue, target: AgentHandoffTarget) -> AgentHandoffDraft? {
        guard let id = value["handoffId"]?.stringValue, let capsule = value["capsule"] else { return nil }
        let coverage = (value["target"]?["coverage"]?.arrayValue ?? value["source"]?["coverage"]?.arrayValue ?? []).compactMap { item -> AgentHandoffDraft.Coverage? in
            guard let name = item["item"]?.stringValue, let status = item["status"]?.stringValue.flatMap(AgentHandoffDraft.Coverage.Status.init(rawValue:)) else { return nil }
            return .init(item: name, status: status, detail: item["detail"]?.stringValue)
        }
        return AgentHandoffDraft(
            id: id, revision: Int(value["revision"]?.numberValue ?? 0), target: target,
            capsule: capsule["text"]?.stringValue ?? "", maxBytes: Int(capsule["maxBytes"]?.numberValue ?? 65536),
            coverage: coverage, checkpointReference: capsule["checkpoint"]?["ref"]?.stringValue, promptID: value["promptId"]?.stringValue
        )
    }

    static func handoffMessage(_ error: AcpmuxConnection.RPCError, macName: String? = nil) -> String {
        switch error.reason {
        case "source_busy": "Wait for the agent to finish (no turn running, nothing queued or waiting) before continuing elsewhere."
        case "checkpoint_required": "Save a repository checkpoint first."
        case "permission.person_required": "Confirm this on your Mac to continue."
        default: error.shownMessage(mac: macName)
        }
    }

    public func startHandoff(_ draft: AgentHandoffDraft) async throws -> AgentHandoffReceipt {
        guard let hub else { throw LinkError(code: "offline", message: "Not connected to the Mac") }
        do {
            let reply = try await hub.request("_acpmux/handoff_start", .object([
                "handoffId": .string(draft.id), "revision": .number(Double(draft.revision)),
                "promptId": .string(draft.promptID ?? draft.id),
                "capsule": .object(["text": .string(draft.capsule), "memoryRefs": .array([])]),
                "checkpoint": .object(["ref": .string(draft.checkpointReference ?? ""), "attest": .bool(true)]),
            ]))
            return AgentHandoffReceipt(targetSessionID: reply["targetSessionId"]?.stringValue ?? "", targetName: draft.target.name)
        } catch let error as AcpmuxConnection.RPCError {
            throw AgentFeatureUnavailable(Self.handoffMessage(error, macName: summary.macName))
        }
    }

    public func discardHandoff(_ draft: AgentHandoffDraft) async {
        _ = try? await hub?.request("_acpmux/handoff_discard", .object(["handoffId": .string(draft.id)]))
    }

    /// Relative references resolve against the session's folder as acpmux
    /// reports it (absolute); the summary's is the workspace's, abbreviated
    /// with `~` for display, which can't be resolved on the phone.
    var baseDirectory: String {
        if let cwd = hub?.sessions[sessionID]?.cwd, cwd.hasPrefix("/") { return cwd }
        return summary.cwd
    }

    /// A recorded prompt image's bytes from acpmux (`_acpmux/attachment`: only an image this
    /// session's own log names is read).
    public func attachmentData(_ attachment: AgentAttachment) async -> Data? {
        guard let id = attachment.recordedImageID else { return nil }
        if let cached = imageCache[id] { return cached }
        // One read per image: a thumbnail and its preview asking at once share it.
        if let reading = imageReads[id] { return await reading.value }
        let hub = hub, session = sessionID
        let reading = Task { @MainActor () -> Data? in
            guard let hub,
                  let reply = try? await hub.request("_acpmux/attachment", .object(["sessionId": .string(session), "id": .string(id)])),
                  let base64 = reply["data"]?.stringValue else { return nil }
            return Data(base64Encoded: base64)
        }
        imageReads[id] = reading
        let data = await reading.value
        imageReads[id] = nil
        // A refusal or a dropped link is not cached: the next look tries again.
        if let data {
            imageCache[id] = data
            imageCacheOrder.append(id)
            while imageCacheOrder.count > Self.imageCacheLimit { imageCache[imageCacheOrder.removeFirst()] = nil }
        }
        return data
    }

    /// The whole record of a tool output the Mac sent cut (``ACPToolOutputCut``): that one seq,
    /// read with no cut, decoded off the main actor. Nil when the link is down, the read fails or
    /// the record is no tool call; the next open of the output asks again.
    public func fullToolOutput(_ cut: ACPToolOutputCut) async -> ACPToolCallUpdate? {
        guard cut.seq > 0, let hub, hub.isReady else { return nil }
        guard let reply = try? await hub.request("_acpmux/events", .object([
            "sessionId": .string(sessionID), "afterSeq": .number(Double(cut.seq - 1)), "limit": .number(1),
        ]), timeout: Self.pageTimeout),
              let record = reply["events"]?.arrayValue?.first,
              record["seq"]?.numberValue == Double(cut.seq) else { return nil }
        let mapper = records
        return await Task.detached(priority: .userInitiated) { mapper.toolCallUpdate(in: record) }.value
    }

    /// Recorded prompt images read this launch, by acpmux id (the newest few: bubbles scroll back).
    private var imageCache: [String: Data] = [:]
    private var imageCacheOrder: [String] = []
    private var imageReads: [String: Task<Data?, Never>] = [:]
    static let imageCacheLimit = 24

    public var artifactSource: any ArtifactSource {
        let hub = hub
        let directory = baseDirectory
        let scope = ArtifactThumbnailOwner.remote(
            accountID: summary.accountID, macID: summary.macID,
            resource: "agent:\(sessionID):\(directory)")
        return LinkFileArtifactSource(macName: summary.macName, baseDirectory: directory,
                                      thumbnailCacheScope: scope) {
            await MainActor.run { hub?.macLink }
        }
    }

    /// Display copy for a refused call, said on its own: the chat's top notice, a send that came
    /// back, a toast, an alert. A link failure is its sentence-case line, naming `macName` when
    /// given ("Reconnecting to Studio Mac…", ``LinkController/line(_:macName:)``); the lower-case
    /// fragment once showed under a chat's title as "reconnecting to the Mac" (Aziz, 2026-12-05).
    static func message(_ error: any Error, macName: String? = nil) -> String {
        refusal(error, macName: macName) ?? LinkController.line(error, macName: macName)
    }

    /// The same copy inside a sentence of the caller's ("…didn't show here: <reason>. Check…"):
    /// a link failure is its lower-case fragment (``LinkController/reason(_:)``).
    static func reason(_ error: any Error) -> String {
        refusal(error) ?? LinkController.reason(error)
    }

    /// A refusal's own words (an approval, an RPC's reason or the agent's), or nil for a link failure.
    /// `macName` names the chat's Mac in a refusal of this iPhone's agent chats.
    private static func refusal(_ error: any Error, macName: String? = nil) -> String? {
        if error is AcpmuxHub.PeerAllowOnceOnly {
            return "From an iPhone you can allow this other machine's request once, or deny it. Choose Allow once."
        }
        if error is AcpmuxHub.ApproverUnsupported {
            return "Not approved: update cmux on the Mac to approve from this iPhone, or approve on the Mac."
        }
        if let failure = error as? PhoneKeys.Failure { return "Not approved: \(failure.message)" }
        if let error = error as? AcpmuxConnection.RPCError {
            // The Mac refuses this iPhone's agent chats (removed from it, or its cmux older than
            // this iPhone's lane): the phone's own sentence, naming the chat's Mac when known.
            if let refused = AgentStartCopy.refusal(error.reason, mac: macName) { return refused }
            // An agent's own refusal ("model unavailable") says what is wrong in the chat;
            // a dump (a type name, JSON) or an empty message falls through to the type's copy.
            let raw = error.message.trimmingCharacters(in: .whitespacesAndNewlines)
            if error.reason == nil, !raw.hasPrefix("no pending permission"), UserFacingError.displayable(raw) != nil,
               let said = TurnFailureCopy.plainIfSaid(raw) {
                return said
            }
            // RPCError's copy (reasons, "Already answered", an agent's JSON error) lives on the type.
            if let text = error.errorDescription { return text }
        }
        return nil
    }

    func linkDown() {
        accountRefreshTask?.cancel()
        inheritedDefaultRouteID = nil
        if !accountChoices.isEmpty { emit(.accountsAvailable([])) }
        // An attach still waiting on the old connection ends without touching this chat.
        generation += 1
        attachTask?.cancel()
        attachTask = nil
        retryTask?.cancel()
        retryTask = nil
        failures = 0
        attached = false
        attaching = false
        refillPending = false
        held = []
        // A catch-up the drop ended says nothing: the next one does.
        reattach = nil
        // A gap still filling stays open: the next attach that catches up reads on from
        // where it stopped (`startGapFill`).
        gapTask?.cancel()
        gapTask = nil
        saveKept()
        // The link's own line ("Connecting to {Mac}…") speaks now, not the read the drop ended.
        say(loadFailure: nil)
        emit(.status(.disconnected))
        shownLinkChanged()
        // A chat with history catches up again when the link comes back (a new chat stays new).
        if lastSeq > 0 { emit(.historyLoading(true)) }
    }

    /// The Mac dropped notifications to this connection (`_acpmux/lagged`): attach again
    /// from the last record applied, holding live records until that page is in, so the
    /// records in the gap are applied in order instead of skipped as older than `lastSeq`.
    func refill() {
        // An attach in flight may have read its page before the Mac dropped records: it reads
        // on before applying what it held (`attach`).
        guard !attaching else {
            refillPending = true
            return
        }
        attached = false
        linkUp(.lag)
    }

    /// A lag that came while an attach ran (`refill`).
    private var refillPending = false

    /// Counts attaches and link drops: an attach whose number is no longer current (the link
    /// dropped, or a newer attach started) applies nothing.
    private var generation = 0
    /// Attaches failed in a row since the last one that caught up.
    private var failures = 0
    /// What the chat's failing read says (``AgentSessionEvent/loadFailed(_:)``), nil while none is
    /// failing: said at the first failure of a run, taken back when a read catches up or the link
    /// drops. A reader that opens meanwhile is told it (``reader(holdingFirst:)``).
    private var loadFailure: String?

    private func say(loadFailure said: String?) {
        guard loadFailure != said else { return }
        loadFailure = said
        emit(.loadFailed(said))
    }
    /// The next attach after a failed one (`scheduleRetry`).
    private var retryTask: Task<Void, Never>?
    /// The attach running (`linkUp`), cancelled when the link drops.
    private var attachTask: Task<Void, Never>?
    /// The longest one catch-up request may take: a link that stops answering without
    /// closing fails the page, and the attach tries again (`scheduleRetry`).
    static let pageTimeout: Duration = .seconds(30)

    /// The catch-up running, when the chat held records as it started: what the timeline is told
    /// when it ends (``ChatReattach``).
    private var reattach: (said: ChatReattach, began: ContinuousClock.Instant)?
    /// The last catch-up of a chat that held records, as the timeline was told it; tests read it.
    private(set) var lastReattach: ChatReattach?

    /// A catch-up ended (caught up, read again, or failed): said once, with what it took.
    private func sayReattach(_ state: ChatReattach.State? = nil) {
        guard let run = reattach else { return }
        reattach = nil
        var said = run.said
        if let state { said.state = state }
        lastReattach = said
        said.emit(macID: summary.macID, since: run.began)
    }

    func linkUp(_ trigger: ChatReattach.Trigger = .link) {
        // A channel is ready: prompts held for one the Mac refused go on it now.
        if let hub, hub.isReady { reconnectingRefused = false }
        // Prompts a blip held go first, in order.
        flushHeldPrompts()
        if let hub, hub.isReady { shownLinkChanged() }
        // Kept records still being read: the attach starts once they are in (`restoreKept`).
        guard !attaching, !restoring, !isGone, let hub, hub.isReady else { return }
        retryTask?.cancel()
        retryTask = nil
        gapTask?.cancel()
        gapTask = nil
        attaching = true
        generation += 1
        let generation = generation
        // A chat with nothing yet opens; one that holds records catches up, and says how.
        reattach = lastSeq > 0
            ? (said: ChatReattach(state: .resumed, trigger: keptRestored && trigger == .link ? .kept : trigger), began: ContinuousClock.now)
            : nil
        // The task holds the source only between its requests, never across one: a chat
        // nobody keeps goes away while a page is read, and its deinit cancels the read.
        attachTask = Task { [weak self] in
            while let read = self?.nextRead(generation) {
                let pages = await Self.readPages(hub, read) { [weak self] in self?.generation == generation }
                guard self?.caughtUp(pages, read, generation) == true else { return }
            }
        }
    }

    isolated deinit {
        attachTask?.cancel()
        retryTask?.cancel()
        gapTask?.cancel()
        earlierTask?.cancel()
        earlierRetryTask?.cancel()
        accountRefreshTask?.cancel()
        accountSwitch?.cancel()
        pagesAhead?.forget()
    }

    /// How many history reads in a row may be refused as an unresolved session, with the Mac
    /// unable to say whether it has the chat, before the chat is taken as gone.
    static let goneAfterRefusals = 5

    /// How long a failed attach waits before the next try: 250 ms, doubling, at most 15 s.
    static func retryDelay(afterFailures failures: Int) -> Duration {
        .milliseconds(min(15_000, 250 << min(max(failures - 1, 0), 6)))
    }

    /// A failed attach (a page refused or timed out on a link that stays up) tries again, from
    /// the last record applied. Stops when an attach catches up, the link drops (`linkDown`),
    /// another attach starts (`linkUp`) or the source goes away.
    private func scheduleRetry() {
        failures += 1
        let delay = Self.retryDelay(afterFailures: failures)
        let (hub, session) = (hub, sessionID)
        let refused = Self.isUnresolved(lastFailure)
        retryTask = Task { @MainActor [weak self] in
            // A chat the Mac says it no longer has is never asked for again (`chatGone`).
            if let hub {
                let presence = await hub.presence(of: session)
                guard !Task.isCancelled, let self else { return }
                // A Mac that cannot say: a run of reads each refused as an unresolved session
                // ends as gone too. A read that failed any other way, or a Mac that says the
                // chat is here, starts the run again.
                self.refusals = presence == .unknown && refused ? self.refusals + 1 : 0
                if presence == .gone || self.refusals >= Self.goneAfterRefusals {
                    self.chatGone()
                    return
                }
            }
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.retryTask = nil
            self?.linkUp(.retry)
        }
    }

    /// The Mac said it no longer has this chat (``AcpmuxHub/presence(of:timeout:)``), or refused
    /// ``goneAfterRefusals`` reads of it in a row as an unresolved session without being able to
    /// say: nothing is read for it again on any link.
    private(set) var isGone = false

    /// Why the last history read failed, when it did.
    private var lastFailure: (any Error)?
    /// Reads in a row refused as an unresolved session while the Mac could not say whether it
    /// has the chat. Kept across link drops: only a read that works, a failure of another kind
    /// or the Mac's own "here" ends the run.
    private var refusals = 0

    /// A request refused because its chat could not be resolved: the Mac's phone host's answer
    /// for a chat acpmux no longer has, and for one its agent service was slow to name
    /// (`services.rs` `unresolved_reply`).
    static func isUnresolved(_ error: (any Error)?) -> Bool {
        guard let error = error as? AcpmuxConnection.RPCError, error.code == -32602 else { return false }
        return error.message == "Session exposure could not be resolved"
    }

    /// The chat is gone from the Mac: the history read stops for good, the loading state ends,
    /// the person is told once, and the hub is told so the tab can close (``AcpmuxHub/onChatGone``).
    private func chatGone() {
        guard !isGone else { return }
        isGone = true
        retryTask = nil
        attachTask?.cancel()
        attachTask = nil
        attaching = false
        let nothingShown = lastSeq == 0 && replay.events.isEmpty
        log.info("chat \(self.sessionID, privacy: .public) is gone from the Mac; nothing shown \(nothingShown, privacy: .public)")
        emit(.historyLoading(false))
        emit(.status(.closed))
        emit(.clientError("This chat is no longer on \(summary.macName)."))
        hub?.onChatGone?(sessionID, nothingShown)
    }

    /// One catch-up's start: from the last record applied (none: a first attach).
    struct CatchUpRead {
        let sessionID: String
        let after: Int
        /// A reattach may read the newest records first and leave a gap before them: none
        /// is filling now (one gap at a time).
        var allowGap = true
        /// The first catch-up after kept records were restored (``restoreKept()``): a gap longer
        /// than one page means the kept copy is old, and the chat opens fresh instead of paging
        /// through everything since (``CatchUpPages/keptTooOld``).
        var fromKept = false
        var firstAttach: Bool { after == 0 }
    }

    /// A reattach's tail-first read: the newest page starts at `seq`, the prompt of turn
    /// `turnID`, and the records after `after` and before `seq` are still on the Mac.
    struct CatchUpGap: Equatable {
        let after: Int
        let seq: Int
        let turnID: String
    }

    /// What a catch-up read: the attach reply, its records in seq order, whether older ones
    /// exist (a first attach), and the error that stopped it, if one did.
    struct CatchUpPages {
        var result: JSONValue = .null
        var page: [JSONValue] = []
        var earlier = false
        /// Set when `page` is the newest records with a gap before them (tail-first).
        var gap: CatchUpGap?
        var failure: (any Error)?
        /// A catch-up from kept records found more than one page since them: nothing was read past
        /// the attach reply, and the chat opens on its newest page instead (``dropKept()``).
        var keptTooOld = false
        /// `keptTooOld`, and `page` is already that newest page (the Mac read the kept copy's
        /// catch-up tail-first): it is applied as an open's, with no second read.
        var opensOnPage = false
        /// Requests made.
        var requests = 0
    }

    /// The next catch-up of attach `generation`, or nil when it is no longer current.
    private func nextRead(_ generation: Int) -> CatchUpRead? {
        guard generation == self.generation else { return nil }
        refillPending = false
        // What the chat shows is being replaced: the newest page, read as a first attach.
        if staleKept != nil { return CatchUpRead(sessionID: sessionID, after: 0) }
        return CatchUpRead(sessionID: sessionID, after: lastSeq, allowGap: gapFill == nil,
                           fromKept: keptRestored)
    }

    /// The `beforeSeq` of a tail-first reattach: past any seq, so the page is the newest
    /// records after `afterSeq`. 2^40, written as a plain integer (acpmux reads it as a u64).
    static let tailBeforeSeq: Double = 1_099_511_627_776

    /// Where the newest records of a tail-first reattach start: at the first prompt of
    /// `page` (what is before it belongs to a turn in the gap, and is read with it). A
    /// retried attempt's prompt (`auto_resume`) continues the turn before it, so it is no
    /// start. Nil when the page holds no prompt.
    static func tailStart(_ page: [JSONValue], after: Int) -> (index: Int, gap: CatchUpGap)? {
        for (index, record) in page.enumerated() where isPrompt(record) {
            let msg = record["msg"]
            guard msg?["_meta"]?["provenance"]?["kind"]?.stringValue != "auto_resume",
                  let turnID = msg?["turnId"]?.stringValue,
                  let seq = record["seq"]?.numberValue, Int(seq) > after else { continue }
            return (index, CatchUpGap(after: after, seq: Int(seq), turnID: turnID))
        }
        return nil
    }

    /// A prompt record: where a turn starts (``AgentTranscriptCache/isPrompt(_:)``).
    static func isPrompt(_ record: JSONValue) -> Bool {
        AgentTranscriptCache.isPrompt(record)
    }

    /// Reads from `read.after` to the log's end (a first attach: the newest page only, from its
    /// first prompt; older pages come with ``loadEarlierHistory()``). Each request is bounded, and none is sent once the
    /// attach is no longer `current` (the link dropped, another attach started, the chat went
    /// away): the hub's next connection is not its own.
    private static func readPages(_ hub: AcpmuxHub, _ read: CatchUpRead, current: @escaping () -> Bool) async -> CatchUpPages {
        var out = CatchUpPages()
        func request(_ method: String, _ params: [String: JSONValue]) async throws -> JSONValue {
            guard current(), !Task.isCancelled else { throw CancellationError() }
            out.requests += 1
            return try await hub.request(method, .object(params), timeout: pageTimeout)
        }
        do {
            var params: [String: JSONValue] = [
                "sessionId": .string(read.sessionID),
                "limit": .number(Double(pageSize)),
                "kinds": kinds(hub),
                "eventStream": .bool(true),
            ]
            if read.firstAttach {
                params["maxBytes"] = .number(Double(openBytes))
                params["toolOutputMaxBytes"] = .number(Double(toolOutputMaxBytes))
                params["joinChunks"] = .bool(true)
            } else {
                params["afterSeq"] = .number(Double(read.after))
                if read.allowGap {
                    // Tail-first: with both cursors acpmux reads the newest `limit` records
                    // between them (`_acpmux/attach`, cmux-tui acpmux server/requests.rs),
                    // capped as an open is, so a reattach after hours away reads what an
                    // open reads, not every record it missed.
                    // From kept records too: a gap past one page drops the kept copy
                    // (`keptTooOld`) instead of filling in behind it, and the page read here is
                    // then the newest one, the page the chat opens on. Read forward, that page
                    // (400 records, no byte cap) was thrown away and the newest one read after it.
                    params["beforeSeq"] = .number(tailBeforeSeq)
                    params["maxBytes"] = .number(Double(openBytes))
                    params["toolOutputMaxBytes"] = .number(Double(toolOutputMaxBytes))
                    // The page a kept copy may open on is read as an open's: a streamed reply's
                    // chunks joined, so they take no slot of `limit` each and the page starts at a
                    // prompt as often as an open's does. Each joined record holds only chunks after
                    // `afterSeq` (the scan ends there), so it goes on from where the kept copy ends.
                    if read.fromKept { params["joinChunks"] = .bool(true) }
                }
            }
            out.result = try await request("_acpmux/attach", params)
            let page = out.result["events"]?.arrayValue ?? []
            // A reattach (the link came back, or the Mac said this connection lagged) needs
            // every record after the last one applied, in order. Otherwise the next live record
            // moves `lastSeq` past the rest of the gap, and the chat never sees what was in it (a
            // turn's end, a decision made on the Mac). A page that holds them all (no
            // `hasMore`) is applied as it is. A longer gap is read tail-first: the newest page
            // shows now, and the records before it fill in afterwards (`startGapFill`).
            // Without that (one gap filling already, a Mac that pages forward only, a newest
            // page inside one turn longer than itself) the reattach pages forward from the
            // last record applied until a page reaches the log's end, as it always did.
            if read.fromKept, out.result["hasMore"] == .bool(true) {
                // The kept copy is more than a page behind: open on the newest page instead
                // (``dropKept()``), not on a gap after an old copy.
                out.page = page
                out.keptTooOld = true
                // The page holds to the log's end (`pageThrough` is `lastSeq`: acpmux read it
                // tail-first): it is the newest page. A Mac that ignores `beforeSeq` sent the
                // oldest records after the kept copy, and one that sends no `pageThrough` cannot
                // say: the newest page is read next, as before.
                guard let through = out.result["pageThrough"]?.numberValue, let last = out.result["lastSeq"]?.numberValue,
                      through == last, !page.isEmpty else { return out }
                out.opensOnPage = true
            }
            // The newest page, as an open reads it.
            let opens = read.firstAttach || out.opensOnPage
            if !opens {
                var more = out.result["hasMore"] == .bool(true)
                var cursor: Double?
                if more, read.allowGap, let first = page.first?["seq"]?.numberValue, Int(first) > read.after + 1,
                   let newest = page.last?["seq"]?.numberValue {
                    // Records are missing before the page. acpmux sent the newest ones (its
                    // `hasMore`: older records after `afterSeq`); a Mac that ignores
                    // `beforeSeq` sent the oldest (`hasMore`: newer ones, written before its
                    // reply's `lastSeq`). One read after the page tells them apart, and is the
                    // forward page either way.
                    let next = try await request("_acpmux/events", [
                        "sessionId": .string(read.sessionID), "afterSeq": .number(newest),
                        "limit": .number(Double(pageSize)), "kinds": kinds(hub),
                    ])
                    let events = next["events"]?.arrayValue ?? []
                    let nextMore = !events.isEmpty && next["hasMore"] == .bool(true)
                    if let after = events.first?["seq"]?.numberValue, Int(after) <= stateSeq(out.result) {
                        out.page = page + events
                        more = nextMore
                    } else if let tail = tailStart(page, after: read.after) {
                        out.page = Array(page[tail.index...]) + events
                        out.gap = tail.gap
                        more = nextMore
                    } else {
                        // The newest page is inside one turn longer than itself: it has no
                        // prompt to start at, so the gap is read forward first.
                        cursor = Double(read.after)
                    }
                } else {
                    out.page = page
                }
                cursor = cursor ?? out.page.last?["seq"]?.numberValue
                while more, let from = cursor {
                    let next = try await request("_acpmux/events", [
                        "sessionId": .string(read.sessionID), "afterSeq": .number(from),
                        "limit": .number(Double(pageSize)), "kinds": kinds(hub),
                    ])
                    let events = next["events"]?.arrayValue ?? []
                    out.page += events
                    cursor = events.last?["seq"]?.numberValue
                    more = !events.isEmpty && next["hasMore"] == .bool(true)
                }
            } else {
                out.page = page
            }
            // First attach: the newest page only; older pages come as the reader scrolls up.
            out.earlier = opens && out.result["hasMore"] == .bool(true)
            if out.earlier {
                if let first = out.page.firstIndex(where: isPrompt) {
                    // What is before the first prompt belongs to an older turn: it comes with
                    // that turn's page, never twice.
                    out.page.removeFirst(first)
                } else if let oldest = out.page.first?["seq"]?.numberValue {
                    // The page is inside one turn longer than itself (a long run): its prompt
                    // alone is read, so the page has a turn to go in. Without it the chat
                    // opened empty.
                    // A few, since messages steered into the turn are `user_message`s too.
                    let opener = try await request("_acpmux/events", [
                        "sessionId": .string(read.sessionID), "beforeSeq": .number(oldest),
                        "limit": .number(16), "kinds": .array([.string("user_message")]),
                    ])
                    let records = opener["events"]?.arrayValue ?? []
                    let start = records.lastIndex(where: isPrompt)
                    out.page = start.map { [records[$0]] + out.page } ?? out.page
                    out.earlier = start.map { $0 > 0 || opener["hasMore"] == .bool(true) } ?? false
                }
            }
        } catch {
            out.failure = error
        }
        return out
    }

    /// Applies a catch-up's pages. False when it caught up or ended (failed: a retry is
    /// scheduled; stale: nothing is applied); true when it must read again first: the Mac
    /// dropped records while it read (`refill`), and the held records may come after one it
    /// dropped. Applying them would move `lastSeq` past the dropped one for good.
    private func caughtUp(_ pages: CatchUpPages, _ read: CatchUpRead, _ generation: Int) -> Bool {
        guard generation == self.generation else { return false }
        reattach?.said.requests += pages.requests
        reattach?.said.records += pages.page.count
        if let end = pages.result["lastSeq"]?.numberValue, read.after > 0, reattach?.said.behind == 0 {
            reattach?.said.behind = max(0, Int(end) - read.after)
        }
        var read = read
        if pages.keptTooOld {
            reattach?.said.reread = .keptTooOld
            // The kept turns stay until the newest page is read (`staleKept`).
            staleKept = "too old"
            guard pages.opensOnPage else { return true }
            // It is here already: applied below as an open's, in this turn. A read that failed
            // after it (its turn's prompt) applies nothing and is tried again as any failed attach.
            read = CatchUpRead(sessionID: read.sessionID, after: 0)
        }
        // The newest page that replaces what the chat shows is here: the old turns go and it is
        // applied in this turn. A failed read keeps them, and the retry reads the page again.
        if let why = staleKept, read.firstAttach, pages.failure == nil {
            // Said of this catch-up too when an earlier one found it (a link drop or a failed
            // read between them).
            if reattach?.said.reread == nil { reattach?.said.reread = why == "rewound" ? .rewound : .keptTooOld }
            dropKept(because: why)
        }
        // The Mac's log now ends before records this chat applied: its machine came back from a
        // hard stop on what it had synced (a Cloud machine's power loss, a disk restored on
        // resume), and its new records reuse the seqs of the lost ones. Every record up to
        // `lastSeq` would be skipped as seen and the chat would stay as it was; it opens again
        // on the log's newest page instead, as the Mac drops its rows past the log's end and reads
        // on (direct.ts, "the journal of ... went back to").
        if !read.firstAttach, pages.failure == nil, let end = pages.result["lastSeq"]?.numberValue, Int(end) < read.after {
            log.info("attach \(self.sessionID, privacy: .public): the log ends at \(Int(end), privacy: .public), before \(read.after, privacy: .public) applied")
            staleKept = "rewound"
            reattach?.said.reread = .rewound
            return true
        }
        guard apply(pages, read) else {
            sayReattach(.failed)
            attaching = false
            attachTask = nil
            // Live records held meanwhile are newer than the gap: applying them would move
            // `lastSeq` past it for good. The retry reads to the log's end, them included.
            held = []
            scheduleRetry()
            return false
        }
        if let gap = pages.gap {
            gapFill = GapFill(cursor: gap.after, end: gap.seq)
            gapCost = (requests: 0, records: 0, began: ContinuousClock.now)
            reattach?.said.state = .tail
        }
        if refillPending { return true }
        if let said = reattach?.said {
            sayReattach(said.reread != nil ? .reread : said.state == .tail ? .tail : said.requests > 1 ? .forward : .resumed)
        }
        attaching = false
        attachTask = nil
        failures = 0
        attached = true
        say(loadFailure: nil)
        resumePending()
        keepPagesAhead(pages.result, reset: read.firstAttach)
        // The link is back: a page a reader waited for while it was down is read now.
        notKeptBefore = nil
        if earlierWaitsForLink {
            earlierWaitsForLink = false
            if !read.firstAttach, hasReaders, earlierBefore != nil { loadEarlierHistoryDirect() }
        }
        // Its history is here: a later load of it reads "Loading chat…", not "Starting…".
        hub?.forgetStartedHere(sessionID)
        keptRestored = false
        let pending = held
        held = []
        for record in pending { apply(record: record) }
        startGapFill()
        emit(.historyLoading(false))
        saveKept()
        refreshAccounts()
        // A read made while the link was down is told now, with the link back.
        if seenOwed { markSeen() }
        return false
    }

    /// Read only for an open chat, after its transcript is ready. A refused/unsupported
    /// list leaves the normal composer intact. Never replay an old link's account metadata.
    private func refreshAccounts() {
        accountRefreshTask?.cancel()
        guard hasReaders, let hub, hub.isReady, hub.canListAccounts else { return }
        let session = sessionID
        accountRefreshTask = Task { [weak self] in
            let reply = try? await hub.request("_acpmux/route/list", .object(["sessionId": .string(session)]))
            guard !Task.isCancelled, let self else { return }
            self.inheritedDefaultRouteID = reply.flatMap(Self.parseInheritedDefault)
            let choices = reply.map(Self.parseAccounts) ?? []
            if self.accountChoices != choices { self.emitLocal(.accountsAvailable(choices)) }
        }
    }

    // MARK: Reconnect gap (tail-first)

    /// What of a tail-first reattach's gap is still on the Mac: the records after `cursor`
    /// and before `end` (the newest page's first prompt).
    struct GapFill: Equatable {
        var cursor: Int
        let end: Int
    }

    /// The gap being filled, until its last page is in. It outlives a link drop: the next
    /// attach that catches up reads on from `cursor`.
    private(set) var gapFill: GapFill?
    /// The reads filling it, after the newest records showed; cancelled when the link drops
    /// or another attach starts.
    private var gapTask: Task<Void, Never>?
    /// Each gap page's byte cap, as an older page's.
    static let gapBytes = olderBytes

    /// Gap pages that failed in a row: the next read waits ``retryDelay(afterFailures:)``.
    private var gapFailures = 0
    /// What filling the gap took so far, said when its last page is in (`hub`/`chat_gap`).
    private var gapCost: (requests: Int, records: Int, began: ContinuousClock.Instant)?

    /// Reads the gap oldest first, one bounded page at a time, while live records go on
    /// arriving (they are newer than anything in it). A page that fails is read again after the
    /// attach's backoff (``retryGapFill(_:)``), and the next attach that catches up (the link
    /// back, a lag) starts it again from `cursor` too.
    private func startGapFill() {
        guard gapTask == nil, gapFill != nil, attached, let hub, hub.isReady else { return }
        let generation = generation
        let sessionID = sessionID
        // The task holds the source only between its requests, never across one.
        gapTask = Task { [weak self] in
            while let fill = self?.gapFill, self?.generation == generation, !Task.isCancelled {
                let page: JSONValue
                do {
                    page = try await hub.request("_acpmux/events", .object([
                        "sessionId": .string(sessionID), "afterSeq": .number(Double(fill.cursor)),
                        "limit": .number(Double(Self.pageSize)), "maxBytes": .number(Double(Self.gapBytes)),
                        "toolOutputMaxBytes": .number(Double(Self.toolOutputMaxBytes)), "kinds": Self.kinds(hub),
                    ]), timeout: Self.pageTimeout)
                } catch {
                    if self?.generation == generation, !Task.isCancelled {
                        log.info("gap \(sessionID, privacy: .public) after \(fill.cursor, privacy: .public): page failed, read again after a backoff")
                        self?.gapTask = nil
                        self?.retryGapFill(generation)
                    }
                    return
                }
                guard let self, self.generation == generation, !Task.isCancelled else { return }
                self.gapFailures = 0
                self.applyGap(page, fill)
            }
            if self?.generation == generation { self?.gapTask = nil }
        }
    }

    /// A gap page that failed (refused, timed out) on a link that stays up is read again, 250 ms
    /// doubling to 15 s, as the Mac reads a lag's records again (direct.ts `readMissedAfterLag`).
    /// It used to wait for the next attach, which a link that stays up never makes: the turns in
    /// the gap stayed as the chat had them, an older one "Working" for good. The wait is the gap's
    /// task, so a link drop, another attach or a dropped kept copy cancels it.
    private func retryGapFill(_ generation: Int) {
        gapFailures += 1
        let delay = Self.retryDelay(afterFailures: gapFailures)
        gapTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.generation == generation else { return }
            self.gapTask = nil
            self.startGapFill()
        }
    }

    /// Sends one gap page to the chat: its records before the gap's end, in order, each once.
    private func applyGap(_ page: JSONValue, _ fill: GapFill) {
        guard gapFill == fill else { return }
        let events = page["events"]?.arrayValue ?? []
        var cursor = fill.cursor
        var done = events.isEmpty || page["hasMore"] != .bool(true)
        var gapRecords: [JSONValue] = []
        for record in events {
            guard let number = record["seq"]?.numberValue else { continue }
            let seq = Int(number)
            if seq >= fill.end {
                done = true
                break
            }
            guard seq > cursor else { continue }
            gapRecords.append(record)
            cursor = seq
        }
        // A page that moves nothing on while promising more would be read forever.
        if !done, cursor == fill.cursor { done = true }
        gapFill = done ? nil : GapFill(cursor: cursor, end: fill.end)
        gapCost?.requests += 1
        gapCost?.records += gapRecords.count
        if done, let cost = gapCost {
            gapCost = nil
            ChatReattach.gapFilled(macID: summary.macID, requests: cost.requests, records: cost.records, since: cost.began)
        }
        var mapped: [AgentSessionEvent] = []
        for record in gapRecords {
            for event in records.map(record) {
                switch event {
                case .permissionRequest(let request):
                    // Shown already (still open, from the attach reply's list): not twice.
                    guard seenPermissions.insert(request.id).inserted else { continue }
                case .question(let question):
                    questions[question.id] = question
                    guard seenPermissions.insert(question.id).inserted else { continue }
                default:
                    break
                }
                mapped.append(event)
            }
        }
        log.info("gap \(self.sessionID, privacy: .public) after \(fill.cursor, privacy: .public): \(gapRecords.count, privacy: .public) records, through \(cursor, privacy: .public), done \(done, privacy: .public)")
        // A later reader of this source gets the gap's records where they belong: before
        // the marker, which goes once the gap is filled.
        flushOpenChunk()
        if let marker = replay.lastIndex(where: { if case .gapOpened = $0 { true } else { false } }) {
            replay.insert(contentsOf: mapped, at: marker)
            if done { replay.remove(at: marker + mapped.count) }
        }
        guard !mapped.isEmpty || done else { return }
        for continuation in continuations.values { continuation.yield(.gapPage(mapped, done: done)) }
    }

    /// Applies what a catch-up read as one batch. False when a request failed: a reattach
    /// applies what it read up to its last record (no gap: pages are read oldest first from
    /// `lastSeq`), and the rest waits for the retry.
    private func apply(_ pages: CatchUpPages, _ read: CatchUpRead) -> Bool {
        let (result, page) = (pages.result, pages.page)
        log.info("attach \(self.sessionID, privacy: .public) after \(read.after, privacy: .public): \(page.count, privacy: .public) records, through \(page.last?["seq"]?.numberValue ?? 0, privacy: .public), held \(self.held.count, privacy: .public), failed \(pages.failure != nil, privacy: .public)")
        lastFailure = pages.failure
        if pages.failure == nil { refusals = 0 }
        if let failure = pages.failure {
            // Said once per run of failures, not on every retry.
            if failures == 0 { say(loadFailure: Self.message(failure, macName: summary.macName)) }
            // A first attach's page is the newest records, with a gap before them until the
            // older pages are in: nothing of it is applied. A reattach's is the oldest after
            // `lastSeq`: what was read has no gap and is applied.
            // A tail-first page has a gap before it: applied without its gap it would move
            // `lastSeq` past the gap for good. The retry reads it tail-first again.
            guard !read.firstAttach, pages.gap == nil, !page.isEmpty else { return false }
            beginHistory()
            for record in page { apply(record: record) }
            endHistory()
            return false
        }
        if let detail = result["session"], let session = AcpmuxSession(detail) {
            summary.status = session.summaryStatus
            keepsName = session.titleSource == "kept"
            if let name = session.shownName { summary.name = name }
            // The chat's real name (never its prompt) for the header and the composer.
            if let name = session.chatName { emit(.update(.sessionInfo(title: name))) }
        }
        // The replay boundary is the attach reply: its page (and the session state it
        // carries) is history, applied as one change, so the chat opens on the whole
        // transcript instead of animating every past record in (or, on a reattach, the
        // records missed while the link was down). Records after the reply are live.
        beginHistory()
        if read.firstAttach {
            kept = []
            keptEarlier = pages.earlier
            emit(.earlierHistory(pages.earlier))
            // Older pages are read before the oldest prompt shown.
            earlierBefore = pages.earlier ? page.first(where: Self.isPrompt)?["seq"]?.numberValue.map { Int($0) } : nil
            earlierCarry = []
            heldEarlier = nil
            dropFirstPage()
        }
        // The reply's session state is as of its `lastSeq` (read with it, before its page),
        // and a catch-up may read records written after it: a turn that ended in a later page
        // must not show as running again. The state goes in at that seq, among the records.
        let boundary = Self.stateSeq(result)
        var stateApplied = false
        // Tail-first: the turns the chat has, then a gap, then these newest records.
        if let gap = pages.gap {
            emit(.gapOpened(beforeTurnID: gap.turnID))
            // The gap's records reach the chat but not the kept copy (`applyGap`): the kept
            // copy starts again at these newest records, with older ones on the Mac, so a
            // restore never shows the turns before the gap joined to these with nothing between.
            kept = []
            keptEarlier = true
        }
        for record in page {
            if !stateApplied, Int(record["seq"]?.numberValue ?? 0) > boundary {
                applyState(result, page: page)
                stateApplied = true
            }
            apply(record: record)
        }
        if !stateApplied { applyState(result, page: page) }
        endHistory()
        return true
    }

    /// The seq an attach reply's session state is as of: its `lastSeq` (an acpmux that does
    /// not send it: after the whole catch-up, as before).
    static func stateSeq(_ result: JSONValue) -> Int {
        if let seq = result["lastSeq"]?.numberValue { return Int(seq) }
        return .max
    }

    /// An attach reply's session state, in the catch-up at its own seq (`stateSeq`): what
    /// the catch-up applies after it is the records in `page` and `held` newer than `lastSeq`.
    private func applyState(_ result: JSONValue, page: [JSONValue]) {
        // The session's models, modes and options as acpmux kept them then (D4: a running
        // chat had no model menu, as they only came with later updates). After the records
        // before it: a pick (set_model, set_mode, set_config_option) writes no record, so an
        // older update must not win over the state.
        if let detail = result["session"] {
            for event in Self.sessionState(detail) {
                if case .modelsAvailable(let models, _) = event { knownModels = models }
                emit(event)
            }
        }
        // Permissions still open (records may be older than the page). Before the records
        // after the state, so a decision among them lands after its request; an ask whose own
        // request comes after the state (later in the catch-up, or held) comes with it
        // instead, in order (on the turn it belongs to). An ask whose record comes later
        // still (it raced the reply) is sent again with that record, and the chat moves it to
        // its turn (`AgentChatStore`).
        let laterAsks = Set((page + held).compactMap { record -> String? in
            let seq = Int(record["seq"]?.numberValue ?? 0)
            guard seq == 0 || seq > lastSeq, record["kind"]?.stringValue == "permission_request" else { return nil }
            return record["msg"]?["permissionId"]?.stringValue
        })
        for entry in result["session"]?["pending"]?.arrayValue ?? [] {
            if let id = entry["permissionId"]?.stringValue, !laterAsks.contains(id), let request = entry["request"],
               let event = records.permission(id, request: request) { emitPermission(event, listedOnly: true) }
        }
        emit(.status(summary.status))
    }

    /// The session's models (from attach), for the menu after a pick.
    private var knownModels: [ACPModelInfo] = []
    private var accountChoices: [AgentAccountChoice] = []
    private var inheritedDefaultRouteID: String?
    private var accountRefreshTask: Task<Void, Never>?
    /// Route picks are ordered. A prompt waits for the latest pick so it cannot start on the
    /// previous account while the Mac is still restarting the chat.
    private var accountSwitch: Task<AccountSwitchOutcome, Never>?

    /// `_acpmux/attach`'s session detail as chat events: `models` ({currentModelId,
    /// availableModels}), else a config option of category `model`; `modes` ({currentModeId,
    /// availableModes}); `configOptions` (effort and the rest).
    static func sessionState(_ detail: JSONValue) -> [AgentSessionEvent] {
        var events: [AgentSessionEvent] = []
        let options: [ACPConfigOption] = detail["configOptions"].flatMap { value in
            guard case .array = value, let data = try? JSONEncoder().encode(value) else { return nil }
            return try? JSONDecoder().decode([ACPConfigOption].self, from: data)
        } ?? []
        var models = (detail["models"]?["availableModels"]?.arrayValue ?? []).compactMap { model -> ACPModelInfo? in
            guard let id = model["modelId"]?.stringValue, !id.isEmpty else { return nil }
            return ACPModelInfo(id: id, name: model["name"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? id)
        }
        var current = detail["models"]?["currentModelId"]?.stringValue
        if models.isEmpty, let option = options.first(where: { $0.category == "model" || $0.id == "model" }) {
            models = option.options.map { ACPModelInfo(id: $0.value, name: $0.name.flatMap { $0.isEmpty ? nil : $0 } ?? $0.value) }
            current = option.currentValue
        }
        if !models.isEmpty { events.append(.modelsAvailable(models, current: current)) }
        let modes = (detail["modes"]?["availableModes"]?.arrayValue ?? []).compactMap { mode -> ACPMode? in
            guard let id = mode["id"]?.stringValue, !id.isEmpty else { return nil }
            return ACPMode(id: id, name: mode["name"]?.stringValue ?? id, description: mode["description"]?.stringValue)
        }
        if !modes.isEmpty { events.append(.modesAvailable(modes, current: detail["modes"]?["currentModeId"]?.stringValue)) }
        if !options.isEmpty { events.append(.update(.configOptions(options))) }
        // The agent's newest slash commands, as acpmux keeps them (`availableCommands`, its last
        // `available_commands_update`, hub/views.rs): an agent lists them once, when the chat
        // starts, long before the page the phone opens on, so without this the composer's `/`
        // menu held only cmux's own commands (a Codex chat full of skills listed three).
        if let commands = commandsUpdate(detail["availableCommands"]) { events.append(.update(commands)) }
        // Whether a failed turn holds the queue now (its `queue_paused` record may be older
        // than the history the chat opened on).
        if case .bool(let paused)? = detail["queuePaused"] { events.append(.queuePaused(paused, reason: nil)) }
        return events
    }

    /// The slash commands of a session detail's `availableCommands`: the whole update acpmux
    /// kept (`{sessionUpdate: "available_commands_update", availableCommands: [...]}`), or a bare
    /// list. Nil when it names none.
    static func commandsUpdate(_ value: JSONValue?) -> ACPSessionUpdate? {
        guard let value, value != .null else { return nil }
        let update: JSONValue = value.arrayValue != nil
            ? .object(["sessionUpdate": .string("available_commands_update"), "availableCommands": value])
            : value
        guard update["sessionUpdate"]?.stringValue == "available_commands_update",
              let decoded = try? AcpmuxRecords.decode(ACPSessionUpdate.self, update),
              case .availableCommands = decoded else { return nil }
        return decoded
    }

    // MARK: Older history (scrolling up)

    /// Older records are read before this seq: the oldest record read (the oldest prompt shown,
    /// or the oldest record of the turn above it, kept in `earlierCarry`); nil when the chat
    /// shows its start (or has not opened).
    private var earlierBefore: Int?
    /// Records read before the oldest prompt shown (the end of the turn above it): they go in
    /// with the page that reaches their prompt, and are not read again.
    private var earlierCarry: [JSONValue] = []
    /// The older read on the wire, from this `before` (nil: none).
    private var readingEarlier: Int?
    /// The chat asked for an older page and has none yet: the read on the wire shows when it lands.
    private var earlierWanted = false
    /// The next older page, read and decoded ahead while the chat shows the one after it
    /// (one page at most: the records back to the next prompt, in `olderBytes` reads).
    private var heldEarlier: AcpmuxEarlierPage?
    /// The older read on the wire (`readingEarlier`'s): cancelled when no chat reads this source
    /// any more (``readerLeft()``), when it drops its kept copy, and when it goes away.
    private var earlierTask: Task<Void, Never>?
    /// Older reads that failed in a row (a refused, timed-out or non-advancing page): the next
    /// read waits ``retryDelay(afterFailures:)`` after the last, 250 ms doubling to 15 s, so a
    /// reader near the top of a chat whose reads fail does not send one per scroll step.
    private var earlierFailures = 0
    /// No older read starts before this (the last failure plus its delay).
    private var earlierRetryAt: ContinuousClock.Instant?
    /// The read an ask during the delay waits for: it starts when the delay ends.
    private var earlierRetryTask: Task<Void, Never>?
    /// Reads this chat's older pages ahead to disk and answers older reads from it; nil until an
    /// attach on a Mac that says its log's stamp (`keepPagesAhead`).
    private var pagesAhead: ChatPagePrefetcher?
    /// When the last live record of this chat came (nil: none yet on this run).
    private var lastLiveAt: ContinuousClock.Instant?
    /// With the link down, the page before this seq was looked for on this phone and is not
    /// here: the scroll steps that follow do not look again. Cleared when the link is back, and
    /// when the kept copy read from disk brings more.
    private var notKeptBefore: Int?
    /// A reader asked for a page that is not on this phone while the link was down: it is read
    /// when the link is back (the attach that catches up), without another scroll.
    private var earlierWaitsForLink = false

    /// Nothing waits for older history any more: the read on the wire stops (its requests are
    /// cancelled) and the page held ahead goes. The next ask reads again.
    func stopEarlier() {
        earlierTask?.cancel()
        earlierTask = nil
        // What a long turn's fill read stays; the read on the wire stops. A fill whose loading
        // row is on screen (`wanted`, a reader still open) starts again at once: the row asks only when its steps
        // change, so it would spin until scrolled away and back.
        for fill in longTurnFills.values {
            fill.task?.cancel()
            fill.task = nil
            if fill.wanted, readers > 0 { startFill(fill) }
        }
        earlierRetryTask?.cancel()
        earlierRetryTask = nil
        earlierFailures = 0
        earlierRetryAt = nil
        readingEarlier = nil
        earlierWanted = false
        heldEarlier = nil
        notKeptBefore = nil
        earlierWaitsForLink = false
    }

    /// An ask while the last failure's delay runs: the read starts when it ends (the chat's
    /// loading state stays on until then, so its scroll steps ask nothing more).
    private func retryEarlierLater(at instant: ContinuousClock.Instant) {
        guard earlierRetryTask == nil else { return }
        earlierRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(until: instant, clock: .continuous)
            guard !Task.isCancelled, let self else { return }
            self.earlierRetryTask = nil
            guard self.earlierWanted else { return }
            self.loadEarlierHistory()
        }
    }

    /// The chat scrolled near its oldest turn: the page before it. One read ahead already is
    /// shown at once; one on the wire shows when it lands. After each page the next is read
    /// ahead, decoded off the main actor and held, so a reader flinging up never waits for one.
    public func loadEarlierHistory() {
        if let hub {
            hub.loadEarlierHistory(sessionID: sessionID)
        } else {
            loadEarlierHistoryDirect()
        }
    }

    /// Records before the oldest prompt read, over the records from it to the newest (a record's
    /// seq counts up from the chat's first).
    public var earlierShare: Double? {
        guard let before = earlierBefore, before > 0, lastSeq > before else { return nil }
        return Double(before) / Double(lastSeq - before)
    }

    /// Fan-out calls from the hub bypass the generation fan-out to avoid recursion.
    fileprivate func loadEarlierHistoryPage() { loadEarlierHistoryDirect() }

    private func loadEarlierHistoryDirect() {

        if let held = heldEarlier {
            heldEarlier = nil
            if held.before == earlierBefore {
                showEarlier(held)
                return
            }
        }
        earlierWanted = true
        guard readingEarlier == nil else { return }
        if let at = earlierRetryAt, ContinuousClock.now < at, earlierBefore != nil {
            retryEarlierLater(at: at)
            return
        }
        guard let before = earlierBefore, beginEarlier(before) else {
            // Nothing to read now (the start is shown, or the link is down and the page is not
            // on this phone): the chat's loading state ends, so the next scroll up asks again.
            earlierWanted = false
            if earlierBefore != nil { earlierWaitsForLink = true }
            yieldEarlier([], hasEarlier: earlierBefore != nil)
            return
        }
    }

    /// Starts the read of the page before `before`: from the Mac (through the pages kept ahead)
    /// when the link is up; with the link down, from this phone alone (``readEarlierKept``).
    /// False when nothing can be read now.
    private func beginEarlier(_ before: Int) -> Bool {
        guard let hub else { return false }
        if hub.isReady {
            readEarlier(before, hub: hub)
            return true
        }
        guard notKeptBefore != before, let key = keptKey, hub.pageCache != nil || !kept.isEmpty else { return false }
        readEarlierKept(before, hub: hub, key: key)
        return true
    }

    private func readEarlier(_ before: Int, hub: AcpmuxHub) {
        readingEarlier = before
        let sessionID = sessionID
        let mapper = records
        let carry = earlierCarry
        earlierTask = Task { [weak self] in
            let ahead = self?.pagesAhead
            let page = await Self.fetchEarlier(before: before, carry: carry, mapper: mapper, read: { cursor in
                // Off this phone's disk when the page was kept ahead (`ChatPagePrefetcher`), else from the Mac.
                if let ahead { return try await ahead.page(before: cursor) }
                return try await Self.olderPage(hub, sessionID: sessionID, before: cursor, maxBytes: Self.olderBytes)
            }, turnStart: { cursor in
                if let ahead { return try await ahead.turnStart(before: cursor) }
                return try await Self.turnStart(before: cursor) { try await Self.userMessages(hub, sessionID: sessionID, before: $0) }
            })
            // Cancelled (`stopEarlier`): another read may be on the wire by now, and this one's
            // failure is not the chat's.
            guard !Task.isCancelled else { return }
            self?.landEarlier(page)
        }
    }

    /// A page that is not on this phone, asked for with the link down.
    private struct PageNotKept: Error {}

    /// The read of the page before `before` with the link down (the Mac asleep, a tunnel, a
    /// relaunch with no link): from what this phone holds of this chat, and nothing else. First
    /// the kept copy's records the reopened chat did not show (its first frame holds the newest
    /// only, `AgentTranscriptCache.firstScreen`), then the pages kept ahead on disk
    /// (``AgentChatPageCache``), read as they were kept when they are this session's. Verdict V2,
    /// 2026-12-13: with the link down a scroll up showed nothing, 3.2 MB of the chat on disk.
    private func readEarlierKept(_ before: Int, hub: AcpmuxHub, key: String) {
        readingEarlier = before
        let sessionID = sessionID
        let mapper = records
        let carry = earlierCarry
        let cache = hub.pageCache
        // The version the pages were kept under on this run; after a relaunch, the one on disk.
        let known = pagesAhead?.chat?.version
        let shapes = Self.pagesShapes
        earlierTask = Task { [weak self, wholeKept] in
            await wholeKept?.value
            let kept = self?.kept ?? [], keptEarlier = self?.keptEarlier ?? false
            var found = known
            if found == nil, let cache { found = await cache.keptVersion(key, sessionID: sessionID, shapes: shapes) }
            let version = found
            var page = await Self.fetchEarlier(before: before, carry: carry, mapper: mapper, read: { cursor in
                if let reply = Self.keptPage(kept, before: cursor, limit: Self.pageSize, earlier: keptEarlier) { return reply }
                guard let cache, let version, let onDisk = await cache.read(key, version: version, before: cursor) else {
                    throw PageNotKept()
                }
                return ChatPagePrefetcher.reply(onDisk)
            }, turnStart: { cursor in
                // What this phone holds: the kept copy, or the turn's prompt the pages kept ahead hold.
                if let start = Self.heldTurnStart(kept, before: cursor, more: keptEarlier) { return start }
                guard let cache, let version, let onDisk = await cache.read(key, version: version, before: cursor) else { return nil }
                return Self.heldTurnStart(onDisk.records, before: cursor, more: onDisk.hasMore)
            })
            page.notKept = page.failed
            guard !Task.isCancelled else { return }
            self?.landEarlier(page)
        }
    }

    /// The kept copy's records just before `cursor` as an older page (its newest `limit` of
    /// them), nil when it holds none there. `earlier`: the Mac holds records older than the copy's.
    static func keptPage(_ kept: [JSONValue], before cursor: Int, limit: Int, earlier: Bool) -> JSONValue? {
        guard let end = kept.lastIndex(where: { (firstSeq($0) ?? .infinity) < Double(cursor) }) else { return nil }
        let start = max(0, end + 1 - limit)
        return .object(["events": .array(Array(kept[start ... end])), "hasMore": .bool(start > 0 || earlier)])
    }

    /// Reads byte-capped pages before `before` until one holds a prompt or the log starts.
    /// Each read's records map to chat events off the main actor while the next read is on the
    /// wire, and only those the page shows: the records of the last read before its prompt are
    /// the turn above it, carried raw to the next page. `carry` (the last page's) maps at once,
    /// while the first read is on the wire, and goes in at the end.
    ///
    /// A read that holds no prompt is inside a turn longer than a page: `turnStart` gives that
    /// turn's prompt, and the page is the prompt with the records read so far
    /// (`AcpmuxSessionSource+TurnStart.swift`). Only when it finds none is the turn read back further.
    private static func fetchEarlier(before: Int, carry: [JSONValue], mapper: AcpmuxRecords,
                                     read: @MainActor (_ before: Int) async throws -> JSONValue,
                                     turnStart: @MainActor (_ before: Int) async throws -> TurnStart?) async -> AcpmuxEarlierPage {
        var page = AcpmuxEarlierPage(before: before)
        let carried = Task.detached(priority: .userInitiated) { carry.flatMap(mapper.map) }
        var cursor = before
        /// Each read's events on their way, newest read first.
        var reads: [Task<[AgentSessionEvent], Never>] = []
        // `turnStart` found no prompt before the turn: it is not asked again for the reads after.
        var startless = false
        do {
            while true {
                let reply = try await read(cursor)
                var events = reply["events"]?.arrayValue ?? []
                let hasMore = reply["hasMore"] == .bool(true)
                // hasMore means the server promises older records. An empty or
                // non-advancing page is a failed read, never the start of history:
                // dropping earlierBefore here permanently hides older turns.
                if hasMore {
                    guard let oldest = events.first.flatMap(firstSeq),
                          oldest.isFinite, oldest >= 0, oldest < Double(cursor) else {
                        page.failed = true
                        break
                    }
                }
                let more = !events.isEmpty && hasMore
                let prompt = more ? events.firstIndex(where: isPrompt) : nil
                if let prompt {
                    // The page starts at its oldest prompt; what is before it is the turn above.
                    page.carry = Array(events[..<prompt])
                    page.nextBefore = events.first.flatMap(firstSeq).map { Int($0) }
                    events = Array(events[prompt...])
                }
                // Inside a turn longer than a page: it shows from its prompt with the records read
                // so far, and the next page is the one before its prompt.
                var start: TurnStart?
                if prompt == nil, more, !startless, let oldest = events.first.flatMap(firstSeq) {
                    start = try await turnStart(Int(oldest))
                    startless = start == nil
                }
                // The turn's middle, between its prompt and the records read, is not read: the
                // turn says so (`turnMissing`), and its opened fold reads it (`loadMissingSteps`).
                var missing: AgentSessionEvent?
                if let start {
                    // A prompt that is the chat's first user message: the chat starts there.
                    page.nextBefore = start.earlier ? start.seq : nil
                    if let oldest = events.first.flatMap(firstSeq), Int(oldest) > start.seq + 1,
                       let turnID = start.prompt["msg"]?["turnId"]?.stringValue {
                        let steps = MissingSteps(after: start.seq, before: Int(oldest))
                        // The turn's newest records: this read's, then those the last page carried.
                        page.longTurns.append(AcpmuxLongTurn(turnID: turnID, prompt: start.prompt, tail: events + carry, missing: steps))
                        missing = .turnMissing(turnId: turnID, steps)
                    }
                    events = [start.prompt] + events
                }
                page.records += events.count
                let shown = events, marker = missing
                reads.append(Task.detached(priority: .userInitiated) { shown.flatMap(mapper.map) + (marker.map { [$0] } ?? []) })
                guard more, prompt == nil, start == nil, let oldest = events.first.flatMap(firstSeq) else { break }
                cursor = Int(oldest)
            }
        } catch {
            page.failed = true
        }
        guard !page.failed else {
            for read in reads { read.cancel() }
            carried.cancel()
            page.carry = []
            return page
        }
        for read in reads.reversed() { page.events += await read.value }
        page.events += await carried.value
        page.records += carry.count
        return page
    }

    /// One older page from the Mac: the records before `before`, at most `maxBytes`, as the chat
    /// shows them (its kinds, tool output cut, chunks joined). ``pagesShape`` names these bounds.
    static func olderPage(_ hub: AcpmuxHub, sessionID: String, before: Int, maxBytes: Int) async throws -> JSONValue {
        try await hub.request("_acpmux/events", .object(lean([
            "sessionId": .string(sessionID), "beforeSeq": .number(Double(before)),
            "limit": .number(Double(pageSize)), "maxBytes": .number(Double(maxBytes)),
            "toolOutputMaxBytes": .number(Double(toolOutputMaxBytes)), "kinds": kinds(hub),
            "joinChunks": .bool(true),
        ], hub)), timeout: pageTimeout)
    }

    // MARK: Older pages kept ahead (ChatPagePrefetcher)

    /// What a kept page holds besides its seqs: pages asked for another way are not these.
    /// `v2`: kept pages may hold a long turn's prompt alone, its middle not read
    /// (`keptTurnStart`), which a build before that would show as the whole turn, so its `v1`
    /// pages and these never mix.
    static func pagesShape(_ hub: AcpmuxHub) -> String {
        let kinds = (kinds(hub).arrayValue ?? []).compactMap(\.stringValue).joined(separator: ",")
        let lean = hub.capabilities.contains(leanCapability) ? "|lean" : ""
        return "v2|\(kinds)|tool\(toolOutputMaxBytes)|joined\(lean)"
    }

    /// Every shape this build asks pages in (with and without the elevation kinds, whole and
    /// lean): what a reader with no link, who cannot ask the Mac which it speaks, takes kept
    /// pages in. Lean pages draw the same chat, so either is shown.
    static var pagesShapes: [String] {
        [chatKinds, chatKindsWithElevation].flatMap { kinds in
            let base = "v2|\((kinds.arrayValue ?? []).compactMap(\.stringValue).joined(separator: ","))|tool\(toolOutputMaxBytes)|joined"
            return [base, base + "|lean"]
        }
    }

    /// An attach landed: on a Mac that says its log's stamp (`logStamp`, acpmux `Store::log_stamp`),
    /// the chat's older pages are read ahead to disk and its older reads look there first. A Mac
    /// from before the stamp sends none: nothing is kept or read from disk, as before.
    private func keepPagesAhead(_ result: JSONValue, reset: Bool) {
        guard let hub, let cache = hub.pageCache, let key = keptKey,
              let stamp = result["logStamp"]?.numberValue.map({ Int($0) }) else {
            pagesAhead?.forget()
            return
        }
        if pagesAhead == nil {
            let sessionID = sessionID
            pagesAhead = ChatPagePrefetcher(
                cache: cache, readerBytes: Self.olderBytes,
                request: { [weak hub] before, maxBytes in
                    guard let hub else { throw CancellationError() }
                    return try await Self.olderPage(hub, sessionID: sessionID, before: before, maxBytes: maxBytes)
                },
                userMessages: { [weak hub] before in
                    guard let hub else { throw CancellationError() }
                    return try await Self.userMessages(hub, sessionID: sessionID, before: before)
                },
                turnRequest: { [weak hub] after, before, maxBytes in
                    guard let hub else { throw CancellationError() }
                    return try await Self.turnPage(hub, sessionID: sessionID, after: after, before: before, maxBytes: maxBytes)
                },
                conditions: { [weak self] in self?.prefetchConditions ?? ChatPrefetchConditions() })
            if hasReaders { pagesAhead?.readerCame() }
        }
        let version = ChatPagesVersion(sessionID: sessionID, stamp: stamp, shape: Self.pagesShape(hub))
        pagesAhead?.attached(.init(key: key, version: version), anchor: earlierBefore, reset: reset)
    }

    /// What the read-ahead waits for, now: this chat's own state with the link's (`prefetchSignals`).
    private var prefetchConditions: ChatPrefetchConditions {
        var now = hub?.prefetchSignals?() ?? ChatPrefetchConditions()
        now.switchOn = DevSwitch.chatPagesAhead.current() != "off"
        now.ready = hub?.isReady == true && attached
        now.chatListRead = hub?.readingRest == true
        // A running turn's records share the channel a page would fill: no page while they come,
        // and only the smallest while the turn is quiet (a long tool call, the agent thinking).
        now.turnRunning = turnOpen
        now.streaming = now.turnRunning && lastLiveAt.map { ContinuousClock.now - $0 < ChatPrefetchConditions.quietAfter } ?? false
        if let device = hub?.prefetchDevice() {
            now.lowPower = device.lowPower
            now.lowData = device.lowData
        }
        return now
    }

    private func landEarlier(_ page: AcpmuxEarlierPage) {
        readingEarlier = nil
        earlierTask = nil
        if page.notKept {
            // Not a failed read: the page is not on this phone, and the link that has it is down.
            notKeptBefore = page.before
            if earlierWanted { earlierWaitsForLink = true }
        } else if page.failed {
            earlierFailures += 1
            earlierRetryAt = ContinuousClock.now + Self.retryDelay(afterFailures: earlierFailures)
            // The link went down under the read and stayed down past the hub's grace: the reader is
            // given the page when the link is back (the catch-up reads it), not on its next scroll.
            // Before, the spinner ended with nothing and the page above stayed missing (2026-12-19).
            if earlierWanted, hub?.isReady != true { earlierWaitsForLink = true }
        } else {
            earlierFailures = 0
            earlierRetryAt = nil
        }
        guard earlierBefore == page.before else {
            // The chat opened again since (a first attach, kept records restored): a reader
            // still waiting gets the page before what it shows now.
            if earlierWanted {
                earlierWanted = false
                loadEarlierHistory()
            }
            return
        }
        if earlierWanted {
            earlierWanted = false
            showEarlier(page)
        } else if !page.failed {
            heldEarlier = page
        }
    }

    /// Puts an older page in front of the chat as whole turns, and reads the next one ahead.
    private func showEarlier(_ page: AcpmuxEarlierPage) {
        guard !page.failed else {
            // Nothing applied: the next scroll up reads the same page again, once the failure's
            // delay has passed (`earlierRetryAt`).
            log.info("earlier \(self.sessionID, privacy: .public) before \(page.before, privacy: .public): failed \(self.earlierFailures, privacy: .public) in a row")
            yieldEarlier([], hasEarlier: earlierBefore != nil)
            return
        }
        earlierBefore = page.nextBefore
        earlierCarry = page.carry
        for long in page.longTurns { noteLongTurn(long) }
        let hasEarlier = earlierBefore != nil
        log.info("earlier \(self.sessionID, privacy: .public) before \(page.before, privacy: .public): \(page.records, privacy: .public) records, \(page.carry.count, privacy: .public) carried, more \(hasEarlier, privacy: .public)")
        // A new reader of this source gets the older turns first, then the rest, in order.
        flushOpenChunk()
        if !page.events.isEmpty { replay.prepend(page.events) }
        yieldEarlier(page.events, hasEarlier: hasEarlier)
        // One page ahead: read and decode while the reader scrolls toward it.
        if let next = earlierBefore, readingEarlier == nil { _ = beginEarlier(next) }
    }

    private func yieldEarlier(_ events: [AgentSessionEvent], hasEarlier: Bool) {
        flushOpenChunk()
        replay.append([.earlierHistory(hasEarlier)])
        for continuation in continuations.values { continuation.yield(.earlierPage(events, hasEarlier: hasEarlier)) }
    }

    // MARK: The chat's first page (Jump to top)

    /// The chat's first turns, read from the start of the log while older history is still on
    /// the Mac: `events` are whole turns, `cursor` the last record read, `carry` the records of
    /// the turn after them (from its prompt on), read but not shown.
    private struct FirstPage {
        var events: [AgentSessionEvent]
        var cursor: Int
        var carry: [JSONValue]
    }

    /// What one forward read returned: `records` whole turns (with `done`, every record up to
    /// `end`), `carry` the turn cut at the read's end.
    private struct ForwardRead: Sendable {
        var records: [JSONValue] = []
        var carry: [JSONValue] = []
        var cursor: Int
        var done = false
        var failed = false
    }

    /// The first page's byte cap: a screen or two of turns, read once per open.
    static let firstPageBytes = 96 * 1024

    private var firstPage: FirstPage?
    /// Where the reader who went to the first page has read down to (nil: no further than it).
    private var forwardFrom: (cursor: Int, carry: [JSONValue])?
    private var firstPageTask: Task<Void, Never>?
    private var forwardTask: Task<Void, Never>?

    /// The first page and the reads after it go (another attach, the kept copy dropped).
    private func dropFirstPage() {
        firstPageTask?.cancel()
        firstPageTask = nil
        forwardTask?.cancel()
        forwardTask = nil
        firstPage = nil
        forwardFrom = nil
    }

    /// Reads the chat's first page once, while older history is still on the Mac, so a jump to
    /// the top has it. One bounded read from the start of the log (`afterSeq`), at low priority;
    /// when it reaches the oldest record this phone holds, it is the rest of the history and
    /// goes in as an older page.
    public var readsFirstPage: Bool { true }

    public func loadFirstPage() {
        if let firstPage, let end = earlierBefore, firstPage.cursor < end - 1 {
            for continuation in continuations.values { continuation.yield(.firstPage(firstPage.events)) }
            return
        }
        // None kept, or the older pages read since reach into it: it is read against where they end now.
        firstPage = nil
        forwardFrom = nil
        if let running = firstPageTask {
            // Asked again while it is read (a jump to the top holds for it): awaited here, the read and its
            // mapping take this caller's priority instead of the open's low one.
            Task(priority: .userInitiated) { await running.value }
            return
        }
        guard let end = earlierBefore, let hub, hub.isReady else { return }
        let sessionID = sessionID
        let mapper = records
        let generation = generation
        let cache = hub.transcriptCache
        let firstKey = firstPageKey
        firstPageTask = Task(priority: .utility) { [weak self] in
            // This phone's own copy first (kept from an earlier open of the chat): the jump has it before the
            // Mac answers. The Mac's read below still runs, and replaces it when it differs.
            var keptSeqs: [Int] = []
            if let cache, let firstKey, let entry = await cache.load(firstKey), entry.sessionID == sessionID, !entry.earlier {
                let seqs = entry.records.compactMap { $0["seq"]?.numberValue.map { Int($0) } }
                if let last = seqs.last, last < end - 1 {
                    let records = entry.records
                    let events = await Task.detached(priority: .utility) { records.flatMap(mapper.map) }.value
                    if !Task.isCancelled, let self, self.generation == generation, self.earlierBefore == end, self.firstPage == nil,
                       !events.isEmpty {
                        keptSeqs = seqs
                        self.firstPage = FirstPage(events: events, cursor: last, carry: [])
                        log.info("first page \(sessionID, privacy: .public): \(records.count, privacy: .public) records from this phone")
                        for continuation in self.continuations.values { continuation.yield(.firstPage(events)) }
                    }
                }
            }
            let read = await Self.fetchForward(hub, sessionID: sessionID, after: 0, end: end, carry: [], bytes: Self.firstPageBytes)
            guard !Task.isCancelled, let self, self.generation == generation else { return }
            // The reader may have paged up meanwhile: what counts is where older history ends now.
            guard !read.failed, let before = self.earlierBefore else {
                self.firstPageTask = nil
                return
            }
            let joins = read.done || read.cursor >= before - 1
            let fresh = joins
                ? (read.records + read.carry).filter { (Self.firstSeq($0) ?? 0) < Double(before) } + self.earlierCarry
                : read.records
            if !joins, !keptSeqs.isEmpty, keptSeqs == fresh.compactMap({ $0["seq"]?.numberValue.map { Int($0) } }) {
                // The Mac's first page is the one this phone kept: nothing to map or show again.
                self.firstPageTask = nil
                if self.forwardFrom == nil, self.firstPage != nil { self.firstPage?.carry = read.carry; self.firstPage?.cursor = read.cursor }
                return
            }
            let events = await Task.detached(priority: .utility) { fresh.flatMap(mapper.map) }.value
            guard !Task.isCancelled, self.generation == generation else { return }
            self.firstPageTask = nil
            guard self.earlierBefore == before else {
                // Older pages went in while it was mapped: read again against where they end now.
                self.loadFirstPage()
                return
            }
            if joins {
                // The first page reaches the oldest turn held: it is the last older page.
                self.firstPage = nil
                self.stopEarlier()
                self.earlierBefore = nil
                self.earlierCarry = []
                self.flushOpenChunk()
                if !events.isEmpty { self.replay.prepend(events) }
                log.info("first page \(sessionID, privacy: .public): reaches the turns held, \(fresh.count, privacy: .public) records")
                self.yieldEarlier(events, hasEarlier: false)
                return
            }
            guard !events.isEmpty else { return }
            // A reader already on the kept copy's page reads on from it; the Mac's page is the next visit's.
            guard self.forwardFrom == nil else { return }
            self.firstPage = FirstPage(events: events, cursor: read.cursor, carry: read.carry)
            if let cache, let firstKey { cache.save(firstKey, sessionID: sessionID, earlier: false, records: fresh) }
            log.info("first page \(sessionID, privacy: .public): \(read.records.count, privacy: .public) records, through \(read.cursor, privacy: .public)")
            for continuation in self.continuations.values { continuation.yield(.firstPage(events)) }
        }
    }

    /// Where this phone keeps the chat's first page between opens (beside the chat's newest records).
    private var firstPageKey: String? { keptKey.map { $0 + "|first" } }

    /// The reader is on the first page and nears its end: the turns after it, read forward from
    /// the Mac up to the oldest turn this phone holds.
    public func loadAfterFirstPage() {
        guard forwardTask == nil else { return }
        guard let firstPage, let end = earlierBefore, let hub, hub.isReady else {
            // Nothing to read (older history reached the start, or the link is down).
            for continuation in continuations.values { continuation.yield(.forwardPage([], done: earlierBefore == nil, failed: earlierBefore != nil)) }
            return
        }
        let from = forwardFrom ?? (firstPage.cursor, firstPage.carry)
        let sessionID = sessionID
        let mapper = records
        let generation = generation
        forwardTask = Task { [weak self] in
            let read = await Self.fetchForward(hub, sessionID: sessionID, after: from.cursor, end: end, carry: from.carry, bytes: Self.olderBytes)
            guard !Task.isCancelled, let self, self.generation == generation else { return }
            guard !read.failed, let before = self.earlierBefore else {
                self.forwardTask = nil
                for continuation in self.continuations.values {
                    continuation.yield(.forwardPage([], done: self.earlierBefore == nil, failed: self.earlierBefore != nil))
                }
                return
            }
            let done = read.done || read.cursor >= before - 1
            let held = self.earlierCarry
            let shown = (done ? read.records + read.carry : read.records).filter { (Self.firstSeq($0) ?? 0) < Double(before) } + (done ? held : [])
            let events = await Task.detached(priority: .userInitiated) { shown.flatMap(mapper.map) }.value
            guard !Task.isCancelled, self.generation == generation else { return }
            self.forwardTask = nil
            self.forwardFrom = done ? nil : (read.cursor, read.carry)
            log.info("forward \(sessionID, privacy: .public) after \(from.cursor, privacy: .public): \(shown.count, privacy: .public) records, done \(done, privacy: .public)")
            for continuation in self.continuations.values { continuation.yield(.forwardPage(events, done: done, failed: false)) }
        }
    }

    /// The reader left the first page before the turns after it met the ones held: the next
    /// visit reads on from the first page again.
    public func leaveFirstPage() {
        forwardTask?.cancel()
        forwardTask = nil
        forwardFrom = nil
    }

    /// Reads forward from `after` in byte-capped pages until whole turns are in hand: the
    /// records up to the last prompt read are `records`, those from it on `carry`. A read that
    /// reaches `end` (the oldest record held) or the end of the log is `done`.
    private static func fetchForward(_ hub: AcpmuxHub, sessionID: String, after: Int, end: Int,
                                     carry: [JSONValue], bytes: Int) async -> ForwardRead {
        var read = ForwardRead(cursor: after)
        var all = carry
        do {
            while true {
                let reply = try await hub.request("_acpmux/events", .object([
                    "sessionId": .string(sessionID), "afterSeq": .number(Double(read.cursor)),
                    "limit": .number(Double(pageSize)), "maxBytes": .number(Double(bytes)),
                    "toolOutputMaxBytes": .number(Double(toolOutputMaxBytes)), "kinds": kinds(hub),
                    "joinChunks": .bool(true),
                ]), timeout: pageTimeout)
                let events = reply["events"]?.arrayValue ?? []
                let from = read.cursor
                for record in events {
                    guard let number = record["seq"]?.numberValue else { continue }
                    let seq = Int(number)
                    if seq >= end || Int(firstSeq(record) ?? number) >= end {
                        read.done = true
                        break
                    }
                    guard seq > read.cursor else { continue }
                    all.append(record)
                    read.cursor = seq
                }
                if events.isEmpty || reply["hasMore"] != .bool(true) { read.done = true }
                if read.done { break }
                // A page that moves nothing on while promising more would be read forever.
                guard read.cursor > from else {
                    read.failed = true
                    break
                }
                if let last = all.lastIndex(where: isPrompt), last > 0 {
                    read.carry = Array(all[last...])
                    all = Array(all[..<last])
                    break
                }
            }
        } catch {
            read.failed = true
        }
        read.records = all
        return read
    }

    func receive(record: JSONValue) {
        guard attached else {
            // Only while an attach runs: its pages may end before them. With no attach
            // running, the next one reads from `lastSeq` to the log's end, these included.
            if attaching { held.append(record) }
            return
        }
        lastLiveAt = ContinuousClock.now
        // Another client or the Mac's automatic fallback can change this chat too.
        // Our own pending request already refreshes the binding on completion.
        if record["kind"] == .string("route_changed"), accountSwitch == nil {
            refreshAccounts()
        }
        if let kind = record["kind"]?.stringValue, let step = TabLaunchTrace.step(ofRecord: kind) {
            TabLaunchTrace.shared.mark(sessionID, step)
        }
        // History that arrived after a move rewrote the log under the pages kept (acpmux
        // `adopt_history`): they are deleted, so none is shown again with or without a link.
        // Older pages are read from the Mac until the next attach says the log's new stamp.
        if record["kind"]?.stringValue == "host_notice", record["msg"]?["source"]?.stringValue == "move" {
            pagesAhead?.drop()
        }
        apply(record: record)
        // A turn's start and end are where the kept transcript is saved (not every streamed chunk).
        if let kind = record["kind"]?.stringValue, kind == "user_message" || kind == "turn_result" { saveKept() }
    }

    /// A record in order: one already applied (its seq at most `lastSeq`) is skipped.
    private func apply(record: JSONValue) {
        let seq = Int(record["seq"]?.numberValue ?? 0)
        guard seq == 0 || seq > lastSeq else { return }
        if seq > 0 {
            lastSeq = seq
            keep(record)
        }
        journal.record(record)
        let mapped = records.map(record)
        if !shown.isEmpty, let promptID = mapped.lazy.compactMap(Self.promptID(of:)).first, let gone = unshow(promptID, replaced: true) {
            swapShown(gone, for: mapped)
            return
        }
        // A prompt that is not the person's (a background command's end, another agent's message)
        // goes with what it is, as one change: drawn first as a prompt, acpmux's notice rose from
        // the composer as the person's own bubble for 50 to 400 ms before its line replaced it
        // (#75737, on an ios-live pair).
        if mapped.contains(where: Self.recastsPrompt) {
            emitTogether(mapped)
            return
        }
        for event in mapped {
            switch event {
            case .update(.sessionInfo) where keepsName:
                continue
            case .permissionRequest, .question:
                if applyingKept { continue }
                emitPermission(event)
            default:
                emit(event)
            }
        }
    }

    private var seenPermissions: Set<String> = []
    /// Asks shown from an attach reply's pending list whose own record has not come yet.
    private var listedPermissions: Set<String> = []

    /// `listedOnly`: from the attach reply's pending list, not a record.
    private func emitPermission(_ event: AgentSessionEvent, listedOnly: Bool = false) {
        let id: String
        switch event {
        case .permissionRequest(let request): id = request.id
        case .question(let question):
            id = question.id
            questions[question.id] = question
        default: return
        }
        if seenPermissions.insert(id).inserted {
            if listedOnly { listedPermissions.insert(id) }
        } else if listedOnly || listedPermissions.remove(id) == nil {
            return
        }
        emit(event)
    }

    /// Events of the attach reply, sent as one `.batch` by `endHistory()` (no
    /// suspension point between the two, so nothing else lands in between).
    private var history: [AgentSessionEvent]?

    private func beginHistory() {
        history = []
    }

    private func endHistory() {
        guard let events = history else { return }
        history = nil
        guard !events.isEmpty else { return }
        for event in events { record(replay: event) }
        for continuation in continuations.values { continuation.yield(.batch(events)) }
    }

    private func emitLocal(_ event: AgentSessionEvent) {
        if let hub { hub.emitLocal(event, sessionID: sessionID) }
        else { emit(event) }
    }

    fileprivate func receiveLocal(_ event: AgentSessionEvent) { emit(event) }

    /// The mode the chat shows: the attach's state, or the last row that moved it.
    private var shownModeID: String?

    /// The mode the chat's row says it runs in (``AcpmuxHub/rowModeID(_:)``): the chat moves to it
    /// when it shows another, so a pick the Mac applied, from here or from the Mac, shows as it is.
    fileprivate func follow(modeID: String) {
        guard modeID != shownModeID else { return }
        emit(.update(.currentMode(modeID)))
    }

    /// The record's prompt draws as something other than the person's message.
    nonisolated static func recastsPrompt(_ event: AgentSessionEvent) -> Bool {
        switch event {
        case .promptFrom, .backgroundEnd: true
        default: false
        }
    }

    /// One record's events, which each reader applies as one change (`.together`). The replay
    /// keeps them one by one, as `emit` does.
    private func emitTogether(_ events: [AgentSessionEvent]) {
        if history != nil {
            history?.append(contentsOf: events)
            return
        }
        for event in events { record(replay: event) }
        for continuation in continuations.values { continuation.yield(.together(events)) }
    }

    private func emit(_ event: AgentSessionEvent) {
        switch event {
        case .modesAvailable(_, let current): shownModeID = current
        case .update(.currentMode(let mode)): shownModeID = mode
        default: break
        }
        switch event {
        case .accountsAvailable(let choices):
            accountChoices = choices
        case .clientError, .promptNotSent, .historyLoading, .loadFailed, .continuedInFork:
            // Not history: a later reader learns the load state from `events()` itself.
            break
        default:
            if history != nil {
                history?.append(event)
                return
            }
            record(replay: event)
        }
        for continuation in continuations.values { continuation.yield(event) }
    }

    /// Keeps `event` for a later reader while bounding the replay. Consecutive
    /// streamed chunks are joined so the cache grows with messages, not tokens.
    private func record(replay event: AgentSessionEvent) {
        guard !replay.requiresResync else { return }
        let textBytes: Int
        switch event {
        case .update(.agentMessageChunk(let text, _)), .update(.agentThoughtChunk(let text)):
            textBytes = text.utf8.count
        default:
            textBytes = 0
        }
        // Coalescing must not hide an indefinitely growing reply from the event
        // budget. Bound each joined chunk to the same byte budget as an open.
        guard textBytes <= Self.openBytes else {
            replay.invalidate()
            openChunk = nil
            openChunkText = ""
            openChunkBytes = 0
            return
        }
        if textBytes > Self.openBytes - openChunkBytes { flushOpenChunk() }
        guard !replay.requiresResync else { return }
        switch (openChunk, event) {
        case (.message(let id)?, .update(.agentMessageChunk(let text, let nextID))) where id == nextID:
            openChunkText += text
            openChunkBytes += textBytes
        case (.thought?, .update(.agentThoughtChunk(let text))):
            openChunkText += text
            openChunkBytes += textBytes
        default:
            flushOpenChunk()
            guard !replay.requiresResync else { return }
            switch event {
            case .update(.agentMessageChunk(let text, let id)):
                openChunk = .message(id)
                openChunkText = text
                openChunkBytes = textBytes
            case .update(.agentThoughtChunk(let text)):
                openChunk = .thought
                openChunkText = text
                openChunkBytes = textBytes
            default:
                replay.append([event])
            }
        }
    }

    private enum OpenChunk { case message(String?), thought }
    private var openChunk: OpenChunk?
    private var openChunkText = ""
    private var openChunkBytes = 0

    private func flushOpenChunk() {
        guard let chunk = openChunk else { return }
        switch chunk {
        case .message(let id): replay.append([.update(.agentMessageChunk(text: openChunkText, messageId: id))])
        case .thought: replay.append([.update(.agentThoughtChunk(text: openChunkText))])
        }
        openChunk = nil
        openChunkText = ""
        openChunkBytes = 0
    }

    /// How many events the source keeps for a later reader (tests).
    var replayCount: Int { replay.events.count + (openChunk == nil ? 0 : 1) }
    /// An older read is on the wire or waits for its retry (tests).
    var isReadingEarlier: Bool { readingEarlier != nil || earlierRetryTask != nil }
}

// MARK: - Older history pages (AcpmuxSessionSource.loadEarlierHistory)

/// An older page: the records from the oldest prompt read on, as chat events, and where the
/// page before it starts. `before` is the `earlierBefore` it was read from: it shows only while
/// that is still the chat's.
struct AcpmuxEarlierPage: Sendable {
    var before: Int
    var events: [AgentSessionEvent] = []
    /// The records read past the page's prompt (the turn above it): the next page's start.
    var carry: [JSONValue] = []
    /// Where the page before this one is read from (nil: this page reaches the chat's start).
    var nextBefore: Int?
    var records = 0
    /// A read failed: nothing shows, and the next ask reads the same page again.
    var failed = false
    /// It failed because the link is down and the page is not on this phone.
    var notKept = false
    /// Its turns longer than a page, shown without their middle.
    var longTurns: [AcpmuxLongTurn] = []
}
