import CmuxAgentQuestion
import CmuxConversationCore
import CmuxDomain
import CmuxMobileChief
import CmuxMobileModel
import Foundation
import Observation

/// `ChiefConversation` over one old `ChiefSession`: the Cloud Chief this phone has open
/// (`ChiefSources.shared.cloud`), another Cloud Chief's main conversation
/// (`ChiefSources.cloudConversation(_:)`), the focused Mac's own Chief (`ChiefSources.shared.mac`),
/// or another Chief row of that Mac's list (`MacHomeFeed.session(for:)`).
///
/// The old session already runs a `ConversationStore` on its backend, and a backend's event
/// stream can be read once, so live changes are taken from that store's change callbacks and its
/// messages, never from the backend's stream again. Pages of history and every write go to the
/// session's backend directly (request and reply). Availability, the running turn and the
/// questions mirror the session's observable state.
///
/// This file finds the session and follows it; the writes are in `LiveConversation+Writing.swift`.
@MainActor
@Observable
final class LiveConversation: ChiefConversation {
    private(set) var chief: Chief
    private(set) var availability: ChiefAvailability = .connecting
    private(set) var activity: ChiefActivity?
    let sharesWithAIProviders = true

    var draft: String {
        get { draftText }
        set {
            guard newValue != draftText else { return }
            draftText = newValue
            // The old store keeps it per conversation between launches.
            session?.store.setDraft(newValue)
        }
    }

    private var draftText = ""

    @ObservationIgnored let sources = ChiefSources.shared
    @ObservationIgnored let home = MacHomeFeed.shared
    /// The Cloud Chief's agent id, for a `cloud:` Chief.
    @ObservationIgnored let cloudID: String?
    /// The old session the conversation runs on; nil until one is found.
    @ObservationIgnored private(set) var session: ChiefSession?
    /// The conversation's id in the focused Mac's list, for a Mac Chief.
    @ObservationIgnored private(set) var macConversation: String?

    // Finding the session.
    @ObservationIgnored private var resolving: Watch<Key>?
    @ObservationIgnored private var resolvedKey: Key?
    @ObservationIgnored private var opening: Task<Void, Never>?
    @ObservationIgnored private var openFailure: String?
    @ObservationIgnored private var missingReason: String?
    @ObservationIgnored private var missingCanRetry = false

    // Following the session.
    @ObservationIgnored private var following: Tracking?
    @ObservationIgnored private weak var attached: ConversationStore?
    @ObservationIgnored private var token: Int?
    @ObservationIgnored private var listeners: [Int: AsyncStream<ChiefConversationEvent>.Continuation] = [:]
    @ObservationIgnored private var nextListener = 0
    /// The store is connected, as the listeners were last told.
    @ObservationIgnored private var isUp = false
    @ObservationIgnored private var everUp = false
    /// The next `.connected` follows a gap whose changes cannot be replayed.
    @ObservationIgnored private var missed = false
    @ObservationIgnored private var loadedOnce = false
    /// Rises with every message change told; one count for the conversation's whole life, so a
    /// reader that drops what it has seen never drops a change after a reconnect.
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var seenRevision = 0
    /// Each stored message as it was last told (or served), by id.
    @ObservationIgnored private var known: [String: ChiefMessage] = [:]
    @ObservationIgnored private var lastQuestions: [AgentQuestion] = []
    @ObservationIgnored private var questionOfMessage: [String: AgentQuestion] = [:]
    @ObservationIgnored private var lastInfo: ChiefConversationInfo?
    @ObservationIgnored private var lastAvailability: ChiefAvailability = .connecting
    @ObservationIgnored private var lastActivity: ChiefActivity?

    // Sends in flight and done, by the sender's id (see `send`).
    @ObservationIgnored var sending: [String: Task<Result<ChiefMessage, UserFacingError>, Never>] = [:]
    @ObservationIgnored var sent: [String: ChiefMessage] = [:]

    init(chief: Chief) {
        self.chief = chief
        cloudID = chief.id.hasPrefix("cloud:") ? String(chief.id.dropFirst("cloud:".count)) : nil
    }

    /// The list's newer value for the same Chief (a new name).
    func update(_ chief: Chief) {
        guard chief != self.chief else { return }
        self.chief = chief
        publishInfo()
    }

