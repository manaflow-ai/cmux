import CmuxAgentQuestion
import CmuxConversationCore
import CmuxMobileArtifacts
import CmuxMobileModel
import Foundation
import Observation
#if canImport(UIKit)
import UIKit
#endif

/// Owns the Chief `ConversationStore` for the app's lifetime (the list row
/// and the open conversation share it) and mirrors what the list shows:
/// last message, unread count, typing.
@MainActor
@Observable
public final class ChiefSession {
    /// The Mac Chief: the Mac's Chief owner over the link (``ChiefDaemonBackend``),
    /// which `LiveCoordinator` swaps in and out as the Mac link changes.
    public static let shared = ChiefSession(backend: defaultBackend(), transcripts: ChiefSession.transcripts, unsent: ChiefSession.unsent)

    /// The Cloud Chief: the main conversation of the user's Cloud Chief
    /// (``ChiefCloudBackend``), set by ``ChiefSources`` after sign-in. Home
    /// shows it first when it answers; offline until then.
    public static let cloud = ChiefSession(
        backend: ChiefOfflineBackend(reason: ChiefSources.signedOutReason),
        transcripts: ChiefSession.transcripts, unsent: ChiefSession.unsent
    )

    /// Chief before a Mac link: offline (``ChiefOfflineBackend``). DEBUG
    /// builds use the package's conversation simulator
    /// (`services/conversation-sim`) when `CMUX_MOBILE_CHIEF_SIM` names its WebSocket
    /// (`ws://127.0.0.1:4870/ws?conversation=direct`), so Chief can be
    /// compared with the package's own lab host on the same data
    /// (verify/imsg-parity.md), and the scripted mock only with mock content on.
    static func defaultBackend() -> any ConversationBackend {
        #if DEBUG
        if let raw = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHIEF_SIM"], let url = URL(string: raw) {
            return ConversationSimBackend(endpoint: url)
        }
        // The conversation bench's Chief (`CMUX_MOBILE_CHIEF_BENCH`, verify/chief-bench.md).
        if let bench = ChiefBenchConfig.fromEnvironment {
            if bench.fresh { removeKeptHistoryForBench() }
            return ChiefBenchBackend(config: bench)
        }
        #endif
        return fallbackBackend(mockContentEnabled: DeveloperOptions.mockContentEnabled)
    }

    #if DEBUG
    /// A bench run that asks for a first open starts with no kept history on disk. Runs before
    /// ``transcripts`` opens its database (the first read does, on its queue).
    private static func removeKeptHistoryForBench() {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        try? FileManager.default.removeItem(at: base.appending(path: "cmux-mobile-chief-history", directoryHint: .isDirectory))
    }
    #endif

    /// The backend with no Mac link: the mock only with mock content on (DEBUG).
    public static func fallbackBackend(mockContentEnabled: Bool) -> any ConversationBackend {
        #if DEBUG
        if mockContentEnabled { return ChiefMockBackend() }
        #endif
        return ChiefOfflineBackend()
    }

    public private(set) var store: ConversationStore
    /// The newest message and the unread count, as the views around the conversation show them
    /// (the Chief tab's root and its New Message list, another Chief's row). They follow the
    /// store at once while this Chief's conversation is off screen, and a moment later while it
    /// is on screen (``publishListSoon()``).
    public private(set) var lastMessage: ConversationMessage?
    public private(set) var unreadCount = 0
    public private(set) var isTyping = false
    public private(set) var isConnected = false
    /// Why Chief is not reachable (no Mac, Chief not started there), set by
    /// whoever swaps the backend; nil when there is nothing to explain.
    /// Setting it ends a Try Again in flight (the try came back).
    public var status: String? {
        didSet { isReconnecting = false }
    }
    /// The unavailable bar's title when it is not Chief that is missing (a
    /// conversation kept from a dropped link); nil: "Chief isn't available".
    public var unavailableTitle: String?
    /// Tries the Mac's Chief again (set by the link's coordinator); nil
    /// where there is nothing to try (no link).
    @ObservationIgnored public var reconnect: (@MainActor () -> Void)?
    /// A Try Again is in flight: the bar shows progress until ``status`` is
    /// set again or Chief connects.
    public private(set) var isReconnecting = false
    /// The backend the store runs on.
    public private(set) var backend: any ConversationBackend
    /// The backend's log of failed turns, asked for once per backend. `refresh()` runs for every
    /// store event and asked each time with a cast to a protocol most backends do not adopt. The
    /// Swift runtime answers such a cast from a cache of misses that it drops whenever a library
    /// loads, and then searches every conformance in the app again: one frame of a fling took
    /// 21.1 ms with 8 of its 9 kept samples in that search (iOS 27.2 simulator, 2026-12-12).
    @ObservationIgnored private var failureSource: (of: ObjectIdentifier, source: (any ChiefFailureSource)?)?
    /// How many times a backend was asked whether it keeps failed turns (tests).
    @ObservationIgnored private(set) var failureSourceLookups = 0
    /// Who is in the conversation; the Cloud Chief's ids come with its backend.
    public private(set) var identity: ChiefIdentity
    /// The brain's engine controls, when the backend is the Mac's Chief.
    public private(set) var control: ChiefControl?
    /// The Mac Chief runs on, for the settings page.
    public var macName: String?
    /// Reads a file a Chief message links to from Chief's Mac (the link's `file`
    /// service, inside the folders that Mac shares); nil without a Mac link.
    @ObservationIgnored public var fileSource: (any ArtifactSource)?
    public let preferences: ChiefPreferences
    /// Chief's avatar text (``ChiefIdentity/avatar``): the Mac's, once its
    /// `chief.engine.get` reply carries one, else "C".
    public private(set) var avatar: String
    /// The Mac Chief's newest engine report (``ChiefControl/engine()``),
    /// else the last one this phone read from that Mac (kept per Mac in
    /// ``ChiefPreferences``), so the settings page always shows a model.
    public private(set) var engineReport: ChiefEngineReport?
    /// Whether ``engineReport`` came from this connection (false: the copy
    /// kept from an earlier one, shown while the Mac's Chief can't answer).
    public private(set) var engineReportIsCurrent = false
    /// The AI services what the person sends this Chief goes to, from ``engineReport``
    /// (``ChiefAIConsent`` names them before a send): unknown until the phone has read the
    /// Mac's engine once.
    public var aiProviders: ChiefAIProviders {
        if engineReport == nil, backend is ReviewDemoChiefBackend { return ChiefAIProviders(ReviewDemoChiefBackend.engineReport) }
        #if DEBUG
        // The mock Chief has no Mac to read: it reports the engine a launch picks.
        if engineReport == nil, backend is ChiefMockBackend { return ChiefAIProviders(ChiefMockBackend.engineReport) }
        #endif
        return ChiefAIProviders(engineReport)
    }
    /// Why the newest engine read failed (or came back without models); nil
    /// once a read listed them.
    public private(set) var engineProblem: ChiefEngineProblem?
    /// The Mac Chief runs on (its link device id): the key of the kept engine report.
    public var macID: String? {
        didSet {
            guard macID != oldValue else { return }
            // Only while no Chief is attached: the coordinator names the next
            // Mac before that Mac's backend replaces the current one, and until
            // then what shows is still the current Chief's.
            if backend is ChiefOfflineBackend, store.hasLoadedNewest,
               Self.target(of: backend, macID: macID, previous: chiefTarget) != chiefTarget {
                // Rows the store kept as it went offline in place are the last Mac's Chief's:
                // they go with a store of this Mac's (what the phone keeps for it shows).
                replaceOfflineStore()
            } else if backend is ChiefOfflineBackend {
                let previous = chiefTarget
                chiefTarget = Self.target(of: backend, macID: macID, previous: chiefTarget)
                store.useTranscriptCache(transcripts, key: transcriptKey)
                // The outbox keeps and reads this Chief's messages on disk from now on. A launch
                // without the Mac learns its Chief here and nowhere else: what was kept for it
                // shows at once, waiting. (Rows of another Chief on screen stay that Chief's:
                // the next backend's store sorts them out, ``use(_:identity:)``.)
                attachOutbox()
                let showsUnsent = store.messages.contains { $0.seq == nil && $0.clientMessageID != nil && !$0.isScheduled }
                if previous == nil || !showsUnsent { restoreUnsent() }
            }
            offerNotified()
            guard !engineReportIsCurrent else { return }
            engineReport = macID.flatMap { preferences.engineReport(macID: $0) }
        }
    }
    /// Chief's messages this phone got only as notifications, by Mac (``showNotified(_:)``).
    @ObservationIgnored var notifiedMessages: [String: [ConversationMessage]] = [:]
    /// Waits between engine reads after a failure (``watchEngine()``).
    let clock: any Clock<Duration>
    /// Chief's questions in the conversation, in message order.
    public private(set) var questions: [AgentQuestion] = []
    /// Each answer's progress, by question id (``ChiefAnswerFlow``).
    public private(set) var answers: [String: ChiefAnswerFlow] = [:]
    /// The signer for answers (this phone's approval key), asked
    /// at answer time: the link's pairing may change while Chief is open.
    public var answerSigner: (@MainActor () -> (any ChiefAnswerSigning)?)?
    /// The newest message the user has seen with the conversation open.
    private var seenMessageID: String?
    /// The Chief this session shows: `mac:<id>` for a Mac's Chief (its
    /// link, or its cloud copy while the Mac is away), `cloud:<conversation>`
    /// for a Cloud Chief. Nil before either is known.
    public private(set) var chiefTarget: String?
    /// Newest message seq already seen; newer ones from Chief alert.
    private var alertedSeq: Int?
    /// Each message alerted as new (tests).
    @ObservationIgnored var onAlert: (@MainActor (ConversationMessage) -> Void)?

    public init(backend: any ConversationBackend, identity: ChiefIdentity = .standard,
                preferences: ChiefPreferences = ChiefPreferences(),
                transcripts: ConversationTranscriptCache? = nil, transcriptKey: String? = nil,
                unsent: UnsentStore? = nil, keptBytes: ChiefAttachmentBytes = .shared,
                clock: any Clock<Duration> = ContinuousClock(), notifications: NotificationCenter = .default) {
        self.transcripts = transcripts
        self.unsent = unsent
        self.keptBytes = keptBytes
        fixedTranscriptKey = transcriptKey
        self.identity = identity
        self.clock = clock
        avatar = identity.avatar
        self.preferences = preferences
        self.backend = backend
        chiefTarget = Self.target(of: backend, macID: nil, previous: nil)
        store = ConversationStore(backend: backend)
        control = (backend as? ChiefDaemonBackend)?.control
        // `self.`: the `transcriptKey` parameter is only the fixed key; the property falls back
        // to the Chief target (a Chief made on its backend, such as the mock at launch).
        showKeptPictures()
        store.useTranscriptCache(transcripts, key: self.transcriptKey)
        ChiefAlerts.shared.install()
        outbox = ChiefSendOutbox.make { [weak self] in self?.waitingText ?? ChiefSession.waitingForYourMac }
        attachOutbox()
        attach()
        #if canImport(UIKit)
        // Back in the foreground: Chief may have recovered while the app
        // was away (its model server came back); read it again.
        foregroundObserver = notifications.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.loadEngine() }
        }
        // Leaving the foreground: what shows now is what the phone shows when it comes back.
        backgroundObserver = notifications.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.store.saveTranscript()
                self?.keepSeen()
            }
        }
        // No longer the active app (the app switcher, a call, the lock button), or ending: what
        // was seen in the open conversation is written down, since nothing writes it while the
        // conversation stays open (``keepSeen()``). Swiping the app away passes through here.
        seenObservers = [UIApplication.willResignActiveNotification, UIApplication.willTerminateNotification].map { name in
            notifications.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.keepSeen() }
            }
        }
        #endif
    }

    @ObservationIgnored private var foregroundObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var backgroundObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var seenObservers: [any NSObjectProtocol] = []
    #if DEBUG
    /// The `chief-relink` demo's foreground observer (ChiefRelinkDemo.swift).
    @ObservationIgnored var relinkDemoObserver: (any NSObjectProtocol)?
    #endif

    /// The bench Chief drives itself in this launch (`CMUX_MOBILE_CHIEF_BENCH=...,pressure=2`):
    /// it stays this session's Chief and the Chief tab's conversation, on a signed-in phone too.
    /// DEBUG only; never true in a Production build.
    public var holdsBenchPressure: Bool {
        #if DEBUG
        (backend as? ChiefBenchBackend)?.config.hasPressure == true
        #else
        false
        #endif
    }

    /// The kept transcript's key: the Chief this session shows. DEBUG's mock Chief (no Mac,
    /// no Cloud) keeps its own, so simulator runs show the same behavior.
    private var transcriptKey: String? {
        if let fixedTranscriptKey { return fixedTranscriptKey }
        if let chiefTarget { return chiefTarget }
        #if DEBUG
        if backend is ChiefMockBackend { return "mock" }
        if backend is ChiefBenchBackend { return "bench" }
        #endif
        return nil
    }

    /// Every Chief conversation's history, kept on this phone in SQLite per account (CMUX-24): a
    /// store built again after the app comes back, or on a relaunch, shows the newest messages at
    /// once, and with no network the reader scrolls the whole synced history.
    public static let transcripts = ConversationTranscriptCache.inApplicationSupport(
        "cmux-mobile-chief-history", replacing: ["cmux-mobile-chief-transcripts"])
    private let transcripts: ConversationTranscriptCache?
    /// Every Chief's unsent messages and their media, kept on this phone per account until the
    /// Chief takes them (``ChiefSendOutbox``, ``UnsentStore``): 50 messages and 200 MB of media
    /// for each Chief, emptied at sign-out.
    public static let unsent = UnsentStore.inApplicationSupport("cmux-mobile-chief-unsent")
    private let unsent: UnsentStore?
    /// The kept transcript's key when the session names it (a conversation of a Mac's Home list,
    /// which is not that Mac's Chief): nil keys it by ``chiefTarget``.
    private let fixedTranscriptKey: String?

    /// The pictures this phone keeps (``ChiefAttachmentBytes``).
    private let keptBytes: ChiefAttachmentBytes

    /// The store draws a kept message with the pictures kept on this phone for this account and
    /// Mac, with no link: before, a relaunch without the Mac showed a grey placeholder for a
    /// picture whose bytes were on disk, until the Mac's page came (real pair, 2026-12-13).
    private func showKeptPictures() {
        store.keptAttachmentData = { [weak self] attachment in
            // A video's own bytes are never kept; its poster is the page's to bring.
            guard let self, attachment.id.hasPrefix("att:"), attachment.video == nil,
                  let scope = ChiefAttachmentBytes.scope(accountID: self.transcripts?.account, macID: self.macID) else { return nil }
            return self.keptBytes.data(String(attachment.id.dropFirst(4)), scope: scope)
        }
    }

    /// Sign-out: every kept Chief conversation leaves this phone, and this session's store stops
    /// showing and keeping them (a store made by sign-out's own backend swap showed them already).
    public func discardTranscripts() {
        store.discardKeptTranscript()
        transcripts?.removeAll()
        notifiedMessages = [:]
        unsent?.removeAll()
        ChiefAttachmentBytes.shared.removeAll()
        keptBytes.removeAll()
        // Rows a store kept as it went offline in place go too.
        replaceOfflineStore()
    }

    /// Swaps the backend (offline to `ChiefDaemonBackend` once a Mac link is
    /// up, or to ``ChiefCloudBackend`` with the Cloud Chief's `identity`).
    public func use(_ backend: any ConversationBackend, identity: ChiefIdentity? = nil) {
        use(backend, identity: identity, keepsStore: true)
    }

    /// The store's rows were read for a Chief or an account that no longer shows (another Mac
    /// named, another account, sign-out) while Chief is offline: a store of its own over the same
    /// offline backend, which holds no state, shows only what is kept for the one that shows now.
    private func replaceOfflineStore() {
        guard backend is ChiefOfflineBackend, store.hasLoadedNewest else { return }
        use(backend, identity: nil, keepsStore: false)
    }

    /// ``use(_:identity:)``. `keepsStore`: false makes a new store even for the same Chief.
    private func use(_ backend: any ConversationBackend, identity: ChiefIdentity?, keepsStore: Bool) {
        // A bench Chief under pressure is this launch's Chief: a Mac link coming up or going
        // away does not replace it (verify/chief-bench.md, "By hand on a phone").
        guard !holdsBenchPressure else { return }
        // The old store's attempts in flight go with its link: the outbox holds them as waiting.
        outbox?.linkChanged(up: false)
        // Sends the old store never confirmed (still sending, waiting for the link, or Not
        // Delivered). The same Chief on a new link keeps them as rows, under their client ids, and
        // the outbox sends what waits once this link is up (the Mac's op ledger answers a copy it
        // has with that copy, so nothing posts twice). Another Chief (or no outbox): their text goes
        // back into Chief's composer, which the user sends again (``keepUnsent(_:)``). Only text
        // there: a photo the store never confirmed is not kept.
        // An offline store (the link coming back) knows no sender: mine are the last link's.
        if let me = store.meID { unsentSenderID = me }
        let me = store.meID ?? unsentSenderID
        let unsentRows = store.messages.filter { message in
            message.senderID == me && message.seq == nil && !message.isScheduled
                && (message.delivery == .sending || message.delivery?.isFailed == true || message.delivery?.isWaiting == true)
        }
        let nextTarget = Self.target(of: backend, macID: macID, previous: chiefTarget)
        // The same Chief on a new backend (its link back after the app was away, Try Again, a
        // kept conversation going live): the store stays and only its backend changes
        // (``ConversationStore/rebind(to:)``), so the screen drawing it keeps its place, its
        // composer and its keyboard. Before, a new store rebuilt the screen at the bottom with the
        // keyboard down (Aziz, 2026-12-18). Another Chief gets a store of its own.
        // The store's rows are this account's (``storeAccount``): another account's never stay.
        // The same Chief: the same target, or the conversation the store shows (a Mac Home
        // conversation's session has no target of its own; its new link's channel names it).
        // A backend that names another conversation than the one shown (the Mac's Chief made a
        // new one) never takes the shown one's store.
        let nextConversation = Self.conversation(of: backend)
        let sameConversation = nextConversation != nil && nextConversation == store.info?.id
        let otherConversation = nextConversation != nil && store.info?.id != nil && nextConversation != store.info?.id
        let rebinds = keepsStore && !otherConversation && ((nextTarget != nil && nextTarget == chiefTarget) || sameConversation)
            && (identity == nil || identity == self.identity) && storeAccount == boundAccount
        let carried = outbox != nil && nextTarget != nil && nextTarget == chiefTarget ? unsentRows : []
        if rebinds {
            // Unsent rows and sends waiting for the connection stay in the store, which sends them
            // on the new backend (the outbox, or ``ConversationStore/sendWhenConnected(_:)``).
        } else if carried.isEmpty {
            // Another Chief's store is next: what is kept on disk stays there for this Chief and
            // shows again with it; only what is not goes back to the composer.
            let loose = outbox?.release(unsentRows) ?? unsentRows
            keepUnsent(loose.map(\.text))
            outbox?.forget(loose)
        }
        if !rebinds {
            keepUnsent(awaitingSender.map(\.text))
            awaitingSender = []
        }
        store.sendOutbox = nil
        // What the old store shows now is what a later store shows first.
        store.saveTranscript()
        keepSeen()
        if !rebinds { store.stop() }
        if let identity, identity != self.identity {
            self.identity = identity
            avatar = identity.avatar
        }
        live = nil
        if hasLiveRun { hasLiveRun = false }
        answeredLiveStep = nil
        // The old store goes with its typing dots.
        holdsLiveTyping = false
        liveTypingLingers = false
        self.backend = backend
        failureSource = nil
        // A conversation already on screen when its link comes up is shown to the new backend too.
        (backend as? ChiefDaemonBackend)?.setOnScreen(isVisible)
        // A recording Chief names on a line of its own plays as a video bubble, read from this Mac (ChiefLocalVideo).
        if let daemon = backend as? ChiefDaemonBackend, let files = fileSource as? LinkFileArtifactSource {
            daemon.useMovies(.over(files))
        }
        if rebinds {
            store.rebind(to: backend)
        } else {
            store = ConversationStore(backend: backend)
            storeAccount = boundAccount
        }
        showKeptPictures()
        attachOutbox()
        control = (backend as? ChiefDaemonBackend)?.control
        // The kept report stays on screen until this connection reads one.
        engineReport = macID.flatMap { preferences.engineReport(macID: $0) }
        engineReportIsCurrent = false
        engineProblem = nil
        lastTurnFailure = nil
        lastTurnFailureID = nil
        updateFailedTurnToRetry()
        alertedSeq = nil
        questions = []
        answers = [:]
        chiefTarget = Self.target(of: backend, macID: macID, previous: chiefTarget)
        // The Chief's newest messages as this phone last saw them show at once (an offline
        // backend keeps the Chief that was open), until this backend reads the newest page. A
        // store kept for the same Chief shows its own rows already.
        if !rebinds { store.useTranscriptCache(transcripts, key: transcriptKey) }
        if !carried.isEmpty { outbox?.carry(carried, to: store) }
        attachOutbox()
        restoreUnsent()
        attach(observingStore: !rebinds)
        syncHistory()
        offerNotified()
    }

    /// Reads this Chief's whole history into the phone (``ChiefHistorySync``), while signed in
    /// and talking to the Mac's Chief or a Cloud Chief: offline and DEBUG mock backends have no
    /// history of their own, and a Mac-away replica holds only the newest messages.
    /// `fresh`: asks the Mac for its newest page (``ChiefDaemonBackend/historyForKeeping(beforeSeq:limit:fresh:)``).
    public func syncHistory(fresh: Bool = false) {
        guard let historySync, let transcripts, let key = chiefTarget else { return }
        let backend = backend
        let pageSize: Int
        switch backend {
        case is ChiefCloudBackend: pageSize = 200
        case is ChiefDaemonBackend: pageSize = ChiefDaemonBackend.newestPageSize
        default: return
        }
        historySync.sync(key, cache: transcripts, pageSize: pageSize) { before, limit in
            // The kept history holds no attachment bytes: the Mac's pages are read without them.
            if let mac = backend as? ChiefDaemonBackend {
                return try await mac.historyForKeeping(beforeSeq: before, limit: limit, fresh: fresh)
            }
            return try await backend.history(beforeSeq: before, limit: limit)
        }
    }

    /// Syncs this account's Chief histories (set by ``ChiefSources`` while signed in).
    @ObservationIgnored var historySync: ChiefHistorySync?

    /// The phone's Chief history (``transcripts``), for ``ChiefSources``' other Cloud Chiefs.
    var transcriptCache: ConversationTranscriptCache? { transcripts }

    /// The account whose kept history this Chief reads and writes from now on (nil: signed
    /// out). The previous account's rows on screen go at once; the new account's show.
    func useTranscriptAccount(_ account: String?) {
        // This account's unsent messages, kept on disk: they show again and go out with the link.
        unsent?.activate(account: account)
        defer { restoreUnsent() }
        guard let transcripts else { return }
        // The cache is shared (the Mac and Cloud sessions): it may already serve `account`,
        // but this session's store still holds what it bound before.
        transcripts.activate(account: account)
        guard boundAccount != .some(account) else { return }
        let first = boundAccount == nil
        boundAccount = .some(account)
        store.discardKeptTranscript()
        if !first, store.hasLoadedNewest, backend is ChiefOfflineBackend {
            // The previous account's rows, kept by a store that went offline in place: they go
            // with a store of this account's.
            replaceOfflineStore()
            return
        }
        // A store with the server's rows talks to the previous account's backend: it keeps
        // nothing more (the next backend's store reads this account's history; ``storeAccount``).
        if first || !store.hasLoadedNewest {
            store.useTranscriptCache(transcripts, key: transcriptKey)
            storeAccount = boundAccount
        }
    }

    /// The account whose rows the store holds: a backend swap keeps the store only for it
    /// (``use(_:identity:)``).
    @ObservationIgnored private var storeAccount: String??

    /// The account this session's store was last bound to (nil: never bound).
    @ObservationIgnored private var boundAccount: String??

    /// The Chief `backend` talks to (``chiefTarget``). An offline backend
    /// keeps the Chief that was open: what is written meanwhile is for it.
    /// The conversation `backend` was opened on, when it names one.
    static func conversation(of backend: any ConversationBackend) -> String? {
        if let daemon = backend as? ChiefDaemonBackend { return daemon.openedConversationID }
        if let cloud = backend as? ChiefCloudBackend { return cloud.conversationID }
        return nil
    }

    static func target(of backend: any ConversationBackend, macID: String?, previous: String?) -> String? {
        if let cloud = backend as? ChiefCloudBackend { return "cloud:\(cloud.conversationID)" }
        if let macID { return "mac:\(macID)" }
        return backend is ChiefOfflineBackend ? previous : nil
    }

    /// Chief's newest message, when it reports a failed turn (the
    /// conversation shows it in plain words; this keeps the raw detail).
    public private(set) var lastTurnFailure: ChiefTurnFailure?
    /// The id of that message.
    public private(set) var lastTurnFailureID: String?
    /// The failed message whose Try Again was sent (its button goes away).
    private var retriedFailureID: String? {
        didSet { updateFailedTurnToRetry() }
    }

    /// Chief's newest turn failed and was not tried again yet, while Chief is connected and the
    /// message it answered is here to send again: the failed reply's row offers Try Again under its
    /// sentence ("Chief couldn't finish this reply."), the one place that says the turn failed
    /// (Aziz, 2026-12-17: a toast saying it too was redundant). The button goes when tapped, so it
    /// is never offered for a Try Again that would send nothing. Kept (observed) and worked out again
    /// on every change of the store (``refresh()``): the message it answered may become sendable
    /// after the failure lands (its seq from the Mac's ack, its attachment's bytes).
    public private(set) var failedTurnToRetry: ChiefFailedTurn?

    private func updateFailedTurnToRetry() {
        let turn = retryableFailedTurn().flatMap { found in
            lastTurnFailure.map { ChiefFailedTurn(id: found.id, failure: $0) }
        }
        if turn != failedTurnToRetry { failedTurnToRetry = turn }
        // The button under the failed reply, on whichever store the conversation draws now.
        guard let turn else {
            store.setMessageAction(nil, perform: nil)
            return
        }
        let action = ConversationMessageAction(messageID: turn.id, title: Self.tryAgainTitle)
        let perform: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            self.retryFailedTurn()
        }
        store.setMessageAction(action, perform: perform)
    }

    /// The failed reply's button.
    static var tryAgainTitle: String {
        String(localized: "mobile.chief.failure.tryAgain", defaultValue: "Try Again", bundle: .module)
    }

    /// The failed newest turn's id and the message it answered, ready to send again; nil when
    /// there is none or Try Again was already sent for it.
    private func retryableFailedTurn() -> (id: String, retry: ChiefRetryMessage)? {
        guard isConnected, let id = lastTurnFailureID, id != retriedFailureID,
              // The newest messages in memory: a window away from them (a reader far up in
              // history) does not hold the failed turn, and Try Again did nothing there.
              let failed = store.newestLoaded.last(where: { $0.id == id }) else { return nil }
        let isAsked: (ConversationMessage) -> Bool = { [meID = store.meID] message in
            message.senderID == meID && !message.isUnsent && !message.isScheduled
                && message.seq != nil && (message.seq ?? 0) < (failed.seq ?? .max)
        }
        // My message is with the newest ones, or (a long turn) in the window above them.
        guard let asked = store.newestLoaded.last(where: isAsked) ?? store.messages.last(where: isAsked),
              let retry = ChiefRetryMessage(asked) else { return nil }
        return (id: id, retry: retry)
    }

    /// What the bar over the conversation shows: why Chief is unavailable, else the Mac away.
    /// Open questions get no bar (see ``ChiefBarItem``); a failed turn offers Try Again under its reply (``failedTurnToRetry``).
    public var barItem: ChiefBarItem? {
        // The Mac's Chief refused or is missing (D2): say why, instead of
        // the conversation's endless first-load spinner.
        if !isConnected, let status { return .unavailable(reason: status, retrying: isReconnecting) }
        // The Mac is away (its cloud copy): say so, with the Cloud Chief hand-off.
        if isConnected, backend is ChiefReplicaBackend, let status { return .macAway(reason: status) }
        return nil
    }

    /// Try Again on the unavailable bar has something to try.
    public var canRetryConnecting: Bool { reconnect != nil }

    /// Try Again on the unavailable bar: asks the coordinator to open the
    /// Mac's Chief again. A second tap while one runs does nothing.
    public func retryConnecting() {
        guard let reconnect, !isReconnecting else { return }
        isReconnecting = true
        reconnect()
    }

    /// The composer of a Chief screen that went away, for the screen that replaces it.
    public struct CarriedComposer: Equatable, Sendable {
        /// Unsent text, nil when there was none.
        public var text: String?
        /// The field had the keyboard: a screen rebuilt in place (a new
        /// store after a reconnect) keeps it, as if nothing was rebuilt.
        public var focused: Bool
    }

    private var carriedComposer: CarriedComposer?

    /// The leaving screen's unsent text (empty clears it) and whether its field was focused.
    public func carryComposerText(_ text: String, focused: Bool = false) {
        let kept = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        carriedComposer = kept == nil && !focused ? nil : CarriedComposer(text: kept, focused: focused)
    }

    /// Keeps the carried text but not its focus (the Chief route left).
    public func dropCarriedComposerFocus() {
        guard var carried = carriedComposer, carried.focused else { return }
        carried.focused = false
        carriedComposer = carried.text == nil ? nil : carried
    }

    /// Chief's message box with `text` and the keyboard up: in the Chief screen on screen now
    /// (``unsentTextSink``), else in the next one as it shows (``carryComposerText(_:focused:)``).
    /// Message Chief and Mention in Chief… open the Chief tab's root, which may already be up.
    public func openComposer(with text: String) {
        if let sink = unsentTextSink, sink.takeComposer(text) { return }
        carryComposerText(text, focused: true)
    }

    /// The carried composer, once.
    public func takeCarriedComposer() -> CarriedComposer? {
        defer { carriedComposer = nil }
        return carriedComposer
    }

    /// Text that was not sent while no Chief screen was open (``keepUnsent(_:)``), once.
    public func takeUnsentText() -> String? {
        defer { unsentText = nil }
        return unsentText
    }

    /// The coordinator's try ended (connected, refused or replaced): Try Again is offered again.
    public func endReconnect() {
        if isReconnecting { isReconnecting = false }
    }

    /// The conversation's own send takes a message now. Before Chief ever
    /// connected it has no sender and drops the message after clearing the
    /// composer (D3), so the screen holds the text and says it was not sent.
    public var acceptsSendsNow: Bool { store.meID != nil }

    /// What Chief is doing right now (Live frames v1), when its backend
    /// carries live frames (``ChiefLiveSource``); nil when nothing runs.
    public private(set) var live: ChiefLive?
    /// The live talk step whose reply message already arrived: its bubble
    /// goes away with the message, before the run's end frame.
    private var answeredLiveStep: String?

    /// The live run as the screen may show it: ``live``, without the reply text once its
    /// message arrived. Nothing draws the reply text or the run's steps now; the transcript
    /// shows the run as typing dots (``showLiveRunAsTyping()``).
    public var shownLive: ChiefLive? {
        guard let live else { return nil }
        if let step = live.step, answeredLiveStep == "\(live.key)\u{0}\(step)" {
            // The reply is in the transcript; the run's status line stays
            // until the run ends.
            var rest = live
            rest.step = nil
            rest.text = ""
            return rest
        }
        return live
    }

    /// The reply can reach the transcript before the frame-batched live
    /// callback. Match the reply's idempotency key when that happens so the
    /// delayed callback cannot briefly resurrect a duplicate bubble.
    static func liveReplyMatches(_ live: ChiefLive, message: ConversationMessage?) -> Bool {
        let keyParts = live.key.split(separator: "\u{0}", omittingEmptySubsequences: false)
        guard keyParts.count == 3, let message, message.senderID == String(keyParts[1]),
              let clientID = message.clientMessageID,
              let runID = keyParts.last, !runID.isEmpty else { return false }
        let author = keyParts[1]
        if clientID == runID || clientID == "\(author):chief-reply:\(runID)" { return true }
        // Cloud's durable producers append a numeric retry counter. Require
        // the complete author/run prefix so similar run IDs cannot collide.
        for kind in ["chief-reply", "chief-reply-d"] {
            let prefix = "\(kind):\(author):\(runID):"
            guard clientID.hasPrefix(prefix) else { continue }
            let retry = clientID.dropFirst(prefix.count)
            return !retry.isEmpty && retry.utf8.allSatisfy { (48...57).contains($0) }
        }
        return false
    }

    /// Remember a reply that overtook its batched live callback. A later user
    /// message changes lastMessage but must not resurrect the answered step.
    func acceptLive(_ live: ChiefLive?) {
        if let live, let step = live.step, Self.liveReplyMatches(live, message: newestMessage) {
            answeredLiveStep = "\(live.key)\u{0}\(step)"
        }
        self.live = live
        if hasLiveRun != (live != nil) { hasLiveRun = live != nil }
        showLiveRunAsTyping()
    }

    /// A live run whose reply has not arrived shows in the transcript as the conversation's own
    /// typing dots, and as nothing else: the streaming reply bubble and its status line are
    /// gone (Aziz, 2026-12-09: "redundant information that is presented in an invasive way.
    /// Let's keep the UI simple for now"). The reply shows when its message arrives.
    private func showLiveRunAsTyping() {
        let chief = identity.chiefID
        if live != nil, !liveReplyArrived {
            // Also after Chief's message replaced the dots while the run goes on.
            guard !holdsLiveTyping || !store.typingParticipantIDs.contains(chief) else { return }
            holdsLiveTyping = true
            liveTypingLingers = false
            store.holdTyping(chief, true)
        } else if holdsLiveTyping {
            holdsLiveTyping = false
            // The store keeps dots it is told to drop for a moment more, so that a message
            // right behind them replaces them in one update.
            liveTypingLingers = store.typingParticipantIDs.contains(chief)
            store.holdTyping(chief, false)
        }
    }

    /// The same, from the store's own change callback: the store is told on the next turn, not
    /// inside its notification.
    private func showLiveRunAsTypingSoon() {
        let waits = live != nil && !liveReplyArrived
        let shows = holdsLiveTyping && store.typingParticipantIDs.contains(identity.chiefID)
        guard waits != shows, waits || holdsLiveTyping else { return }
        let store = store
        Task { @MainActor [weak self] in
            guard let self, self.store === store else { return }
            self.showLiveRunAsTyping()
        }
    }

    /// The transcript's typing dots are held for the live run (``showLiveRunAsTyping()``).
    private var holdsLiveTyping = false
    /// Dots this session held are still on screen after it let them go (the store's moment
    /// of grace). Neither they nor the held ones are Chief's own typing signal: ``isTyping``
    /// leaves both out, and ``hasLiveRun`` says a run is live. Read as typing, the run's end
    /// reached the conversations list (``isWorking``) only when the dots had faded, 0.7 s late.
    private var liveTypingLingers = false

    /// The live step's reply is already in the transcript.
    private var liveReplyArrived: Bool {
        guard let live, let step = live.step else { return false }
        return answeredLiveStep == "\(live.key)\u{0}\(step)"
    }

    /// A run is live (``live`` is set). Kept apart from ``live``, whose text changes with every
    /// frame of a streaming reply: what reads only this (the conversations list, through
    /// ``isWorking``) is not drawn again for each of those frames. The list sits under the open
    /// conversation, and drew its rows and toolbar again sixty times a second while a reply
    /// streamed (the Chief bench's main-thread samples: more than half the busy time of every
    /// streaming phase).
    public private(set) var hasLiveRun = false

    /// Chief is typing or a run is live: Home's pin shows the typing bubble.
    public var isWorking: Bool { isTyping || hasLiveRun }

    /// This Chief runs in cmux Cloud (not on a Mac).
    public var runsInCloud: Bool { backend is ChiefCloudBackend }

    /// Try Again on a failed turn: the brain does not run a failed turn
    /// again by itself (it retries only connection errors and capacity
    /// waits, before it posts), so this sends the user's message that the
    /// turn answered again, as a new message: Chief answers it once its
    /// model is back. Does nothing without a failed newest turn.
    public func retryFailedTurn() {
        guard let found = retryableFailedTurn() else { return }
        let id = found.id, retry = found.retry
        // Set this before send: the store notifies observers synchronously.
        retriedFailureID = id
        if !retry.send(to: store) { retriedFailureID = nil }
    }

    /// The question waiting for an answer from this phone: the newest
    /// pending one, or one whose answer is in flight or failed.
    public var openQuestion: AgentQuestion? {
        questions.last { question in
            question.isPending || (answers[question.id].map { $0.isBusy || $0.state == .unconfirmed } ?? false)
        }
    }

    /// Answers `question` (signed, then the Mac). The flow says where it is;
    /// a second call while one is in flight does nothing.
    public func answer(_ question: AgentQuestion, with answer: AgentQuestionAnswer) {
        guard let source = backend as? any ChiefQuestionSource else { return }
        var flow = answers[question.id] ?? ChiefAnswerFlow()
        guard flow.begin() else { return }
        answers[question.id] = flow
        let id = question.id
        let signer = answerSigner?()
        let approved: @Sendable () -> Void = { [weak self] in
            Task { @MainActor [weak self] in self?.answers[id]?.approved() }
        }
        Task { @MainActor [weak self] in
            do {
                try await source.answer(question, with: answer, signer: signer, approved: approved)
                // The approval hop can still be queued: approve before storing.
                self?.answers[id]?.approved()
                self?.answers[id]?.stored()
            } catch {
                self?.answers[id]?.failed(error)
            }
        }
    }

    /// Check after a lost reply (R2-5): fetches the conversation again; the
    /// question's state on the Mac settles the answer's.
    public func checkAnswer(_ questionID: String) {
        guard let source = backend as? any ChiefQuestionSource, var flow = answers[questionID], flow.beginCheck() else { return }
        answers[questionID] = flow
        Task { @MainActor [weak self] in
            do {
                try await source.recheckQuestions()
                guard let self else { return }
                let current = source.questionFeed.current.first { $0.id == questionID }
                if let current, !current.isPending {
                    self.answers[questionID]?.stored()
                } else {
                    self.answers[questionID]?.checkedStillPending()
                }
            } catch {
                self?.answers[questionID]?.failed(error)
            }
        }
    }

    /// Keeps what the Mac Chief's engine report says about Chief (its
    /// avatar) for every place Chief is drawn; the details page calls it
    /// with each report it reads or writes.
    public func adopt(_ report: ChiefEngineReport) {
        // A report without models (the Mac's Chief could not list them)
        // keeps the models of the kept one, so the picker still offers them.
        var report = report
        if let problem = ChiefEngineProblem(report: report) {
            if let kept = engineReport {
                report.offered.models = kept.offered.models
                if report.offered.defaultModel == nil { report.offered.defaultModel = kept.offered.defaultModel }
            }
            engineProblem = problem
        } else {
            engineProblem = nil
            if let macID { preferences.setEngineReport(report, macID: macID) }
        }
        engineReport = report
        engineReportIsCurrent = true
        if let daemon = backend as? ChiefDaemonBackend {
            // The backend draws the header; `refresh` reads it back from the store.
            Task { await daemon.applyAvatar(report.avatar) }
        } else {
            let text = report.avatar ?? identity.avatar
            if avatar != text { avatar = text }
        }
    }

    /// Reads the engine report once Chief is reachable over the Mac link.
    private func loadEngine() {
        Task { @MainActor [weak self] in await self?.refreshEngine() }
    }

    /// Reads the Mac Chief's engine report now. On failure the report
    /// shown stays (this connection's, or the one kept for this Mac) and
    /// ``engineProblem`` says why; returns that problem (nil: models listed).
    @discardableResult
    public func refreshEngine() async -> ChiefEngineProblem? {
        guard let control else { return nil }
        let store = store
        // A store kept across a backend swap: only this backend's answer applies.
        let asked = ObjectIdentifier(backend)
        do {
            let report = try await control.engine()
            guard self.store === store, ObjectIdentifier(backend) == asked else { return nil }
            engineError = nil
            adopt(report)
        } catch {
            guard self.store === store, ObjectIdentifier(backend) == asked else { return nil }
            engineProblem = ChiefEngineProblem(error)
            engineError = error
        }
        return engineProblem
    }

    /// The raw error of the newest failed engine read (diagnostics only).
    public private(set) var engineError: (any Error)?

    /// An engine read for the composer's `/` list runs (``loadSlashSkillsIfNeeded()``).
    @ObservationIgnored var slashSkillsLoading = false

    /// The waits between engine reads while one keeps failing: 2, 4, 8,
    /// 16, then every 30 s.
    nonisolated static func retryDelay(attempt: Int) -> Duration {
        ChiefRetryPolicy.engine.delay(attempt: attempt)
    }

    /// Keeps Chief's engine report fresh while someone looks at it (the
    /// settings page runs this as its task): reads it now, and while the
    /// read fails for a reason that can pass (the Mac or its model server
    /// is down), again with backoff until it lists models. Ends when the
    /// task is cancelled or the problem needs a person (Chief not set up).
    public func watchEngine() async {
        var attempt = 0
        while !Task.isCancelled, control != nil {
            guard let problem = await refreshEngine(), problem.isTransient else { return }
            do { try await clock.sleep(for: Self.retryDelay(attempt: attempt)) } catch { return }
            attempt += 1
        }
    }

    /// This Chief's conversation is on screen (set by its screen): its new
    /// messages are seen and raise no alert. Per Chief: an open Mac Chief
    /// never marks the Cloud Chief's messages seen, nor the reverse.
    @ObservationIgnored public var isVisible = false {
        // The list is on screen again: it shows the newest message now.
        didSet {
            (backend as? ChiefDaemonBackend)?.setOnScreen(isVisible)
            guard !isVisible, oldValue else { return }
            keepSeen()
            publishList()
        }
    }

    // MARK: What the conversations list shows

    /// The store's newest message now; ``lastMessage`` follows it.
    @ObservationIgnored private var newestMessage: ConversationMessage?
    /// The newest message's seq in the store, as it changes (``ChiefSession/refreshed(within:clock:)``).
    private(set) var newestSeq = 0
    /// The newest message seen in the open conversation, now; `seenMessageID` follows it.
    @ObservationIgnored private var seenNow: String?
    /// The conversation `seenNow` was seen in. The session can move to another conversation
    /// (another Chief, another account) with its screen off, where nothing is seen until the
    /// screen shows it: the marker is written down under the conversation it belongs to, never
    /// under the one the session shows now.
    @ObservationIgnored private var seenConversationID: String?
    @ObservationIgnored private var listPublishTask: Task<Void, Never>?
    @ObservationIgnored private var listPublishedAt: ContinuousClock.Instant?
    /// While the conversation is on screen, the list hears of a new message this long after it
    /// arrived, so the list's update is not in the frame that shows the message.
    @ObservationIgnored var listPublishDelay: Duration = .milliseconds(50)
    /// And at most once in this long, however many messages arrive.
    @ObservationIgnored var listPublishInterval: Duration = .milliseconds(250)

    /// Brings ``lastMessage`` and ``unreadCount`` up to the store.
    ///
    /// What reads them is drawn around the conversation, not in it: the screen that hosts it (the
    /// Chief tab's root, whose New Message list orders the Chiefs by their newest message; before
    /// that, the conversations list under the open conversation) and a row for this Chief
    /// elsewhere. SwiftUI draws those again for every change, so each arriving message cost such
    /// an update, its toolbar included, in the very frame that showed the message (the Chief
    /// bench's main-thread samples: about half the busy time while a burst arrived). So with the
    /// conversation on screen they are told a moment later, and at most four times a second;
    /// with it off screen, at once.
    private func publishListSoon() {
        guard lastMessage != newestMessage || unreadCount != store.unreadCount || seenMessageID != seenNow else { return }
        guard isVisible else { return publishList() }
        guard listPublishTask == nil else { return }
        var wait = listPublishDelay
        if let last = listPublishedAt { wait = max(wait, listPublishInterval - (ContinuousClock().now - last)) }
        listPublishTask = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard let self, !Task.isCancelled else { return }
            self.listPublishTask = nil
            self.publishList()
        }
    }

    /// Writes the newest message seen in the open conversation down for the next launch: when
    /// the conversation leaves the screen, when the app stops being the active one or leaves the
    /// foreground, and when the session moves to another Chief. Never while the conversation
    /// stays open.
    ///
    /// A write to UserDefaults tells everything that follows the defaults: the settings store and
    /// each `@AppStorage` under a dotted key (the developer switches the root views read), so
    /// SwiftUI draws the whole app again under the open conversation: the tab bar and its
    /// badges, the root view, the Workspaces toolbar. It was written for every arriving message
    /// (about 18 ms of main thread for each burst: 50 to 70% of the busy time of every Chief
    /// bench phase in which messages arrive), then once, a second after the last message. That
    /// one write was still a frame of 18 to 42 ms a second after every reply, with the reader
    /// scrolling or the next reply streaming (the bench's late frame at the end of
    /// `burst-reading`, `stream-one` and `keyboard-stream`, 2026-12-10). The marker only matters
    /// to the next launch, and the app cannot end without passing one of the moments above,
    /// short of a crash: a question seen in a conversation that crashed open asks again.
    private func keepSeen() {
        guard let seen = seenNow, let id = seenConversationID, preferences.seenMessageID(id) != seen else { return }
        preferences.setSeenMessageID(seen, id)
    }

    private func publishList() {
        listPublishTask?.cancel()
        listPublishTask = nil
        listPublishedAt = ContinuousClock().now
        if seenMessageID != seenNow { seenMessageID = seenNow }
        if lastMessage != newestMessage { lastMessage = newestMessage }
        if unreadCount != store.unreadCount {
            // Read on another device (the Mac): its alerts here are read too.
            if store.unreadCount == 0, let id = conversationID { ChiefAlerts.shared.clearDelivered(conversationID: id) }
            unreadCount = store.unreadCount
        }
    }

    /// The conversation is on screen: what it shows now has been seen.
    public func markSeen() {
        seenNow = newestMessage?.id
        seenConversationID = conversationID
        seenMessageID = seenNow
        guard let id = conversationID else { return }
        // Kept for the next launch (in memory only, every question seen
        // before a relaunch came back as Needs You).
        if let seen = seenMessageID, preferences.seenMessageID(id) != seen { preferences.setSeenMessageID(seen, id) }
        // Its alerts in Notification Center are read now too.
        ChiefAlerts.shared.clearDelivered(conversationID: id)
    }

    /// Chief is waiting on the user: Chief's newest message asks a question the user has not opened the
    /// chat to see. Home's pin keeps its preview bubble up for it.
    public var isWaitingOnYou: Bool {
        guard let message = lastMessage, message.senderID == identity.chiefID, !message.isUnsent else { return false }
        return message.text.contains("?") && message.id != seenMessageID
            && conversationID.map { preferences.seenMessageID($0) != message.id } ?? true
    }

    /// Home's Needs You filter: Chief is waiting on the user (the pin's preview, F6), or Chief is idle with its
    /// newest message unread.
    public var needsYou: Bool {
        if isWaitingOnYou { return true }
        guard !isTyping, let message = lastMessage else { return false }
        return message.senderID == identity.chiefID && unreadCount > 0
    }

    /// The Chief tab's badge (``ChiefSources/tabBadge``): the messages from Chief this phone has not
    /// read, as the store counts them from the conversation's read cursor (the Mac's, or this
    /// phone's own with Send Read Receipts off), so a message read on the Mac or before a relaunch
    /// is not counted again. None while the conversation's alerts are hidden, as the Mac's Chief
    /// item shows no dot for a muted conversation. Read while the conversation is on screen, it is 0.
    public var tabBadge: Int { isMuted ? 0 : unreadCount }

    /// The conversation the store shows, once connected.
    public var conversationID: String? { store.info?.id }

    /// The conversation's name on the Mac (`title.set` from any device).
    public private(set) var title: String?
    /// Hide Alerts, as the details page and Home's pin show it.
    public private(set) var isMuted = false
    public private(set) var sendsReadReceipts = true

    /// Hide Alerts; `rejected` runs if the change could not be saved.
    public func setMuted(_ muted: Bool, rejected: (@MainActor () -> Void)? = nil) {
        store.updateListState(ConversationListStateChange(muted: muted)) { _ in rejected?() }
        if muted, let id = conversationID { ChiefAlerts.shared.clearDelivered(conversationID: id) }
    }

    public func setSendsReadReceipts(_ on: Bool, rejected: (@MainActor () -> Void)? = nil) {
        store.updateListState(ConversationListStateChange(sendReadReceipts: on)) { _ in rejected?() }
    }

    /// Renames the conversation on the Mac (`title.set`).
    public func rename(_ title: String) async throws {
        guard let backend = backend as? ChiefDaemonBackend else {
            throw ConversationBackendError(code: -1, message: String(localized: "Chief isn't connected to a Mac"))
        }
        try await backend.rename(title)
    }

    /// Listens to the backend's live run and questions and starts the store. `observingStore`:
    /// false for a store kept across a backend swap, which this session observes already.
    private func attach(observingStore: Bool = true) {
        let store = store
        // A store kept across a swap outlives the backend: only this backend's feeds apply.
        let attached = ObjectIdentifier(backend)
        if let source = backend as? any ChiefLiveSource {
            source.liveFeed.observe { [weak self] live in
                Task { @MainActor [weak self] in
                    guard let self, self.store === store, ObjectIdentifier(self.backend) == attached, self.live != live else { return }
                    #if DEBUG
                    let benchStart = ConversationBenchSections.begin()
                    defer { ConversationBenchSections.end("chief live frame", since: benchStart) }
                    #endif
                    self.acceptLive(live)
                }
            }
        }
        if let source = backend as? any ChiefQuestionSource {
            source.questionFeed.observe { [weak self] found in
                Task { @MainActor [weak self] in
                    guard let self, self.store === store, ObjectIdentifier(self.backend) == attached, self.questions != found else { return }
                    self.questions = found
                    // A lost reply whose answer the Mac did store reads Sent.
                    for question in found where !question.isPending && self.answers[question.id]?.state == .unconfirmed {
                        self.answers[question.id]?.stored()
                    }
                }
            }
        }
        if observingStore {
            store.addObserver { [weak self, weak store] _ in
                guard let self, let store, store === self.store else { return }
                self.refresh()
            }
        }
        store.start()
        refresh()
        loadEngine()
    }

    /// The backend's failed turns, when it keeps them (`failureSource`).
    private var failures: (any ChiefFailureSource)? {
        let id = ObjectIdentifier(backend)
        if let failureSource, failureSource.of == id { return failureSource.source }
        failureSourceLookups += 1
        let source = backend as? any ChiefFailureSource
        failureSource = (id, source)
        return source
    }

    private func refresh() {
        // The newest message in memory, wherever the store's window is (`newestLoaded`).
        let newest = store.newestLoaded.last { $0.seq != nil && !$0.isScheduled }
        if newest != newestMessage {
            // A new reply from Chief replaces the streaming bubble of the live talk step.
            if let newest, newest.id != newestMessage?.id, newest.senderID == identity.chiefID,
               let live, let step = live.step {
                answeredLiveStep = "\(live.key)\u{0}\(step)"
            }
            newestMessage = newest
            newestSeq = newest?.seq ?? 0
        }
        // The Mac's page landed: what notifications showed of its Chief is in it. Another Mac's wait for theirs.
        if !notifiedMessages.isEmpty, store.connection == .connected, store.hasLoadedNewest,
           let macID, chiefTarget == "mac:\(macID)" { notifiedMessages[macID.lowercased()] = nil }
        showLiveRunAsTypingSoon()
        // A failed turn is offered for Try Again only while it is the newest message.
        let failure = newest.flatMap { message in
            message.senderID == identity.chiefID
                ? failures?.failureLog.failure(messageID: message.id) : nil
        }
        if failure != lastTurnFailure || (failure == nil ? nil : newest?.id) != lastTurnFailureID {
            lastTurnFailure = failure
            lastTurnFailureID = failure == nil ? nil : newest?.id
        }
        // Seen in the open conversation; written down for the next launch when the conversation
        // or the app is left (``keepSeen()``). The list's own copy (`seenMessageID`) follows
        // with `lastMessage`: changed here, it would draw the list again for every message, and
        // for a moment call the message before it unseen.
        if isVisible, seenNow != newest?.id || seenConversationID != conversationID {
            seenNow = newest?.id
            seenConversationID = conversationID
        }
        publishListSoon()
        let showsTyping = store.typingParticipantIDs.contains(identity.chiefID)
        if !showsTyping { liveTypingLingers = false }
        // Chief's own typing signal, not the dots held for a live run (`liveTypingLingers`).
        let typing = showsTyping && !holdsLiveTyping && !liveTypingLingers
        if isTyping != typing { isTyping = typing }
        let connected = store.connection == .connected
        if isConnected != connected { isConnected = connected }
        updateFailedTurnToRetry()
        // The outbox resends over a route to the Mac's own conversation only: never through its
        // cloud copy, whose key the Mac files apart (a copy that reached the Mac over the link
        // would be posted again).
        let resends = connected && !(backend is ChiefOfflineBackend) && !(backend is ChiefReplicaBackend)
        if let outbox, outbox.isUp != resends { outbox.linkChanged(up: resends) }
        if connected, isReconnecting { isReconnecting = false }
        if title != store.info?.title { title = store.info?.title }
        // Chief's avatar as the conversation draws it (the Mac's text, live).
        if let drawn = store.info?.participants.first(where: { $0.id == identity.chiefID })?.initials,
           !drawn.isEmpty, drawn != avatar {
            avatar = drawn
        }
        let listState = store.info?.listState
        if isMuted != (listState?.muted ?? false) { isMuted = listState?.muted ?? false }
        if sendsReadReceipts != (listState?.sendReadReceipts ?? true) { sendsReadReceipts = listState?.sendReadReceipts ?? true }
        alertNewMessages()
        // Connected now: `sendWhenConnected` sent what waited for it, on this same change.
        if connected, !awaitingSender.isEmpty { awaitingSender = [] }
    }

    /// Messages handed to a store still coming up (``send(_:asksForAlerts:)``), until it
    /// connects. Memory only: a backend swap puts their text back in Chief's composer (``use(_:identity:)``).
    private var awaitingSender: [ConversationComposeMessage] = []

    /// A text message (Mention in Chief… on a workspace or a tab, with its link at the start).
    @discardableResult
    public func send(text: String) -> Bool {
        send(ConversationComposeMessage(text: text))
    }

    /// ``send(_:asksForAlerts:)``, or, when Chief is offline, the text into Chief's composer
    /// (``keepUnsent(_:)``): New Message, Message Chief, Ask Cloud Chief. What the user wrote
    /// stays on screen to send again.
    public func sendKeepingDraft(_ message: ConversationComposeMessage, asksForAlerts: Bool = true) {
        guard !send(message, asksForAlerts: asksForAlerts) else { return }
        keepUnsent([message.text])
    }

    /// Text that was not sent goes into Chief's composer: the open Chief screen's field now
    /// (``unsentTextSink``), else the next Chief screen's, with what it carries
    /// (``takeUnsentText()``). Memory only: what waits for the link is the outbox's (``ChiefSendOutbox``).
    func keepUnsent(_ texts: [String]) {
        let kept = texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !kept.isEmpty else { return }
        let text = kept.joined(separator: "\n")
        if let sink = unsentTextSink {
            sink.showUnsent(text)
        } else {
            keepForNextScreen(text)
        }
    }

    /// Unsent text for the next Chief screen (``takeUnsentText()``), after what is kept already.
    public func keepForNextScreen(_ text: String) {
        unsentText = unsentText.map { $0 + "\n" + text } ?? text
    }

    /// Text kept for the next Chief screen (``keepUnsent(_:)``).
    private var unsentText: String?
    /// The Chief screen on screen now, which takes unsent text into its field.
    @ObservationIgnored public weak var unsentTextSink: (any ChiefUnsentTextSink)?

    /// ``sendKeepingDraft(_:asksForAlerts:)`` for a text message.
    public func sendKeepingDraft(text: String) {
        sendKeepingDraft(ConversationComposeMessage(text: text))
    }

    /// Sends a message to Chief through its conversation store. With Chief offline for good
    /// (``ChiefOfflineBackend`` that does not wait for a link: no Mac, Chief not started) nothing is
    /// sent or kept and this returns false, so the caller says so (the composer's "Not sent", a
    /// voice note staying in its own outbox). While the link to the Mac comes back (an offline
    /// backend that waits for it), the message joins the outbox at once and shows "Waiting for
    /// <Mac>…" (``ChiefSendOutbox``). A store still connecting sends it once it connects; a backend
    /// swap before then leaves the text in the next store's composer. `asksForAlerts`: the
    /// composer's first send asks for notification permission (Chief's replies alert); a live
    /// call's send doesn't, so no system prompt lands over the call screen.
    @discardableResult
    public func send(_ message: ConversationComposeMessage, asksForAlerts: Bool = true) -> Bool {
        guard !message.isEmpty else { return false }
        // The outbox takes this store's sends (not the Mac's cloud copy's) and knows the Chief.
        let waits = store.sendOutbox != nil && store.meID != nil && chiefTarget != nil
        // Offline, also with a kept transcript (which gives the store a sender): nothing can send,
        // unless the link is only coming back.
        if let offline = backend as? ChiefOfflineBackend, !(offline.waitsForLink && waits) { return false }
        // No room in this Chief's outbox: nothing is sent or kept, and the caller keeps the message.
        if sendRefusal(for: message) != nil { return false }
        if asksForAlerts { ChiefAlerts.shared.requestPermissionIfUndetermined() }
        if store.connection != .connected, waits {
            store.sendNow(message)
            return true
        }
        if store.connection != .connected { awaitingSender.append(message) }
        store.sendWhenConnected(message)
        return true
    }

    /// Why `message` would not be taken now (this Chief's outbox has no room for it), or nil.
    public func sendRefusal(for message: ConversationComposeMessage) -> ConversationSendRefusal? {
        let mediaBytes = message.images.reduce(0) { $0 + $1.data.count } + message.files.reduce(0) { $0 + $1.data.count }
            + (message.audio?.data.count ?? 0)
        // Text or images with a recording go as two messages: both need room, or neither goes.
        return store.sendRefusal(mediaBytes: mediaBytes, messages: message.hasTextOrImages && message.audio != nil ? 2 : 1)
    }

    // MARK: The outbox

    /// Holds sends that met a dropping link until it is back (``ChiefSendOutbox``); nil where its
    /// Rust core is not linked (macOS `swift test`).
    @ObservationIgnored private(set) var outbox: ChiefSendOutbox?
    /// The sender of my messages on the last store that knew one (``use(_:identity:)``).
    @ObservationIgnored private var unsentSenderID: String?

    /// Tests: an outbox with their own clock.
    func useOutbox(_ outbox: ChiefSendOutbox?) {
        self.outbox = outbox
        attachOutbox()
    }

    /// The outbox shows its rows in this store. It takes the store's own sends except on the Mac's
    /// cloud copy (``ChiefReplicaBackend``): the Mac files a copy's key apart from the link's, so a
    /// send there that the outbox later sent over the link could post twice. Those stay as before
    /// (Not Delivered, Try Again).
    private func attachOutbox() {
        outbox?.store = store
        store.sendOutbox = backend is ChiefReplicaBackend ? nil : outbox
        // What it holds is kept on disk for this Chief (``UnsentStore``).
        outbox?.disk = unsent
        outbox?.diskKey = chiefTarget
    }

    /// Shows this Chief's messages kept on disk from an earlier run or an earlier visit
    /// (``ChiefSendOutbox/restore(into:)``). Not on the Mac's cloud copy, which sends nothing
    /// through the outbox.
    private func restoreUnsent() {
        guard store.sendOutbox != nil else { return }
        outbox?.restore(into: store)
    }

    /// What a message waiting in the outbox says under its bubble.
    var waitingText: String {
        if backend is ChiefCloudBackend {
            return String(localized: "mobile.chief.waitingForConnection", defaultValue: "Waiting for a connection…", bundle: .module)
        }
        guard let macName, !macName.isEmpty else { return Self.waitingForYourMac }
        return String(localized: "mobile.chief.waitingForMac", defaultValue: "Waiting for \(macName)…", bundle: .module)
    }

    nonisolated static var waitingForYourMac: String {
        String(localized: "mobile.chief.waitingForYourMac", defaultValue: "Waiting for your Mac…", bundle: .module)
    }

    /// Alerts for Chief's messages that arrived live (not the first page).
    private func alertNewMessages() {
        // Kept rows from an earlier run are not news, nor is what the first page brings.
        guard store.connection == .connected, store.hasLoadedNewest, let id = conversationID else { return }
        // Messages are in seq order: the newest numbered one is near the end
        // (this runs on every store change, each keystroke and stream chunk).
        let newest = store.newestLoaded.last { $0.seq != nil }?.seq ?? 0
        guard let seen = alertedSeq else {
            // The store says connected before its first page lands: what
            // that page brings is history, not news.
            if newest > 0 { alertedSeq = newest }
            return
        }
        guard newest > seen else { return }
        alertedSeq = newest
        // The bench under pressure is not news: a burst would post an alert for each message.
        guard !holdsBenchPressure else { return }
        for message in store.newestLoaded where (message.seq ?? 0) > seen && message.senderID == identity.chiefID {
            onAlert?(message)
            ChiefAlerts.shared.notify(message, title: store.info?.title ?? identity.title, conversationID: id, macID: macID,
                                     preferences: preferences, visible: isVisible)
        }
    }

    /// Why Chief cannot answer now, for the list and the settings page.
    public var unavailableReason: String? {
        if isConnected { return nil }
        return status ?? (backend as? ChiefOfflineBackend)?.reason
    }

    /// The list's preview line for the newest message.
    public var preview: String {
        guard let message = lastMessage else { return unavailableReason ?? String(localized: "Ask Chief to run agents on your Macs.") }
        if message.isUnsent { return String(localized: "Message unsent") }
        if message.text.isEmpty, !message.attachments.isEmpty { return String(localized: "Attachment") }
        return message.text
    }
}

/// A Chief screen's composer, for text that was not sent (``ChiefSession/keepUnsent(_:)``).
@MainActor
public protocol ChiefUnsentTextSink: AnyObject {
    /// Puts `text` in the field after what is typed there.
    func showUnsent(_ text: String)
    /// Puts `text` in the field (an empty field takes it, a typed one keeps what is there and adds
    /// it) and gives the field the keyboard; false when the screen cannot take it now (covered,
    /// replaced), so the next screen carries it.
    func takeComposer(_ text: String) -> Bool
}