    /// The account signed out: stops following the session and ends the readers' streams.
    func shutDown() {
        resolving = nil
        opening?.cancel()
        opening = nil
        following?.cancel()
        following = nil
        detach()
        for listener in listeners.values { listener.finish() }
        listeners = [:]
        session?.isVisible = false
        session = nil
    }

    // MARK: Finding the session

    /// What decides which old session this Chief runs on. A change finds it again.
    private struct Key: Equatable, Sendable {
        var isOpenCloud = false
        var isListed = false
        var cloudConversation: String?
        var mac: String?
        var epoch = 0
        var macChief: String?
    }

    private func key() -> Key {
        if let cloudID {
            let listed = sources.cloudChiefs.first { $0.id == cloudID }
            return Key(isOpenCloud: sources.cloudChief?.id == cloudID, isListed: listed != nil,
                       cloudConversation: listed?.mainConversation)
        }
        return Key(mac: home.macID ?? sources.mac.macID, epoch: home.sessionEpoch,
                   macChief: sources.mac.conversationID ?? home.macChiefID)
    }

    /// Finds the session on first use, and again whenever the open Cloud Chief, the focused Mac or
    /// its link changes. Nothing is opened for a Chief nobody looks at.
    func start() {
        guard resolving == nil else { return }
        resolve()
        resolving = Watch({ [weak self] in self?.key() ?? Key() }) { [weak self] _ in self?.resolve() }
    }

    func resolve(force: Bool = false) {
        let key = key()
        guard force || key != resolvedKey else { return }
        resolvedKey = key
        opening?.cancel()
        opening = nil
        openFailure = nil
        if let cloudID {
            if key.isOpenCloud { return adopt(sources.cloud) }
            guard key.isListed else { return adopt(nil, because: "This Chief is no longer in your account.") }
            guard let conversation = key.cloudConversation,
                  let route = OldRoutes.cloud(conversationID: conversation, title: chief.name, chief: cloudID),
                  let session = sources.cloudConversation(route) else {
                return adopt(nil, because: "This Chief can't be opened right now.", canRetry: true)
            }
            return adopt(session)
        }
        guard let mac = key.mac, chief.id.hasPrefix("mac:\(mac):") else {
            macConversation = nil
            return adopt(nil, because: "Connect to \(macName) to talk to this Chief.")
        }
        let conversation = String(chief.id.dropFirst("mac:\(mac):".count))
        macConversation = conversation
        if conversation == sources.mac.conversationID || conversation == home.macChiefID { return adopt(sources.mac) }
        let row = home.rows?.first { $0.id == conversation }
        guard let route = OldRoutes.mac(conversationID: conversation, chief: row?.chief, title: row?.title ?? chief.name) else {
            return adopt(nil, because: "This Chief can't be opened right now.", canRetry: true)
        }
        // What the phone kept of it shows at once; the same session goes live when its channel opens.
        let kept = home.keptSession(for: route, orEmpty: true)
        opening = Task { [weak self, home] in
            do {
                let session = try await home.session(for: route)
                guard let self, !Task.isCancelled else { return }
                self.opening = nil
                self.adopt(session)
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.opening = nil
                self.openFailure = "Couldn't reach this Chief on your Mac."
                self.sync()
            }
        }
        adopt(kept)
    }

    private var macName: String {
        if case let .mac(_, name) = chief.home { return name }
        return "its Mac"
    }

    private func adopt(_ next: ChiefSession?, because reason: String? = nil, canRetry: Bool = false) {
        missingReason = reason
        missingCanRetry = canRetry
        guard next !== session else { return sync() }
        following?.cancel()
        following = nil
        session?.isVisible = false
        session = next
        readersChanged()
        if next == nil {
            sync()
        } else {
            following = Tracking { [weak self] in self?.sync() }
        }
    }

    // MARK: Following the session

    /// Mirrors the session's observable state: which store it runs, whether Chief can take
    /// messages, the running turn, the header's values and the questions.
    private func sync() {
        guard let session else {
            detach()
            set(availability: opening != nil ? .connecting : .unavailable(
                reason: missingReason ?? "This Chief can't be reached right now.", canRetry: missingCanRetry, isRetrying: false))
            set(activity: nil)
            return
        }
        // `use(_:)` gives the session a new store on a new backend.
        let store = session.store
        if store !== attached { attach(store) }

        if session.isConnected {
            // The Mac is away and the phone reads its copy in Cloud: what is sent waits for the Mac.
            set(availability: session.backend is ChiefReplicaBackend
                ? .macAway(reason: ChiefSources.awayReason(session.macPresence)) : .ready)
        } else if opening != nil {
            set(availability: .connecting)
        } else if let reason = openFailure ?? session.unavailableReason {
            var isLooking = false
            if cloudID != nil, case .looking = sources.cloudState { isLooking = true }
            set(availability: .unavailable(
                reason: reason,
                canRetry: openFailure != nil || session.canRetryConnecting || cloudID != nil,
                isRetrying: session.isReconnecting || isLooking))
        } else {
            set(availability: .connecting)
        }

        set(activity: session.shownLive.map(ConversationMapping.activity))
        // Read here so a new title, avatar or setting is told (the store reports only its own).
        _ = (session.title, session.avatar, session.isMuted, session.sendsReadReceipts)
        publishInfo()

        let questions = session.questions
        if questions != lastQuestions {
            let before = questionOfMessage
            questionOfMessage = Dictionary(
                questions.map { (ConversationMapping.messageID(ofQuestion: $0.id), $0) }, uniquingKeysWith: { first, _ in first })
            lastQuestions = questions
            let touched = Set(before.keys).union(questionOfMessage.keys).filter { before[$0] != questionOfMessage[$0] }
            // The message a question belongs to is told again with the question's new state.
            if !touched.isEmpty {
                for message in store.messages.reversed() where touched.contains(message.id) { publish(message) }
            }
        }
    }

    private func set(availability next: ChiefAvailability) {
        guard next != lastAvailability else { return }
        lastAvailability = next
        availability = next
    }

    private func set(activity next: ChiefActivity?) {
        guard next != lastActivity else { return }
        lastActivity = next
        activity = next
    }

    private func attach(_ store: ConversationStore) {
        let hadStore = token != nil
        detach()
        attached = store
        // Another store is another connection: what happened between the two cannot be replayed.
        if hadStore || everUp { missed = true }
        lastQuestions = []
        questionOfMessage = [:]
        remember(store)
        loadedOnce = store.hasLoadedNewest
        token = store.addObserver { [weak self, weak store] change in
            guard let self, let store, store === self.attached else { return }
            self.storeChanged(change, in: store)
        }
        if draftText.isEmpty {
            if !store.draft.isEmpty { draftText = store.draft }
        } else if store.draft != draftText {
            store.setDraft(draftText)
        }
        connectionChanged(in: store)
    }

    private func detach() {
        if let attached, let token { attached.removeObserver(token) }
        attached = nil
        token = nil
        if isUp {
            isUp = false
            emit(.disconnected)
        }
    }

    /// Takes the store's messages as told, without telling them: its window was replaced.
    private func remember(_ store: ConversationStore) {
        known = [:]
        for message in store.messages where message.seq != nil { known[message.id] = map(message) }
        seenRevision = store.transcriptRevision
    }

    private func storeChanged(_ change: ConversationStoreChange, in store: ConversationStore) {
        switch change {
        case .connection:
            connectionChanged(in: store)
        case .reset:
            // The old store read the newest page again after it had one: the service could not
            // replay what it missed, so the reader reads the newest history again too.
            if loadedOnce, isUp { emit(.connected(info(), missedChanges: true)) }
            loadedOnce = loadedOnce || store.hasLoadedNewest
            remember(store)
        case .typing:
            // A Chief with a live feed reports its turn as `activity`; one or the other.
            guard let session, !(session.backend is any ChiefLiveSource) else { return }
            let mine = mine
            emit(.typing(store.typingParticipantIDs.contains { !mine.contains($0) }))
        case .readState:
            emit(.read(readState(of: store)))
        case .listState:
            publishInfo()
        default:
            tellChanges(in: store)
        }
    }

    private func connectionChanged(in store: ConversationStore) {
        let up = store.connection == .connected
        guard up != isUp else { return }
        isUp = up
        guard up else { return emit(.disconnected) }
        let info = info()
        lastInfo = info
        emit(.connected(info, missedChanges: missed))
        missed = false
        everUp = true
        emit(.read(readState(of: store)))
    }

    /// Tells each stored message that is new or changed since the last look.
    private func tellChanges(in store: ConversationStore) {
        let messages = store.messages
        let from = min(max(0, store.unchangedMessagePrefix(since: seenRevision)), messages.count)
        seenRevision = store.transcriptRevision
        for message in messages[from...] { publish(message) }
    }

    private func publish(_ old: ConversationMessage) {
        // A message the Chief's side has not stored yet is the sender's own business (the reader
        // shows its own pending row); a scheduled one is not part of the conversation yet.
        guard old.seq != nil, !old.isScheduled else { return }
        let mapped = map(old)
        guard known[old.id] != mapped else { return }
        known[old.id] = mapped
        revision += 1
        emit(.message(mapped, revision: revision))
    }

    private func publishInfo() {
        let info = info()
        guard info != lastInfo else { return }
        lastInfo = info
        if isUp { emit(.info(info)) }
    }

    /// A reader following the events is a screen showing the conversation: the old session then
    /// counts what arrives as seen and does not alert for it (`ChiefSession.isVisible`).
    private func readersChanged() {
        session?.isVisible = !listeners.isEmpty
    }

    private func emit(_ event: ChiefConversationEvent) {
        for listener in listeners.values { listener.yield(event) }
    }

    // MARK: Mapping

    /// This account's participant ids in the conversation.
    private var mine: Set<String> {
        guard let session else { return [] }
        var ids: Set<String> = [session.identity.meID]
        if let id = session.store.meID { ids.insert(id) }
        return ids
    }

    func map(_ old: ConversationMessage) -> ChiefMessage {
        // Only the Mac's Chief keeps which of its messages are failed turns, and why.
        let mine = mine
        let failure = mine.contains(old.senderID) ? nil
            : (session?.backend as? ChiefDaemonBackend)?.failureLog.failure(messageID: old.id)
        return ConversationMapping.message(old, mine: mine, failure: failure, question: questionOfMessage[old.id])
    }

    func info() -> ChiefConversationInfo {
        guard let session else { return ChiefConversationInfo(id: chief.id, title: chief.name) }
        let state = session.store.info?.listState
        return ChiefConversationInfo(
            id: session.conversationID ?? chief.id,
            title: session.store.info?.title ?? session.title ?? chief.name,
            avatar: session.avatar,
            isMuted: state?.muted ?? session.isMuted,
            sendsReadReceipts: state?.sendReadReceipts ?? session.sendsReadReceipts
        )
    }

    private func readState(of store: ConversationStore) -> ChiefReadState {
        ChiefReadState(lastReadSeq: store.lastReadSeq, unreadCount: store.unreadCount,
                       headSeq: store.messages.last { $0.seq != nil }?.seq ?? 0)
    }

    // MARK: Reading

    func events() -> AsyncStream<ChiefConversationEvent> {
        start()
        let (stream, continuation) = AsyncStream.makeStream(of: ChiefConversationEvent.self)
        nextListener += 1
        let id = nextListener
        listeners[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in
                self?.listeners[id] = nil
                self?.readersChanged()
            }
        }
        readersChanged()
        if isUp, let store = attached {
            continuation.yield(.connected(info(), missedChanges: false))
            continuation.yield(.read(readState(of: store)))
        }
        return stream
    }

    func history(before seq: Int?, limit: Int) async throws(UserFacingError) -> ChiefHistoryPage {
        start()
        guard let session, limit > 0 else { return ChiefHistoryPage(messages: [], hasOlder: false) }
        // With no connection to read from (a Mac's Chief while its channel opens, a Chief that is
        // off), the page is what this phone kept of the conversation.
        if session.backend is ChiefOfflineBackend { return keptPage(of: session, before: seq, limit: limit) }
        let backend = session.backend
        do {
            let page = try await backend.history(beforeSeq: seq, limit: limit)
            let messages = page.messages.filter { $0.seq != nil }.sorted { ($0.seq ?? 0) < ($1.seq ?? 0) }.map(map)
            return ChiefHistoryPage(messages: messages, hasOlder: page.hasMore)
        } catch {
            let kept = keptPage(of: session, before: seq, limit: limit)
            if !kept.messages.isEmpty { return kept }
            throw UserFacingError(title: "Couldn't load messages", message: "Try again.")
        }
    }

    private func keptPage(of session: ChiefSession, before seq: Int?, limit: Int) -> ChiefHistoryPage {
        let stored = session.store.messages.filter { message in
            guard let at = message.seq, !message.isScheduled else { return false }
            return seq.map { at < $0 } ?? true
        }
        return ChiefHistoryPage(messages: stored.suffix(limit).map(map), hasOlder: stored.count > limit)
    }
}
