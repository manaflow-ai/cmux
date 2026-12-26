import Foundation

/// State of the older-history pager at the top of the transcript.
public enum ConversationOlderState: Sendable, Equatable {
    case idle
    case loading
    /// A fetch failed; another attempt is scheduled while the reader stays near the top.
    case retrying(attempt: Int)
    case exhausted
}

public enum ConversationConnectionState: Sendable, Equatable {
    case connecting
    case connected
    case reconnecting
}

/// What changed, so the transcript can anchor scrolling correctly.
public enum ConversationStoreChange: Sendable, Equatable {
    /// The whole window was replaced (first load, trimming old history).
    case reset
    /// Older history was inserted above everything loaded.
    case prepended
    /// Newer history was put back below everything loaded, for a reader coming down from far up
    /// in history (``ConversationStore/loadNewer()``): the reader's place holds, as for `prepended`.
    case appended
    /// Live traffic: new rows at the bottom and/or in-place updates.
    case live(insertedRowIDs: [String], sentByMe: Bool)
    case typing
    case older
    case connection
    /// Unread count, read marker or catch-up target changed.
    case readState
    /// Pin, Hide Alerts, Mark as Unread or delete changed; the transcript is unaffected.
    case listState
    /// The unsent composer draft changed; the transcript is unaffected.
    case draft
    /// The conversation background changed (here, on another device, or by
    /// someone else); only the backdrop and its contrast are affected.
    case background
}

/// Backend-agnostic transcript state: one ordered window of messages, bounded on both sides
/// (`trimOlder`, `trimNewer`), that absorbs live events (deduped, idempotent) plus optimistic
/// local sends. It holds the newest message while the reader is near it and grows upward as
/// older pages load; for a reader far up in history it lets the newest side go
/// (``isAtNewest``) and pages it back from the device's history as they come down
/// (``loadNewer()``), so memory does not grow with the conversation's length.
@MainActor
public final class ConversationStore {
    public private(set) var info: ConversationInfo? {
        didSet { recordTranscriptChange(from: 0) }
    }
    public private(set) var meID: String? {
        didSet { recordTranscriptChange(from: 0) }
    }
    /// Acknowledged messages ascend by seq; pending sends follow in creation order.
    public internal(set) var messages: [ConversationMessage] = [] {
        didSet { recordTranscriptChange(from: messageChangeFloor ?? 0, keepingLast: messageChangeKeptLast) }
    }
    public private(set) var older: ConversationOlderState = .idle
    public private(set) var hasLoadedNewest = false
    public private(set) var typingParticipantIDs: [String] = []
    public private(set) var connection: ConversationConnectionState = .connecting
    /// Decides what a failed send becomes (``ConversationSendOutbox``): waiting for the link, or Not
    /// Delivered. Nil: every failed send is Not Delivered.
    public weak var sendOutbox: (any ConversationSendOutbox)?
    /// Everything from others at or below this seq has been read.
    public private(set) var lastReadSeq = 0
    /// Messages from others after `lastReadSeq` (including ones above the loaded window).
    public private(set) var unreadCount = 0
    /// The read marker as it stood when the current viewing began with unread
    /// messages: the catch-up arrow jumps to the first message from others
    /// after it. Nil when there is nothing to catch up on.
    public private(set) var catchUpMarker: Int?
    /// How many messages were unread when the current viewing began.
    public private(set) var catchUpCount = 0
    /// The conversation is on screen in a foreground window: arrivals are read
    /// (and receipts sent) as they land, as in Messages.
    public private(set) var isViewing = false
    /// Unsent composer text (empty when none). Survives switching
    /// conversations and, with `draftStorage`, relaunches.
    public private(set) var draft = ""
    private let draftStorage: (any ConversationDraftStorage)?
    private var serverRead: ConversationReadState?
    private var catchUpCaptured = false

    public var onChange: (@MainActor (ConversationStoreChange) -> Void)? {
        get { primaryObserver }
        set { primaryObserver = newValue }
    }
    private var primaryObserver: (@MainActor (ConversationStoreChange) -> Void)?
    private var observers: [(id: Int, observe: @MainActor (ConversationStoreChange) -> Void)] = []
    private var nextObserverID = 0

    /// Additional listeners (a sidebar preview, a window title) beside `onChange`.
    /// Returns a token for ``removeObserver(_:)``.
    @discardableResult
    public func addObserver(file: StaticString = #fileID, line: UInt = #line,
                            _ observer: @escaping @MainActor (ConversationStoreChange) -> Void) -> Int {
        nextObserverID += 1
        observers.append((nextObserverID, observer))
        #if DEBUG
        // Where each listener was added, for the bench's breakdown of a change's cost.
        observerSites[nextObserverID] = "observer \("\(file)".split(separator: "/").last ?? ""):\(line)"
        #endif
        return nextObserverID
    }

    /// Stops a listener ``addObserver(_:)`` added.
    public func removeObserver(_ token: Int) {
        observers.removeAll { $0.id == token }
    }

    /// Whether a screen draws this store now (it set `onChange`): a second screen over the same
    /// store would take its updates.
    public var hasPrimaryObserver: Bool { primaryObserver != nil }

    /// Whether a screen that claimed this store (``claimPrimary(_:_:)``) is still alive. A screen
    /// that left (Home's Chief screen popped) leaves its observer behind, but not itself.
    public var hasLivePrimaryOwner: Bool { primaryOwner != nil }

    /// The screen that set `onChange` (``claimPrimary(_:)``), so only it gives the updates back.
    public private(set) weak var primaryOwner: AnyObject?

    /// Sets `onChange` for `owner`.
    public func claimPrimary(_ owner: AnyObject, _ observer: @escaping @MainActor (ConversationStoreChange) -> Void) {
        primaryOwner = owner
        primaryObserver = observer
    }

    /// Clears `onChange` only while `owner` still holds it (a newer screen keeps its own).
    public func releasePrimary(_ owner: AnyObject) {
        guard primaryOwner === owner else { return }
        primaryOwner = nil
        primaryObserver = nil
    }

    func notify(_ change: ConversationStoreChange) {
        if arrivalBatch != nil {
            // Inside a batch of arrived events: the read state waits for the batch's end, and
            // a change of any other kind follows what the batch has held so far.
            if change == .readState {
                arrivalBatch?.owesReadStateChange = true
                return
            }
            endArrivalBatch(keepOpen: true)
        }
        let outer = isNotifying
        isNotifying = true
        defer {
            isNotifying = outer
            // A change an observer made while this one went round: the observers before it
            // saw the old state, so every observer hears of it now, once.
            if !outer, let owed = owedChange {
                owedChange = nil
                notify(owed)
            }
        }
        #if DEBUG
        if ConversationBenchSections.record != nil {
            ConversationBenchSections.measure("observer transcript") { primaryObserver?(change) }
            for observer in observers {
                ConversationBenchSections.measure(observerSites[observer.id] ?? "observer") { observer.observe(change) }
            }
            return
        }
        #endif
        primaryObserver?(change)
        for observer in observers { observer.observe(change) }
    }

    /// `notify(change)`, or, from an observer while a change goes round, once that one is done.
    func notifyAfterObservers(_ change: ConversationStoreChange) {
        if isNotifying { owedChange = change } else { notify(change) }
    }

    /// Observers are hearing of a change (``notify(_:)``).
    private var isNotifying = false
    /// A change made from an observer, told to every observer after the current one.
    private var owedChange: ConversationStoreChange?
    /// The button under one message (``setMessageAction(_:perform:)``).
    public internal(set) var messageAction: ConversationMessageAction?
    /// What a tap on ``messageAction`` runs.
    var messageActionHandler: (@MainActor () -> Void)?

    #if DEBUG
    private var observerSites: [Int: String] = [:]
    #endif

    // MARK: Transcript journal

    /// Bumps on every change to what the transcript's rows are built from.
    public private(set) var transcriptRevision = 0

    /// Recent changes, oldest first: each change's revision, the lowest
    /// message index it may have touched, and how many messages at the end
    /// it left as they were.
    private var transcriptJournal: [(revision: Int, from: Int, last: Int)] = []
    private static let transcriptJournalLimit = 64
    /// Set while a change that leaves the messages before it alone runs
    /// (see `changingMessages(from:keepingLast:_:)`); any other write to
    /// `messages` counts as changing all of them.
    private var messageChangeFloor: Int?
    /// And how many messages at the end that change leaves as they were.
    private var messageChangeKeptLast = 0

    /// How many leading messages are the same messages, unchanged and in the
    /// same places, as at `revision`: a transcript built then needs only
    /// the rows from there on. 0 when that is not known.
    public func unchangedMessagePrefix(since revision: Int) -> Int {
        guard revision != transcriptRevision else { return messages.count }
        guard revision < transcriptRevision, let oldest = transcriptJournal.first, oldest.revision <= revision + 1 else { return 0 }
        var prefix = messages.count
        for entry in transcriptJournal.reversed() {
            guard entry.revision > revision else { break }
            prefix = min(prefix, entry.from)
        }
        return prefix
    }

    /// How many messages at the end are the same messages, unchanged, as the
    /// ones that ended the transcript at `revision`. Their places may have
    /// moved (a page landed above them, the oldest side was trimmed): what
    /// keeps the device's history compares the messages between the unchanged
    /// front and this unchanged end, so a landed page costs its own size. 0
    /// when that is not known.
    public func unchangedMessageSuffix(since revision: Int) -> Int {
        guard revision != transcriptRevision else { return messages.count }
        guard revision < transcriptRevision, let oldest = transcriptJournal.first, oldest.revision <= revision + 1 else { return 0 }
        // Each change kept its own count of the messages that ended the transcript before
        // it: the smallest count is kept by every one of them.
        var suffix = messages.count
        for entry in transcriptJournal.reversed() {
            guard entry.revision > revision else { break }
            suffix = min(suffix, entry.last)
        }
        return suffix
    }

    /// Something the rows read changed, leaving the messages before `index`, and the last
    /// `last` messages, as they were.
    func recordTranscriptChange(from index: Int, keepingLast last: Int = 0) {
        transcriptRevision &+= 1
        if transcriptJournal.count == Self.transcriptJournalLimit { transcriptJournal.removeFirst() }
        transcriptJournal.append((transcriptRevision, max(0, index), max(0, last)))
        scheduleTranscriptSave()
    }

    // MARK: Kept transcript

    /// Where the newest messages are kept between runs, and under which key
    /// (`useTranscriptCache`). Nil keeps nothing.
    private var transcriptCache: ConversationTranscriptCache?
    private var transcriptCacheKey: String?
    /// The messages shown are the kept ones from an earlier run or store, not
    /// yet the server's: the server's newest page replaces them.
    public private(set) var isShowingKeptTranscript = false
    private var transcriptSaveScheduled = false

    /// Shows the newest messages kept for `key` until the server's newest page
    /// arrives, and keeps the transcript there from then on. From memory in
    /// the same turn when this run already read or wrote them (a store built
    /// again after the app came back), else read off the main thread.
    public func useTranscriptCache(_ cache: ConversationTranscriptCache?, key: String?) {
        // Another conversation's kept rows (an offline store whose Mac changed) never stay.
        if isShowingKeptTranscript, cache !== transcriptCache || key != transcriptCacheKey { dropKeptRows() }
        if cache !== transcriptCache || key != transcriptCacheKey { transcriptSavedRevision = nil }
        transcriptCache = cache
        transcriptCacheKey = key
        guard let cache, let key, !hasLoadedNewest else { return }
        if let held = cache.cached(key) {
            showKept(held)
            return
        }
        Task { @MainActor [weak self] in
            guard let kept = await cache.load(key), let self,
                  self.transcriptCache === cache, self.transcriptCacheKey == key else { return }
            self.showKept(kept)
        }
    }

    /// An attachment's bytes as this device holds them (a host's kept pictures), asked for a
    /// message read from the device's history, which stores none. Nil: there are none, and the
    /// attachment shows its placeholder until the server's page brings it. With it, a kept
    /// picture is drawn with the kept row, before any link: without it the row waited for the
    /// link to learn that its bytes were on the device all along.
    public var keptAttachmentData: (@MainActor (ConversationAttachment) -> Data?)?

    /// `messages` with the bytes this device holds for the attachments that came without any.
    private func withKeptBytes(_ messages: [ConversationMessage]) -> [ConversationMessage] {
        guard let keptAttachmentData else { return messages }
        return messages.map { message in
            guard message.attachments.contains(where: { $0.localData == nil }) else { return message }
            var message = message
            for index in message.attachments.indices where message.attachments[index].localData == nil {
                message.attachments[index].localData = keptAttachmentData(message.attachments[index])
            }
            return message
        }
    }

    /// The kept messages become the transcript, unless the server's already did.
    private func showKept(_ kept: ConversationTranscriptSnapshot) {
        guard !hasLoadedNewest, !kept.messages.isEmpty, !messages.contains(where: { $0.seq != nil }) else { return }
        if info == nil, let keptInfo = kept.info { info = keptInfo }
        if meID == nil { meID = kept.meID }
        let local = messages
        messages = []
        indexByID = [:]
        for message in withKeptBytes(kept.messages) { upsert(message) }
        for message in local { upsert(message) }
        sortAndReindex()
        isShowingKeptTranscript = true
        appendNotified()
        notify(.reset)
    }

    /// Sign-out: keeps nothing more, and the kept rows shown (not the server's) go.
    public func discardKeptTranscript() {
        transcriptCache = nil
        transcriptCacheKey = nil
        transcriptSavedRevision = nil
        if isShowingKeptTranscript { dropKeptRows() }
    }

    /// Back to no rows from the server: only sends not yet acknowledged stay.
    private func dropKeptRows() {
        isShowingKeptTranscript = false
        // A page of the device's history asked for under those rows is not theirs any more.
        olderGeneration += 1
        olderTask?.cancel()
        olderTask = nil
        if !hasLoadedNewest { older = .idle }
        messages.removeAll { $0.seq != nil || notifiedRowIDs.contains($0.id) }
        notified = []
        notifiedRowIDs = []
        sortAndReindex()
        notify(.reset)
    }

    /// Saves the transcript once per main-actor turn, after the server's newest page arrived.
    private func scheduleTranscriptSave() {
        guard transcriptCache != nil, hasLoadedNewest, !transcriptSaveScheduled else { return }
        transcriptSaveScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.transcriptSaveScheduled = false
            self.saveTranscript()
        }
    }

    /// Keeps the newest messages now (also called when the app leaves the foreground).
    public func saveTranscript() {
        guard let transcriptCache, let transcriptCacheKey, hasLoadedNewest else { return }
        #if DEBUG
        let benchStart = ConversationBenchSections.begin()
        defer { ConversationBenchSections.end("store saveTranscript", since: benchStart) }
        #endif
        // Only the messages a change since the last save may have touched are compared: the
        // ones after the unchanged front and before the unchanged end (a page that landed
        // above a window of 1,500 messages is 50 of them).
        let unchanged = transcriptSavedRevision.map { unchangedMessagePrefix(since: $0) } ?? 0
        let unchangedEnd = transcriptSavedRevision.map { unchangedMessageSuffix(since: $0) } ?? 0
        transcriptSavedRevision = transcriptRevision
        transcriptCache.save(transcriptCacheKey, info: info, meID: meID, messages: messages,
                             newest: isAtNewest ? [] : newestKept, deleted: deletedMessageIDs,
                             reachedStart: older == .exhausted, unchangedPrefix: unchanged, unchangedSuffix: unchangedEnd)
    }

    // MARK: Rows from notifications

    /// Messages a notification showed, waiting for a transcript to go under (``showNotified(_:)``).
    private var notified: [ConversationMessage] = []
    /// The rows of ``notified`` in the transcript now.
    private var notifiedRowIDs: Set<String> = []

    /// Shows messages this device got only as notifications (the service was not reached since)
    /// under the messages it has, until the service's own copies arrive. They carry no seq, so
    /// they are never saved, counted as read or paged from; the newest page replaces them, and a
    /// live copy replaces its own. One the transcript already holds is not shown again.
    public func showNotified(_ messages: [ConversationMessage]) {
        notified = messages.filter { $0.seq == nil && $0.clientMessageID == nil }
        if appendNotified() { notify(.reset) }
    }

    @discardableResult
    private func appendNotified() -> Bool {
        // Under a transcript only: alone, one line would read as the whole conversation.
        guard !notified.isEmpty, isAtNewest, messages.contains(where: { $0.seq != nil }) else { return false }
        var added = false
        let now = Date()
        // Each message here answers for one notification: two that say the same are two messages.
        var claimed: Set<String> = []
        for var row in notified where indexByID[row.id] == nil {
            let theirs = messages.suffix(Self.notifiedLookback).filter { $0.seq != nil && $0.senderID == row.senderID }
            // A notification is posted after its message was sent: one posted before the newest
            // message here is about that one or an earlier one.
            if let newest = theirs.last, row.sentAt <= newest.sentAt { continue }
            // Only one sent shortly before it can be the message it is about: "Done." said again
            // an hour later is a new message.
            if let same = theirs.last(where: {
                !claimed.contains($0.id) && row.sentAt.timeIntervalSince($0.sentAt) <= Self.notifiedDelay && Self.sameText(row, $0)
            }) {
                claimed.insert(same.id)
                continue
            }
            // The sender's clock may be ahead: what the person sends next still goes under it.
            row.sentAt = min(row.sentAt, now)
            upsert(row)
            notifiedRowIDs.insert(row.id)
            added = true
        }
        notified = []
        if added { sortAndReindex() }
        return added
    }

    /// How many of the newest messages a notification's text is compared with.
    private static let notifiedLookback = 40
    /// How long after its message a notification may come: the Mac holds one back up to 30 s, and
    /// a turn may still work a little after its last message.
    private static let notifiedDelay: TimeInterval = 5 * 60

    /// Every row from a notification leaves; returns them.
    private func dropNotified() -> [ConversationMessage] {
        notified = []
        guard !notifiedRowIDs.isEmpty else { return [] }
        let rows = messages.filter { notifiedRowIDs.contains($0.id) }
        messages.removeAll { notifiedRowIDs.contains($0.id) }
        notifiedRowIDs = []
        sortAndReindex()
        return rows
    }

    /// `incoming` arrived live: the row a notification showed for it leaves (the oldest one of its
    /// sender when the notification's shortened text does not match).
    private func dropNotified(for incoming: ConversationMessage) {
        guard incoming.seq != nil, indexByID[incoming.id] == nil else { return }
        let rows = messages.filter { notifiedRowIDs.contains($0.id) && $0.senderID == incoming.senderID }
        guard let row = rows.first(where: { Self.sameText($0, incoming) }) ?? rows.first else { return }
        messages.removeAll { $0.id == row.id }
        notifiedRowIDs.remove(row.id)
        sortAndReindex()
    }

    /// Whether a notification's row says what `message` says. The notification has the start of
    /// the text (400 characters), flattened and without Markdown, so the first letters and digits
    /// are compared.
    static func sameText(_ row: ConversationMessage, _ message: ConversationMessage) -> Bool {
        func words(_ text: String) -> [Character] { Array(text.lazy.filter { $0.isLetter || $0.isNumber }.prefix(80)) }
        let shown = words(row.text)
        return !shown.isEmpty && words(message.text) == shown
    }

    /// The transcript revision the last save wrote (nil: nothing saved under this key yet).
    private var transcriptSavedRevision: Int?

    /// Runs `body`, a change to `messages` that leaves every message before
    /// `index` as it was (an append passes the old count), and the last
    /// `last` messages as they were, wherever they end up (a page put in
    /// front passes the old count).
    func changingMessages<T>(from index: Int, keepingLast last: Int = 0, _ body: () throws -> T) rethrows -> T {
        let outer = (messageChangeFloor, messageChangeKeptLast)
        messageChangeFloor = index
        messageChangeKeptLast = last
        defer { (messageChangeFloor, messageChangeKeptLast) = outer }
        return try body()
    }

    /// Client-side translation state (Translate menu, automatic translation).
    public lazy var translations = ConversationTranslations(store: self)

    /// Translation state changed: rows redraw in place.
    func translationsDidChange() {
        recordTranscriptChange(from: 0)
        notify(.live(insertedRowIDs: [], sentByMe: false))
    }

    public let pageSize: Int
    /// Messages pages history 50 messages at a time on iPhone
    /// (CKUIBehavior.defaultConversationLoadMoreCount); the Mac pages 100.
    public static let defaultPageSize = 50
    public static let macPageSize = 100
    /// Recent custom emoji tapbacks for the tapback bar; `react` records each pick.
    public var reactionRecents = ConversationReactionRecents()
    private(set) var backend: any ConversationBackend
    let clock: any Clock<Duration>
    let makeClientMessageID: @Sendable () -> String

    private var lastEventSeq = 0
    var indexByID: ConversationMessagePositions = [:]
    private var eventTask: Task<Void, Never>?
    private var olderTask: Task<Void, Never>?
    /// Bumps on each lagged reconnect. An older page asked for before it (by
    /// the pager or `loadThrough`) carries what the server had then, below the
    /// window recovery refreshes, so its reply is dropped and asked for again.
    private var olderGeneration = 0
    /// The page above the window, read ahead of the reader (``prefetchOlder()``) and held until
    /// ``loadOlder()`` lands it. `beforeSeq` and `generation` name the window it continues: one
    /// read for another window is never landed.
    private struct OlderPageAhead {
        var beforeSeq: Int
        var generation: Int
        var page: ConversationHistoryPage
        /// Read from the device's history: the server's copy follows it (``refreshOlder``).
        var fromDevice: Bool
    }
    private var olderAhead: OlderPageAhead?
    /// The read of ``olderAhead`` on its way.
    private var olderAheadRead: (beforeSeq: Int, generation: Int, task: Task<Void, Never>)?
    private var newestTask: Task<Void, Never>?
    private var typingExpiry: [String: Task<Void, Never>] = [:]
    private var olderWanted = false
    /// Highest seq this device asked the service to mark read and the
    /// service has not yet confirmed; a confirmation below it is stale.
    private var pendingReadSeq = 0
    private var localTyping = false
    private var localTypingTask: Task<Void, Never>?
    private var bufferedLive: [ConversationMessage] = []
    /// While a reconnect recovers: each kept row as history last gave it (the
    /// window at reconnect, plus older pages that land meanwhile). A row whose
    /// current value still equals it takes the recovered revision; one a live
    /// event or local edit changed since keeps that change.
    private var recoveryBaseline: [String: ConversationMessage]?
    /// Rows outside that baseline that a live event touched while recovery
    /// fetches. The live stream is whole again after reconnect, so their
    /// live copy is at least as new as any page; a page never overwrites it.
    private var liveDuringRecovery: Set<String> = []
    /// The backend's own polls at reconnect, before local intent. A server
    /// poll that differs from it by the time history lands came live and is
    /// newer than the page.
    private var recoveryPollBaseline: [String: ConversationPoll]?
    /// Bumps on every list state change so a stale reply or rollback never
    /// overwrites a newer state.
    private var listStateGeneration = 0
    private var polls = PollState()
    /// The vote the backend refused, per poll message. Poll rows read it:
    /// any change rebuilds them.
    private var pollFailures: [String: ConversationPollVoteFailure] = [:] {
        didSet { recordTranscriptChange(from: 0) }
    }
    /// Send Later state (see ConversationStore+SendLater.swift).
    var cancelledScheduleClientIDs: Set<String> = []
    var scheduledRefreshTask: Task<Void, Never>?
    /// A Send Later action the server refused; the row is restored.
    public var onScheduledActionFailed: (@MainActor (ConversationScheduledActionFailure) -> Void)?

    /// Readies a live message before it applies: called on the main actor
    /// as the message arrives, it returns work the store awaits before
    /// applying it (a transcript measures the bubble text there, off the
    /// main thread, so the frame that shows the message only places it).
    /// Events keep their order.
    public var prepareLiveMessage: (@MainActor (ConversationMessage) -> (@Sendable () async -> Void)?)?
    /// Bumps on every background I set, so only the newest answer applies.
    private var backgroundGeneration = 0
    private var backgroundInFlight = false

    public init(
        backend: any ConversationBackend,
        pageSize: Int = ConversationStore.defaultPageSize,
        clock: any Clock<Duration> = ContinuousClock(),
        makeClientMessageID: @escaping @Sendable () -> String = { UUID().uuidString },
        draftStorage: (any ConversationDraftStorage)? = nil
    ) {
        self.draftStorage = draftStorage
        self.backend = backend
        self.pageSize = pageSize
        self.clock = clock
        self.makeClientMessageID = makeClientMessageID
    }

    public func start() {
        guard eventTask == nil else { return }
        let stream = backend.events()
        let arrivals = arrivals
        // Read off the main actor: reading never waits on applying, and a burst costs the
        // main thread one turn, not one a message. Whatever arrives while a batch is readied
        // or applied joins the next one.
        eventTask = Task.detached { [weak self] in
            for await event in stream {
                guard arrivals.append(event) else { continue }
                Task { @MainActor [weak self] in self?.applyArrivedSoon() }
            }
        }
    }

    /// Events read from the backend, until the main actor takes them.
    private final class Arrivals: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [ConversationBackendEvent] = []
        private var isAnnounced = false

        /// Adds `event`; true when the main actor has not been told of what waits here.
        func append(_ event: ConversationBackendEvent) -> Bool {
            lock.withLock {
                events.append(event)
                defer { isAnnounced = true }
                return !isAnnounced
            }
        }

        /// Everything that waits, in order.
        func take() -> [ConversationBackendEvent] {
            lock.withLock {
                defer { events = []; isAnnounced = false }
                return events
            }
        }
    }

    /// One per backend: a stream ended by ``rebind(to:)`` leaves what it read in the old one.
    private var arrivals = Arrivals()
    private var arrivedTask: Task<Void, Never>?
    /// `stop()` ran: nothing read after it applies.
    private var isStopped = false

    /// Applies what has arrived, a batch at a time: every message of a batch is readied at
    /// once off the main thread (`prepareLiveMessage`), then the batch applies in one turn
    /// with one `.live` change for all its messages. Applying a message at a time made a
    /// burst cost one transcript update per message, a display frame each: a thousand
    /// messages took a quarter of a minute to show.
    private func applyArrivedSoon() {
        guard arrivedTask == nil, !isStopped else { return }
        arrivedTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                let batch = self.arrivals.take()
                if batch.isEmpty { break }
                var prepares: [@Sendable () async -> Void] = []
                if let prepare = self.prepareLiveMessage {
                    for case let .message(message, _) in batch {
                        if let work = prepare(message) { prepares.append(work) }
                    }
                }
                if prepares.count == 1 {
                    await prepares[0]()
                } else if !prepares.isEmpty {
                    let work = prepares
                    await withTaskGroup(of: Void.self) { group in
                        for one in work { group.addTask { await one() } }
                    }
                }
                // Stopped while the messages were readied.
                if Task.isCancelled { break }
                self.apply(arrived: batch)
            }
            self?.arrivedTask = nil
        }
    }

    /// Applies `events` in order as one batch: other people's messages among them reach
    /// observers as one `.live` change, and the read state is worked out once.
    func apply(arrived events: [ConversationBackendEvent]) {
        #if DEBUG
        let benchStart = ConversationBenchSections.begin()
        defer { ConversationBenchSections.end("store event", since: benchStart) }
        #endif
        guard events.count > 1 else {
            events.first.map(apply)
            return
        }
        arrivalBatch = ArrivalBatch()
        for event in events { apply(event) }
        endArrivalBatch(keepOpen: false)
    }

    /// What a batch of arrived events holds back until its end (or until a change of another
    /// kind, which first lets these out so changes keep their order).
    private struct ArrivalBatch {
        var insertedRowIDs: [String] = []
        var hasLive = false
        var needsReadState = false
        var owesReadStateChange = false
    }

    private var arrivalBatch: ArrivalBatch?

    /// Lets out what the batch held: the `.live` change, then the read state.
    private func endArrivalBatch(keepOpen: Bool) {
        guard let batch = arrivalBatch else { return }
        arrivalBatch = nil
        if batch.hasLive { notify(.live(insertedRowIDs: batch.insertedRowIDs, sentByMe: false)) }
        if batch.needsReadState || batch.owesReadStateChange {
            let changed = refreshReadState()
            if batch.owesReadStateChange, !changed { notify(.readState) }
        }
        if keepOpen { arrivalBatch = ArrivalBatch() }
    }

    public func stop() {
        isStopped = true
        eventTask?.cancel()
        arrivedTask?.cancel()
        scheduledRefreshTask?.cancel()
        olderTask?.cancel()
        dropOlderAhead()
        // A page read from the device lands in no stopped store (it would save this window under
        // the key the store that replaced this one writes).
        newerGeneration += 1
        newerTask?.cancel()
        newestTask?.cancel()
        localTypingTask?.cancel()
        typingExpiry.values.forEach { $0.cancel() }
        backend.close()
    }

    /// The same conversation over `backend` from now on (a new link to the same Mac, the link back
    /// after the app was away): the old backend closes and this store keeps its rows, its window
    /// and its observers, so a screen drawing it keeps its place and its composer. The new
    /// backend's first `.connected` recovers as a lagged reconnect does (``loadNewest(rebase:)``):
    /// it refreshes the window that shows, and a history that no longer holds it replaces it.
    /// Before, a new link made a new store, and the screen on it was rebuilt at the bottom with
    /// its keyboard down.
    public func rebind(to backend: any ConversationBackend) {
        eventTask?.cancel()
        eventTask = nil
        arrivedTask?.cancel()
        arrivedTask = nil
        arrivals = Arrivals()
        scheduledRefreshTask?.cancel()
        olderGeneration += 1
        olderTask?.cancel()
        olderTask = nil
        dropOlderAhead()
        newerGeneration += 1
        newerTask?.cancel()
        newerTask = nil
        newestTask?.cancel()
        newestTask = nil
        localTypingTask?.cancel()
        localTyping = false
        typingExpiry.values.forEach { $0.cancel() }
        typingExpiry = [:]
        self.backend.close()
        self.backend = backend
        // The new backend numbers its events from its own start.
        lastEventSeq = 0
        pendingReadSeq = 0
        // A recovery the old backend had begun ends with it; the new backend's connection starts
        // its own (live rows it held back come again in that recovery's pages).
        recoveryBaseline = nil
        liveDuringRecovery = []
        recoveryPollBaseline = nil
        bufferedLive = []
        recoversOnConnect = true
        isStopped = false
        switch older {
        case .loading, .retrying:
            older = .idle
            notify(.older)
        case .idle, .exhausted: break
        }
        if !typingParticipantIDs.isEmpty {
            typingParticipantIDs = []
            notify(.typing)
        }
        if connection != .reconnecting {
            connection = .reconnecting
            notify(.connection)
        }
        start()
    }

    /// ``rebind(to:)`` ran: the next `.connected` recovers the window that shows.
    private var recoversOnConnect = false

    /// The window was another conversation's: only sends not yet acknowledged stay.
    private func dropWindowForAnotherConversation() {
        recoversOnConnect = false
        hasLoadedNewest = false
        isShowingKeptTranscript = false
        olderGeneration += 1
        olderTask?.cancel()
        olderTask = nil
        older = .idle
        draft = ""
        messages.removeAll { $0.seq != nil || notifiedRowIDs.contains($0.id) }
        notified = []
        notifiedRowIDs = []
        sortAndReindex()
        notify(.reset)
        notify(.draft)
    }

    public var me: ConversationParticipant? { meID.flatMap { info?.participant($0) } }

    public func message(id: String) -> ConversationMessage? {
        indexByID[id].map { messages[$0] }
    }

    /// The message with `id` for a reply's quote: from the window, else from the messages a
    /// window row quotes that the window left behind (``showNewest()``).
    public func quoted(id: String) -> ConversationMessage? {
        message(id: id) ?? quotedAside[id]
    }

    /// The answer to an action on a message the window held when the action began (a tapback,
    /// an edit, Undo Send, a vote, Keep, Notify Anyway). The window can have moved since (a
    /// trim, a send that brought the newest messages back): a message it no longer holds is
    /// updated where it is now, among the newest kept aside or in the device's history, and is
    /// never added to the window. There it would sit apart from its neighbours, first at the
    /// bottom and then as the window's oldest message, and the pages between would be skipped.
    func applyAnswer(_ updated: ConversationMessage) {
        if indexByID[updated.id] != nil {
            upsert(updated)
        } else if let index = newestKept.lastIndex(where: { $0.id == updated.id }) {
            newestKept[index] = merged(existing: newestKept[index], incoming: updated)
        } else if let transcriptCache, let transcriptCacheKey {
            transcriptCache.update(transcriptCacheKey, message: updated)
        }
    }

    /// Where the message with `id` sits in `messages`.
    public func messageIndex(id: String) -> Int? {
        indexByID[id]
    }

    public func message(rowID: String) -> ConversationMessage? {
        messages.first { $0.rowID == rowID }
    }

    // MARK: Backend events

    func apply(_ event: ConversationBackendEvent) {
        switch event {
        case let .connected(info, meID, lagged):
            if recoversOnConnect, let shown = self.info?.id, shown != info.id {
                // Rebound onto another conversation (the Mac's Chief made a new one): nothing of
                // the old one's window or draft stays; its first page loads as a first open does.
                dropWindowForAnotherConversation()
            }
            let previousBackground = self.info?.background
            self.info = info
            self.info?.background = reconciledBackground(incoming: info.background, current: previousBackground)
            if self.info?.background != previousBackground { notify(.background) }
            self.meID = meID
            connection = .connected
            // Unconfirmed reads from the dropped session may never have
            // arrived; the read state that follows hello is authoritative.
            pendingReadSeq = 0
            if draft.isEmpty, let saved = draftStorage?.draft(conversationID: info.id), ConversationDraft.isDraft(saved) {
                draft = saved
                notify(.draft)
            } else if !draft.isEmpty {
                draftStorage?.setDraft(draft, conversationID: info.id)
            }
            notify(.connection)
            let recovers = lagged || recoversOnConnect
            recoversOnConnect = false
            if recovers || !hasLoadedNewest {
                loadNewest(rebase: recovers)
            }
            refreshScheduled()
        case let .message(message, eventSeq):
            guard eventSeq > lastEventSeq else { return }
            lastEventSeq = eventSeq
            ingestLive(message)
        case let .typing(participantID, isTyping):
            setTyping(participantID, isTyping)
        case let .scheduledRemoved(id, clientMessageID, eventSeq):
            guard eventSeq > lastEventSeq else { return }
            lastEventSeq = eventSeq
            removeScheduledRow(id: id, clientMessageID: clientMessageID)
        case .disconnected:
            connection = .reconnecting
            notify(.connection)
        case let .readState(state):
            serverRead = state
            if state.lastReadSeq >= pendingReadSeq {
                pendingReadSeq = 0
                lastReadSeq = state.lastReadSeq
            }
            refreshReadState()
        case let .conversationChanged(info):
            listStateGeneration += 1
            let previousBackground = self.info?.background
            self.info = info
            self.info?.background = reconciledBackground(incoming: info.background, current: previousBackground)
            notify(.listState)
            if self.info?.background != previousBackground { notify(.background) }
        }
    }

    /// Replays a live event held during the initial load: newer messages and
    /// updates to loaded ones apply; anything above the window is dropped.
    private func ingestBuffered(_ incoming: ConversationMessage) {
        if indexByID[incoming.id] == nil, let seq = incoming.seq,
           let oldest = messages.first(where: { $0.seq != nil })?.seq, seq < oldest {
            return
        }
        if upsert(incoming) { sortAndReindex() }
    }

    private func ingestLive(_ incoming: ConversationMessage) {
        // Until the newest page lands there is no window to judge against;
        // hold live traffic and replay it through the same rules afterwards.
        guard hasLoadedNewest else {
            bufferedLive.append(incoming)
            return
        }
        // An edit, tapback or receipt for a message above the loaded window
        // must not pull it into the transcript (that would leave a gap); the
        // page that contains it will carry its current state.
        if indexByID[incoming.id] == nil, let seq = incoming.seq,
           let oldest = messages.first(where: { $0.seq != nil })?.seq, seq < oldest {
            // While a reconnect recovers, the window itself may be stale: a
            // reset backend restarts its sequence below it. Hold the row and
            // judge it against the recovered window instead.
            if recoveryBaseline != nil { bufferedLive.append(incoming) }
            // A page read ahead is as it was before this change: it is read again.
            dropOlderAhead()
            return
        }
        // The window is away from the newest messages: what arrives below it joins the ones
        // kept aside, and the transcript on screen does not change.
        if !isAtNewest, indexByID[incoming.id] == nil, let seq = incoming.seq,
           let newest = messages.last(where: { $0.seq != nil })?.seq, seq > newest {
            ingestBelowWindow(incoming)
            return
        }
        if recoveryBaseline?[incoming.id] == nil, recoveryBaseline != nil {
            liveDuringRecovery.insert(incoming.id)
        }
        if !notifiedRowIDs.isEmpty { dropNotified(for: incoming) }
        let isNew = upsert(incoming)
        if isNew {
            sortAndReindexAfterAppend()
            // The typing bubble leaves in the same update the message arrives,
            // so the transcript moves once.
            if incoming.senderID != meID, typingParticipantIDs.contains(incoming.senderID) {
                clearTyping(incoming.senderID, notify: false)
            }
        }
        // Only sends from this device count as "mine" for scrolling; the same
        // account on another device behaves like any other sender.
        if arrivalBatch != nil {
            // One of a batch: its change goes out with the rest (`apply(arrived:)`).
            arrivalBatch?.hasLive = true
            if isNew {
                arrivalBatch?.insertedRowIDs.append(incoming.rowID)
                arrivalBatch?.needsReadState = true
            }
            return
        }
        notify(.live(insertedRowIDs: isNew ? [incoming.rowID] : [], sentByMe: false))
        if isNew { refreshReadState() }
    }

    /// Inserts or merges a message. Returns true when a new row appeared.
    @discardableResult
    func upsert(_ serverMessage: ConversationMessage) -> Bool {
        // Deleted on this device: no update, ack or refetch brings it back.
        if deletedMessageIDs.contains(serverMessage.id) || serverMessage.clientMessageID.map(deletedClientIDs.contains) == true {
            return false
        }
        let incoming = absorbPoll(serverMessage)
        // A local copy of a message the service already has (a page or an event named it while the
        // copy was kept aside: a first load, a row carried from another store, a resend's row put
        // back) is done: one row. The client id is the message's idempotency key: two messages
        // never share one, so a copy under an acknowledged key is that message.
        if incoming.seq == nil, !incoming.isScheduled, let clientID = incoming.clientMessageID,
           messages.contains(where: { $0.clientMessageID == clientID && $0.seq != nil && !$0.isScheduled }) {
            sendOutbox?.delivered(clientID: clientID)
            return false
        }
        if let clientID = incoming.clientMessageID {
            if incoming.isScheduled {
                // A late scheduled snapshot of a message that already went out.
                if messages.contains(where: { $0.clientMessageID == clientID && $0.seq != nil }) { return false }
                if cancelledScheduleClientIDs.contains(clientID) { return false }
            } else if incoming.seq != nil, indexByID[incoming.id] == nil,
                      let index = messages.firstIndex(where: { $0.clientMessageID == clientID && $0.isScheduled }) {
                // The scheduled message went out: the same row becomes the sent message.
                let scheduledID = messages[index].id
                messages[index] = merged(existing: messages[index], incoming: incoming)
                indexByID[scheduledID] = nil
                indexByID[incoming.id] = index
                sortAndReindex()
                return false
            }
        }
        if let index = indexByID[incoming.id] {
            changingMessages(from: index) {
                messages[index] = merged(existing: messages[index], incoming: incoming)
                relayerPendingEdit(at: index)
            }
            return false
        }
        if let clientID = incoming.clientMessageID,
           let index = indexByID["local:\(clientID)"] {
            let pendingID = messages[index].id
            changingMessages(from: index) { messages[index] = merged(existing: messages[index], incoming: incoming) }
            indexByID[pendingID] = nil
            indexByID[incoming.id] = index
            // Acknowledged now: it sorts by seq, no longer by its failure anchor, and the
            // outbox sends it no more (the answer to a resend, an event or a page named it).
            if incoming.seq != nil {
                failedAnchorSeq[pendingID] = nil
                sendOutbox?.delivered(clientID: clientID)
            }
            sortAndReindexUnlessInPlace(index)
            return false
        }
        changingMessages(from: messages.count) { messages.append(incoming) }
        indexByID[incoming.id] = messages.count - 1
        return true
    }

    private func merged(existing: ConversationMessage, incoming: ConversationMessage) -> ConversationMessage {
        var result = incoming
        // The server owns a scheduled message's state (waiting can turn failed).
        result.delivery = incoming.isScheduled ? incoming.delivery : Self.maxDelivery(existing.delivery, incoming.delivery)
        if result.effect == nil, incoming.seq == nil || existing.seq == nil { result.effect = existing.effect }
        // Keep local bytes so the sender's image never flashes while the remote copy loads.
        result.attachments = incoming.attachments.enumerated().map { offset, attachment in
            var attachment = attachment
            if attachment.localData == nil, offset < existing.attachments.count {
                attachment.localData = existing.attachments[offset].localData
            }
            // A video's poster too: the one made on this phone stays until the owner's copy is read.
            if attachment.kind == .video, attachment.video?.poster == nil, offset < existing.attachments.count,
               let poster = existing.attachments[offset].video?.poster {
                if attachment.video == nil { attachment.video = existing.attachments[offset].video }
                attachment.video?.poster = poster
            }
            return attachment
        }
        if incoming.attachments.isEmpty, !existing.attachments.isEmpty, incoming.seq == nil {
            result.attachments = existing.attachments
        }
        // Notify Anyway is final too: a stale echo never offers it again.
        result.notifiedAnyway = existing.notifiedAnyway || incoming.notifiedAnyway
        // Unsending is final: a stale echo of the original never brings the
        // text back (a refused unsend restores the original directly).
        if let unsentAt = existing.unsentAt, incoming.unsentAt == nil {
            result.unsentAt = unsentAt
            result.text = ""
            result.attachments = []
            result.reactions = []
            result.unsendFailed = existing.unsendFailed
        }
        // A preview loaded here (composer, tap to load) outlives an echo that lacks it.
        if let local = existing.linkPreview, local.state != .tapToLoad,
           incoming.linkPreview == nil || (incoming.linkPreview?.state == .tapToLoad && incoming.linkPreview?.url == local.url),
           ConversationLinkSplit.split(text: incoming.text, preview: local) != nil {
            result.linkPreview = local
        }
        return result
    }

    static func deliveryRank(_ delivery: ConversationDelivery?) -> Int {
        switch delivery {
        case nil: return -1
        case .failed: return 0
        case .sending, .waiting: return 1
        case .sent: return 2
        case .delivered: return 3
        case .read: return 4
        }
    }

    static func maxDelivery(_ lhs: ConversationDelivery?, _ rhs: ConversationDelivery?) -> ConversationDelivery? {
        // An acknowledgment always clears a local failure or wait; otherwise never regress.
        if lhs?.isFailed == true || lhs?.isWaiting == true, rhs != nil { return rhs }
        return deliveryRank(rhs) >= deliveryRank(lhs) ? rhs : lhs
    }

    /// `upsert` just appended one message.
    private func sortAndReindexAfterAppend() {
        sortAndReindexUnlessInPlace(messages.count - 1)
    }

    /// Everything but `index` is already in order (the store keeps that
    /// invariant). Live arrivals land last, a new send joins the in-flight
    /// tail, and an acknowledged send usually stays where it was; for those the
    /// full sort and reindex (O(n log n) per message on a long window) is
    /// skipped. Anything else, or any failed send present, sorts in full.
    private func sortAndReindexUnlessInPlace(_ index: Int) {
        guard messages.indices.contains(index), failedAnchorSeq.isEmpty else { return sortAndReindex() }
        let message = messages[index]
        let hasPrevious = index > 0
        let hasNext = index + 1 < messages.count
        let inPlace: Bool
        if message.isScheduled {
            // Send Later rows trail everything, earliest scheduled first.
            let key = (message.scheduledAt ?? message.sentAt, message.sentAt)
            let previousOK = !hasPrevious || !messages[index - 1].isScheduled
                || (messages[index - 1].scheduledAt ?? messages[index - 1].sentAt, messages[index - 1].sentAt) <= key
            let nextOK = !hasNext || (messages[index + 1].isScheduled
                && key <= (messages[index + 1].scheduledAt ?? messages[index + 1].sentAt, messages[index + 1].sentAt))
            inPlace = previousOK && nextOK
        } else if let seq = message.seq {
            let previousOK = !hasPrevious || messages[index - 1].seq.map { $0 < seq } ?? false
            let nextOK = !hasNext || messages[index + 1].isScheduled
                || messages[index + 1].seq.map { $0 > seq } ?? (messages[index + 1].delivery?.isFailed != true)
            inPlace = previousOK && nextOK
        } else if message.delivery?.isFailed != true {
            // Below the acknowledged history, above any Send Later rows.
            let previous = hasPrevious ? messages[index - 1] : nil
            let previousOK = previous.map { !$0.isScheduled && ($0.seq != nil || $0.sentAt <= message.sentAt) } ?? true
            let nextOK = !hasNext || messages[index + 1].isScheduled
                || (messages[index + 1].seq == nil && messages[index + 1].delivery?.isFailed != true && messages[index + 1].sentAt >= message.sentAt)
            inPlace = previousOK && nextOK
        } else {
            inPlace = false
        }
        if !inPlace { sortAndReindex() }
    }

    /// Acknowledged messages ascend by seq. A failed send keeps its place in
    /// time (later arrivals go below it); sends still in flight stay last.
    func sortAndReindex() {
        var acked = messages.filter { $0.seq != nil }.sorted { $0.seq! < $1.seq! }
        let failed = messages.filter { $0.seq == nil && !$0.isScheduled && $0.delivery?.isFailed == true }.sorted { $0.sentAt < $1.sentAt }
        let inFlight = messages.filter { $0.seq == nil && !$0.isScheduled && $0.delivery?.isFailed != true }.sorted { $0.sentAt < $1.sentAt }
        // Send Later messages sit below everything, earliest first.
        let scheduled = messages.filter(\.isScheduled).sorted {
            ($0.scheduledAt!, $0.sentAt) < ($1.scheduledAt!, $1.sentAt)
        }
        for message in failed.reversed() {
            // A failed send stays where it failed: after the newest stored
            // message at that moment. Comparing its local time with server times
            // misorders it behind my own earlier sends that the server stamped
            // later (sends go out one at a time).
            let position: Int
            if let anchor = failedAnchorSeq[message.id] {
                position = acked.firstIndex { ($0.seq ?? 0) > anchor } ?? acked.count
            } else {
                position = acked.firstIndex { $0.sentAt > message.sentAt } ?? acked.count
            }
            acked.insert(message, at: position)
        }
        messages = acked + inFlight + scheduled
        indexByID.removeAll(keepingCapacity: true)
        for (index, message) in messages.enumerated() {
            indexByID[message.id] = index
        }
    }

    // MARK: Typing

    /// Participants the host shows as typing until it says otherwise (``holdTyping(_:_:)``).
    private var heldTyping: Set<String> = []

    /// The host shows `participantID` typing, or stops: for work the host watches itself (a
    /// Chief's run), which has no typing signal of its own to renew. Unlike a service's signal it
    /// does not fade after 15 s, and the service's own "stopped typing" does not end it. A
    /// message from the participant still replaces the indicator; the host holds again if the
    /// work goes on.
    public func holdTyping(_ participantID: String, _ isTyping: Bool) {
        if isTyping {
            heldTyping.insert(participantID)
            setTyping(participantID, true)
        } else if heldTyping.remove(participantID) != nil {
            setTyping(participantID, false)
        }
    }

    private func setTyping(_ participantID: String, _ isTyping: Bool) {
        guard participantID != meID else { return }
        if isTyping {
            if !typingParticipantIDs.contains(participantID) {
                typingParticipantIDs.append(participantID)
                notify(.typing)
            }
            typingExpiry[participantID]?.cancel()
            typingExpiry[participantID] = nil
            guard !heldTyping.contains(participantID) else { return }
            let clock = clock
            typingExpiry[participantID] = Task { [weak self] in
                // A typing signal that is never cleared (dropped socket) fades out.
                try? await clock.sleep(for: .seconds(15))
                guard !Task.isCancelled else { return }
                self?.clearTyping(participantID)
            }
        } else if heldTyping.contains(participantID) {
            // The host holds it: the service's signal ending does not.
        } else if typingParticipantIDs.contains(participantID) {
            // Services clear typing just before delivering the message. Holding
            // the indicator briefly lets the message replace it in one update
            // (ingestLive clears it silently) instead of collapse-then-insert.
            typingExpiry[participantID]?.cancel()
            let clock = clock
            typingExpiry[participantID] = Task { [weak self] in
                try? await clock.sleep(for: .milliseconds(700))
                guard !Task.isCancelled else { return }
                self?.clearTyping(participantID)
            }
        }
    }

    private func clearTyping(_ participantID: String, notify: Bool = true) {
        typingExpiry[participantID]?.cancel()
        typingExpiry[participantID] = nil
        guard let index = typingParticipantIDs.firstIndex(of: participantID) else { return }
        typingParticipantIDs.remove(at: index)
        if notify { self.notify(.typing) }
    }

    // MARK: History

    private func loadNewest(rebase: Bool) {
        newestTask?.cancel()
        // A window away from the newest messages is not refetched from the newest message down
        // to it (that could be the whole conversation): only the newest messages kept aside are.
        if rebase, hasLoadedNewest, !isAtNewest { return refreshNewestKept() }
        // A reconnect keeps the loaded window visible. Remember its values so
        // a history reply cannot overwrite a live update or local edit that
        // lands while the missing pages are being fetched.
        let retained = rebase && hasLoadedNewest
            ? Dictionary(uniqueKeysWithValues: messages.map { ($0.id, $0) }) : nil
        let overlap = retained?.values.compactMap(\.seq).min()
        recoveryBaseline = retained
        liveDuringRecovery = []
        recoveryPollBaseline = retained == nil ? nil : polls.server
        if rebase {
            olderGeneration += 1
            olderTask?.cancel()
            olderTask = nil
            // Still wanted (olderWanted is kept): recovery asks for the page
            // again once it lands, or a scroll asks for it sooner.
            switch older {
            case .loading, .retrying:
                older = .idle
                notify(.older)
            case .idle, .exhausted: break
            }
        }
        newestTask = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    var page = try await self.backend.newestPage(limit: self.pageSize)
                    try Task.checkCancellation()
                    var pages = [page]
                    // More than one page may have arrived while disconnected.
                    // Refresh the entire retained window: missed edits/unsends
                    // can affect its oldest row, and live arrivals during an
                    // earlier cancelled recovery need not be contiguous. A live
                    // row that lands during this fetch, older than anything
                    // kept (an empty window admits any seq), moves the anchor
                    // down: fetch through it so no gap sits above it.
                    while retained != nil, page.hasMore,
                          let anchor = [overlap, self.oldestLoadedSeq].compactMap({ $0 }).min() {
                        guard let first = page.messages.compactMap(\.seq).min() else {
                            throw ConversationBackendError(code: -1, message: "History made no progress while reconnecting")
                        }
                        guard first > anchor else { break }
                        page = try await self.backend.history(beforeSeq: first, limit: self.pageSize)
                        try Task.checkCancellation()
                        guard let next = page.messages.compactMap(\.seq).min(), next < first else {
                            throw ConversationBackendError(code: -1, message: "History made no progress while reconnecting")
                        }
                        pages.append(page)
                    }
                    self.applyNewest(pages, retained: retained.map { self.recoveryBaseline ?? $0 })
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    attempt += 1
                    try? await self.clock.sleep(for: Self.backoff(attempt))
                }
            }
        }
    }

    private func applyNewest(_ pages: [ConversationHistoryPage], retained: [String: ConversationMessage]?) {
        guard let newest = pages.first else { return }
        // The page has what the notifications showed: its rows take their places.
        let notifiedTexts = dropNotified()
        var inserted: [String] = []
        let reset = retained.map { Self.historyWasReset(pages, retained: $0) } ?? false
        if reset {
            // Pages asked for against the stale window are meaningless now.
            olderGeneration += 1
            olderTask?.cancel()
            olderTask = nil
        }
        if let retained, !reset {
            // The oldest kept row: the reconnect snapshot's, or a live row
            // that landed below it while the pages were fetched (the fetch
            // loop read the same window synchronously before this call).
            let oldestRetained = [retained.values.compactMap(\.seq).min(), oldestLoadedSeq].compactMap { $0 }.min()
            for page in pages.reversed() {
                for message in page.messages {
                    // The last fetched page may extend before the kept window.
                    // Leave that history to its existing pager and scroll path.
                    if let oldestRetained, let seq = message.seq, seq < oldestRetained { continue }
                    // Current state changed after this fetch began: it wins
                    // over the snapshot, including a send acknowledged live.
                    var incoming = message
                    if retained[message.id] == nil, liveDuringRecovery.contains(message.id),
                       self.message(id: message.id) != nil {
                        continue
                    }
                    if let live = self.message(id: message.id), let kept = retained[message.id] {
                        // Local state is layered over the server's copy, not
                        // a newer revision of it: a URL card loaded here, a
                        // receipt (delivery only moves forward), and whatever
                        // a local action changed (a reaction, a poll vote or
                        // choice, an edit, an unsend), in flight or refused.
                        // Each holds back only its own fields; the page
                        // brings the rest. Anything else that changed since
                        // reconnect came live and is newer than the page.
                        var current = live
                        current.linkPreview = kept.linkPreview
                        current.delivery = kept.delivery
                        // A reaction is per participant: mine (pending or
                        // refused here) comes from the live row, and everyone
                        // else's from the page unless theirs changed live.
                        if current.reactions != kept.reactions {
                            current.reactions = kept.reactions
                            if !incoming.isUnsent {
                                let others = { (marks: [ConversationReactionMark]) in marks.filter { $0.participantID != self.meID } }
                                let othersChangedLive = others(live.reactions) != others(kept.reactions)
                                incoming.reactions = (othersChangedLive ? others(live.reactions) : others(incoming.reactions))
                                    + live.reactions.filter { $0.participantID == self.meID }
                            }
                        }
                        // upsert layers my unconfirmed votes and choices over
                        // the page's poll; a server poll that changed live
                        // since reconnect beats the page's.
                        if current.poll != kept.poll {
                            current.poll = kept.poll
                            if !incoming.isUnsent, let livePoll = polls.server[message.id],
                               livePoll != recoveryPollBaseline?[message.id] {
                                incoming.poll = livePoll
                            }
                        }
                        // upsert layers a pending edit back over the page's
                        // revision, and a refusal rolls back to that revision.
                        if pendingEdits[message.id] != nil {
                            current.text = kept.text
                            current.textRuns = kept.textRuns
                            current.mentions = kept.mentions
                            current.editedAt = kept.editedAt
                            current.editCount = kept.editCount
                        }
                        // An unsend here is final (merged keeps it); the page
                        // becomes the original Try Again acts on.
                        if unsendOriginals[message.id] != nil, live.isUnsent, !kept.isUnsent {
                            current.unsentAt = kept.unsentAt
                            current.text = kept.text
                            current.attachments = kept.attachments
                            current.reactions = kept.reactions
                            current.unsendFailed = kept.unsendFailed
                            if !incoming.isUnsent { unsendOriginals[message.id] = incoming }
                        }
                        if current != kept { continue }
                    }
                    if upsert(incoming), !notifiedTexts.contains(where: { Self.sameText($0, incoming) }) {
                        inserted.append(incoming.rowID)
                    }
                }
            }
            sortAndReindex()
            // The pager belongs to the oldest kept message, not the newest
            // fetched page. In particular, an in-flight older page still owns
            // its loading/retrying state and may land normally after this.
            if oldestRetained == nil {
                switch older {
                case .idle, .exhausted:
                    older = newest.hasMore ? .idle : .exhausted
                case .loading, .retrying: break
                }
            } else if older == .exhausted, let oldestRetained, let oldestPage = pages.last,
                      oldestPage.hasMore || oldestPage.messages.contains(where: { ($0.seq ?? oldestRetained) < oldestRetained }) {
                // An initially empty window may receive an isolated live row
                // before recovery is replaced. The previous exhausted marker
                // no longer proves there is no history before that row.
                older = .idle
            }
        } else if reset || !hasLoadedNewest {
            // A first load, or a backend whose history no longer holds the
            // kept window (restarted or reset): the fetched pages become the
            // transcript. Unsent local sends stay, and so do rows that arrived
            // live from the new history while it was fetched (they are newer).
            let kept = messages.filter { $0.seq == nil || liveDuringRecovery.contains($0.id) }
            messages = []
            indexByID = [:]
            for page in pages.reversed() {
                for message in page.messages where !liveDuringRecovery.contains(message.id) { upsert(message) }
            }
            for message in kept { upsert(message) }
            sortAndReindex()
            older = (pages.last ?? newest).hasMore ? .idle : .exhausted
        }
        hasLoadedNewest = true
        isShowingKeptTranscript = false
        recoveryBaseline = nil
        liveDuringRecovery = []
        recoveryPollBaseline = nil
        let buffered = bufferedLive
        bufferedLive = []
        for message in buffered { ingestBuffered(message) }
        notify(retained == nil || reset ? .reset : .live(insertedRowIDs: inserted, sentByMe: false))
        refreshReadState()
        scheduleTranscriptSave()
        if olderWanted { loadOlder() }
    }

    /// Whether recovered history no longer contains the kept window, as after
    /// a backend restart or reset. Its sequence went backwards below the
    /// newest kept row, or the fetch reached the kept range (or the start of
    /// history) without returning any kept row. The recovery loop fetches
    /// down to the oldest kept row unless history ends first, so a backend
    /// that still holds the window always returns some of it.
    private static func historyWasReset(_ pages: [ConversationHistoryPage], retained: [String: ConversationMessage]) -> Bool {
        guard let keptNewest = retained.values.compactMap(\.seq).max() else { return false }
        let fetched = pages.flatMap(\.messages)
        guard let fetchedNewest = fetched.compactMap(\.seq).max() else { return true }
        if fetchedNewest < keptNewest { return true }
        return !fetched.contains { retained[$0.id]?.seq != nil }
    }

    /// The lowest server sequence in the loaded window, if any.
    private var oldestLoadedSeq: Int? { messages.compactMap(\.seq).min() }

    /// Reads the page above the oldest loaded message ahead of the reader and holds it, so
    /// ``loadOlder()`` lands it with no wait once the reader is near the top. The transcript
    /// does not change: nothing above the reader grows until then. Safe to call on every scroll
    /// tick. A read that fails is not tried again here: ``loadOlder()`` reads the page, with its backoff.
    public func prefetchOlder() {
        guard hasLoadedNewest, older == .idle, let oldestSeq = messages.first(where: { $0.seq != nil })?.seq else { return }
        let generation = olderGeneration
        if let olderAhead, olderAhead.beforeSeq == oldestSeq, olderAhead.generation == generation { return }
        if let olderAheadRead, olderAheadRead.beforeSeq == oldestSeq, olderAheadRead.generation == generation { return }
        dropOlderAhead()
        let task = Task { [weak self] in
            let read = try? await self?.readOlder(beforeSeq: oldestSeq)
            guard let self, !Task.isCancelled, let reading = self.olderAheadRead,
                  reading.beforeSeq == oldestSeq, reading.generation == generation else { return }
            // A read that failed stays the read for this window, so a scroll does not ask
            // again on every tick: `loadOlder` reads it, with its backoff.
            guard let read, self.olderGeneration == generation else { return }
            self.olderAheadRead = nil
            self.olderAhead = OlderPageAhead(beforeSeq: oldestSeq, generation: generation, page: read.page, fromDevice: read.fromDevice)
        }
        olderAheadRead = (oldestSeq, generation, task)
    }

    /// Forgets the page read ahead and the read on its way.
    private func dropOlderAhead() {
        olderAhead = nil
        olderAheadRead?.task.cancel()
        olderAheadRead = nil
    }

    /// The page above `beforeSeq`: from the device's history when it holds it (the whole
    /// history of a synced conversation is there, so there is no wait), else from the server.
    private func readOlder(beforeSeq: Int) async throws -> (page: ConversationHistoryPage, fromDevice: Bool) {
        if let cache = transcriptCache, let key = transcriptCacheKey,
           let stored = await cache.olderStored(key, beforeSeq: beforeSeq, limit: pageSize),
           transcriptCache === cache, transcriptCacheKey == key {
            return (stored, true)
        }
        return (try await backend.history(beforeSeq: beforeSeq, limit: pageSize), false)
    }

    /// The page read ahead for this window (waiting for one on its way), else a read now.
    private func takeOlder(beforeSeq: Int, generation: Int) async throws -> (page: ConversationHistoryPage, fromDevice: Bool) {
        if let reading = olderAheadRead, reading.beforeSeq == beforeSeq, reading.generation == generation {
            await reading.task.value
        }
        if let ahead = olderAhead, ahead.beforeSeq == beforeSeq, ahead.generation == generation {
            olderAhead = nil
            return (ahead.page, ahead.fromDevice)
        }
        return try await readOlder(beforeSeq: beforeSeq)
    }

    /// Reads the server's copy of a page that landed from the device's history. An edit, a
    /// tapback or an unsend made while this phone was away is on the server only, and one that
    /// arrived for a message above the window was not kept (`ingestLive`). What differs is
    /// updated in place, and so in the device's history. A message that changed here since the
    /// page landed keeps that state: it is newer than this reply. A read that fails leaves the
    /// device's copy (a reconnect's recovery reads the window again).
    private func refreshOlder(_ landed: ConversationHistoryPage, beforeSeq: Int, generation: Int) {
        var baseline: [String: ConversationMessage] = [:]
        for message in landed.messages {
            if let index = indexByID[message.id] { baseline[message.id] = messages[index] }
        }
        guard !baseline.isEmpty else { return }
        let limit = max(pageSize, landed.messages.count)
        Task { [weak self] in
            guard let page = try? await self?.backend.history(beforeSeq: beforeSeq, limit: limit),
                  let self, !self.isStopped, self.olderGeneration == generation else { return }
            self.applyRefreshedOlder(page, baseline: baseline)
        }
    }

    private func applyRefreshedOlder(_ page: ConversationHistoryPage, baseline: [String: ConversationMessage]) {
        var changed = false
        for incoming in page.messages {
            guard let landed = baseline[incoming.id], !deletedMessageIDs.contains(incoming.id) else { continue }
            guard incoming != landed else { continue }
            // The same message, with bytes the device's history keeps none of (a video's poster,
            // a picture read this run): they show in its row, and nothing is stored again.
            // Before, the server's copy of such a message was dropped, and a video read from the
            // device's history never showed the poster this phone already held.
            let differs = ConversationHistoryDatabase.stored(incoming) != ConversationHistoryDatabase.stored(landed)
            guard differs || Self.bringsBytes(incoming, to: landed) else { continue }
            guard let index = indexByID[incoming.id] else {
                // It left the window since (a trim): the device's copy takes the server's.
                if differs, let transcriptCache, let transcriptCacheKey { transcriptCache.update(transcriptCacheKey, message: incoming) }
                continue
            }
            guard messages[index] == landed else { continue }
            upsert(incoming)
            if let index = indexByID[incoming.id], messages[index] != landed { changed = true }
        }
        guard changed else { return }
        notify(.live(insertedRowIDs: [], sentByMe: false))
        refreshReadState()
        scheduleTranscriptSave()
    }

    /// Whether `incoming` has an attachment's bytes, or a video's poster, that `landed` (the
    /// same message, as it landed) shows without.
    static func bringsBytes(_ incoming: ConversationMessage, to landed: ConversationMessage) -> Bool {
        guard incoming.attachments.count == landed.attachments.count else { return false }
        return zip(incoming.attachments, landed.attachments).contains { new, old in
            new.id == old.id && ((new.localData != nil && old.localData == nil) || (new.video?.poster != nil && old.video?.poster == nil))
        }
    }

    /// Lands the page above the oldest loaded message: the one read ahead
    /// (``prefetchOlder()``), else one read now, from the device's history when it holds the
    /// page and from the server when it does not. Safe to call on
    /// every scroll tick; it coalesces and retries with backoff on failure.
    public func loadOlder() {
        olderWanted = true
        // No server page yet (no network, or still connecting) but kept rows on screen: the
        // reader scrolls the history stored on this device.
        if !hasLoadedNewest, isShowingKeptTranscript { return loadOlderKept() }
        guard hasLoadedNewest else { return }
        switch older {
        case .loading, .retrying, .exhausted: return
        case .idle: break
        }
        guard let oldestSeq = messages.first(where: { $0.seq != nil })?.seq else {
            older = .exhausted
            notify(.older)
            return
        }
        older = .loading
        notify(.older)
        let generation = olderGeneration
        olderTask = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    let read = try await self.takeOlder(beforeSeq: oldestSeq, generation: generation)
                    guard self.olderGeneration == generation else { return }
                    self.applyOlder(read.page, expectedOldest: oldestSeq)
                    if read.fromDevice { self.refreshOlder(read.page, beforeSeq: oldestSeq, generation: generation) }
                    return
                } catch {
                    guard self.olderGeneration == generation else { return }
                    attempt += 1
                    self.older = .retrying(attempt: attempt)
                    self.notify(.older)
                    try? await self.clock.sleep(for: Self.backoff(attempt))
                    guard self.olderGeneration == generation else { return }
                    guard self.olderWanted else {
                        self.older = .idle
                        self.notify(.older)
                        return
                    }
                }
            }
        }
    }

    /// Pages the kept rows shown before the server's newest page from the device's history.
    /// When that page lands it replaces them (`applyNewest`'s first load), and the pager
    /// belongs to the server again.
    private func loadOlderKept() {
        switch older {
        case .loading, .retrying, .exhausted: return
        case .idle: break
        }
        guard let cache = transcriptCache, let key = transcriptCacheKey,
              let oldestSeq = messages.first(where: { $0.seq != nil })?.seq else { return }
        older = .loading
        notify(.older)
        let generation = olderGeneration
        olderTask = Task { [weak self] in
            let page = await cache.older(key, beforeSeq: oldestSeq, limit: self?.pageSize ?? Self.defaultPageSize)
            guard let self, self.olderGeneration == generation, !self.hasLoadedNewest, self.isShowingKeptTranscript,
                  self.transcriptCache === cache, self.transcriptCacheKey == key else { return }
            guard let page else {
                // A failed read: the next scroll asks again.
                self.older = .idle
                self.notify(.older)
                return
            }
            self.applyOlder(page, expectedOldest: oldestSeq)
        }
    }

    /// The reader left the top region; a failed fetch stops retrying.
    public func olderNoLongerWanted() {
        olderWanted = false
    }

    private func applyOlder(_ page: ConversationHistoryPage, expectedOldest: Int) {
        olderWanted = false
        var olderMessages: [ConversationMessage] = []
        for message in withKeptBytes(page.messages) where indexByID[message.id] == nil && !deletedMessageIDs.contains(message.id) {
            guard let seq = message.seq, seq < expectedOldest else { continue }
            olderMessages.append(message)
        }
        if !olderMessages.isEmpty { prependOlder(olderMessages) }
        // A recovery in flight may fetch these rows again: history, not a live
        // change, so its newer revision of them applies.
        if recoveryBaseline != nil {
            for message in olderMessages { recoveryBaseline?[message.id] = message }
        }
        older = page.hasMore ? .idle : .exhausted
        notify(.prepended)
        refreshReadState()
        // A server page joins the device's history (a device page is already there).
        scheduleTranscriptSave()
    }

    /// Puts an older page's messages in place. When every one of them goes
    /// in front of the loaded window in the order `sortAndReindex` gives (the
    /// window keeps that order), only the page is sorted and indexed and the
    /// loaded positions move as one: a page landing costs its own size, not
    /// the window's, however long the reader has scrolled. Otherwise the
    /// window sorts in full, as before.
    private func prependOlder(_ page: [ConversationMessage]) {
        let sorted = page.sorted { $0.seq! < $1.seq! }
        guard olderPageGoesInFront(sorted) else {
            messages.append(contentsOf: page)
            sortAndReindex()
            return
        }
        // Every loaded message stays as it is, after the page.
        changingMessages(from: 0, keepingLast: messages.count) { messages.insert(contentsOf: sorted, at: 0) }
        indexByID.shift(by: sorted.count)
        for (index, message) in sorted.enumerated() { indexByID[message.id] = index }
    }

    /// Whether `sortAndReindex` would put `page` (acknowledged, sorted by
    /// seq) in front of every loaded message: all of it is older than the
    /// oldest acknowledged message, and no failed send would move into it
    /// (one stays after the newest message stored when it failed, or after
    /// the messages sent before it).
    private func olderPageGoesInFront(_ page: [ConversationMessage]) -> Bool {
        guard let newest = page.last?.seq, let oldest = messages.first(where: { $0.seq != nil })?.seq, newest < oldest else { return false }
        let newestSentAt = page.lazy.map(\.sentAt).max() ?? .distantPast
        for index in messages.indices where messages[index].seq == nil {
            guard !messages[index].isScheduled, messages[index].delivery?.isFailed == true else { continue }
            if let anchor = failedAnchorSeq[messages[index].id] {
                if newest > anchor { return false }
            } else if newestSentAt > messages[index].sentAt {
                return false
            }
        }
        return true
    }

    /// Indices of the messages from `start` on that reply to one of `ids`
    /// (a reply below an older page whose quoted message just arrived).
    public func messageIndices(from start: Int, replyingTo ids: Set<String>) -> [Int] {
        guard !ids.isEmpty, start < messages.count else { return [] }
        var found: [Int] = []
        for index in max(0, start)..<messages.count {
            guard let target = messages[index].replyToID, ids.contains(target) else { continue }
            found.append(index)
        }
        return found
    }

    // MARK: Window bound

    /// Loaded-window size above which `trimOlderIfLarge()` trims, and how many
    /// acknowledged messages it keeps. Every update walks the whole window
    /// (run plan, rows, diff), so an unbounded window makes each arrival
    /// slower the longer a session scrolls through history.
    public static let windowTrimThreshold = 1500
    public static let windowKeepCount = 1000
    /// What a trim for a reader in history keeps beyond the reader's own message, on the side
    /// that goes (``boundWindow(readerIndex:preserving:)``): four pages.
    public static let windowReaderMargin = 200

    /// Drops loaded history above the newest `keepingNewest` acknowledged
    /// messages, for a reader resting at the bottom: those rows are far
    /// off screen and reload as pages when the reader scrolls back up.
    /// The cut moves up to keep, with everything below it: messages in
    /// `preserving` (message or row ids the UI holds open), the pending
    /// catch-up target and the unread backlog (so read state stays exact),
    /// polls with an unconfirmed vote or choice, and every message a kept
    /// message quotes. Unacknowledged messages (a failed send's text exists
    /// only here; Send Later rows) are never dropped. Returns whether
    /// anything was dropped (observers get `.reset`).
    @discardableResult
    public func trimOlder(keepingNewest keep: Int, preserving pinned: Set<String> = []) -> Bool {
        guard hasLoadedNewest, keep > 0 else { return false }
        switch older {
        case .loading, .retrying: return false
        case .idle, .exhausted: break
        }
        var ackedSeen = 0
        var cut = messages.count
        for index in messages.indices.reversed() where messages[index].seq != nil {
            ackedSeen += 1
            if ackedSeen == keep {
                cut = index
                break
            }
        }
        guard ackedSeen == keep, cut > 0 else { return false }
        // The catch-up arrow's target needs the window to reach its marker;
        // an unread backlog keeps its first unread so the count stays exact.
        for floorSeq in [catchUpMarker, unreadCount > 0 ? lastReadSeq : nil].compactMap({ $0 }) {
            guard let first = messages[..<cut].firstIndex(where: { ($0.seq ?? 0) > floorSeq }) else { continue }
            cut = max(0, first - 1)
        }
        if let held = messages[..<cut].firstIndex(where: { message in
            pinned.contains(message.id) || pinned.contains(message.rowID)
                || polls.pendingVotes[message.id]?.isEmpty == false
                || polls.pendingOptions[message.id]?.isEmpty == false
        }) {
            cut = held
        }
        // Keep every message a kept message quotes (and so everything below it).
        var scanned = messages.count
        while scanned > cut {
            let start = cut
            for index in start..<scanned {
                guard let target = messages[index].replyToID, let targetIndex = indexByID[target], targetIndex < cut else { continue }
                cut = targetIndex
            }
            scanned = start
        }
        // Never drop an unacknowledged message (a failed send's text exists only here).
        if let firstLocal = messages[..<cut].firstIndex(where: { $0.seq == nil }) {
            cut = firstLocal
        }
        guard cut > 0 else { return false }
        for message in messages[..<cut] {
            polls.server[message.id] = nil
            // Only a refused vote that is there: every write to `pollFailures` counts as a change
            // to the whole transcript, and one per dropped message filled the journal, so the
            // rows and the device's history took the trim for a change to every message.
            if pollFailures[message.id] != nil { pollFailures[message.id] = nil }
        }
        // The messages that stay are as they were.
        changingMessages(from: 0, keepingLast: messages.count - cut) { messages.removeFirst(cut) }
        indexByID.removeAll(keepingCapacity: true)
        for (index, message) in messages.enumerated() {
            indexByID[message.id] = index
        }
        older = .idle
        olderWanted = false
        notify(.reset)
        refreshReadState()
        return true
    }

    /// `trimOlder(keepingNewest: windowKeepCount)` once the window exceeds
    /// `windowTrimThreshold` (the gap keeps a reader moving near the bottom
    /// from trimming and refetching repeatedly).
    @discardableResult
    public func trimOlderIfLarge(preserving pinned: Set<String> = []) -> Bool {
        guard messages.count > Self.windowTrimThreshold else { return false }
        return trimOlder(keepingNewest: Self.windowKeepCount, preserving: pinned)
    }

    // MARK: Window bound, the newer side

    /// Whether the window holds the conversation's newest message. False for a reader far up in
    /// history, after ``trimNewer(keepingOldest:preserving:)`` let the newest side go: the
    /// messages below the window are on the device (and the server), and come back a page at a
    /// time (``loadNewer()``) or at once (``showNewest()``).
    public private(set) var isAtNewest = true
    /// The conversation's newest acknowledged messages, oldest first, kept aside while the
    /// window is away from them: what arrives live joins them, and ``showNewest()`` shows them
    /// with no read. Empty while ``isAtNewest``.
    private var newestKept: [ConversationMessage] = []
    /// Messages a window row quotes that the window left behind when it came back to the newest
    /// messages (``showNewest()``): a reply sent from far up in history keeps its quote. Replaced
    /// on every such return, so it never holds more than one window's replies ask for.
    private var quotedAside: [String: ConversationMessage] = [:]
    /// The server's Send Later list held a row the window, away from the newest messages, did
    /// not take.
    var scheduledRowsWait = false
    /// How many of the newest messages stay in memory beside a window that is away from them.
    public static let newestKeptCount = 100
    /// A page below the window is on its way.
    public private(set) var isLoadingNewer = false
    private var newerTask: Task<Void, Never>?
    private var newerGeneration = 0

    /// The conversation's newest messages in memory: the window while it holds them, else the
    /// ones kept aside. What a list preview, an alert or the unread count reads.
    public var newestLoaded: [ConversationMessage] { isAtNewest ? messages : newestKept }

    /// Who is typing, for the transcript: nobody while the window is away from the newest
    /// messages (the typing bubble belongs under the newest one).
    public var transcriptTypingParticipantIDs: [String] { isAtNewest ? typingParticipantIDs : [] }

    /// Drops the window's newest side down to its oldest `keepingOldest` messages, for a reader
    /// far up in history: those rows are far below the screen, are stored on the device first,
    /// and page back in as the reader comes down. Nothing is dropped while the newest side
    /// holds a row that exists only here (a send not yet acknowledged, a Send Later row, a poll
    /// with an unconfirmed vote) or one in `preserving`. Returns whether anything was dropped
    /// (observers get `.reset`).
    @discardableResult
    public func trimNewer(keepingOldest keep: Int, preserving pinned: Set<String> = []) -> Bool {
        guard hasLoadedNewest, keep > 0, messages.count > keep, !isLoadingNewer, recoveryBaseline == nil else { return false }
        let dropped = Array(messages[keep...])
        guard messages[keep - 1].seq != nil, !dropped.contains(where: { message in
            message.seq == nil || message.isScheduled || pinned.contains(message.id) || pinned.contains(message.rowID)
                || polls.pendingVotes[message.id]?.isEmpty == false
                || polls.pendingOptions[message.id]?.isEmpty == false
        }) else { return false }
        // What leaves memory is on the device first (a read of it waits for this write).
        saveTranscript()
        if isAtNewest {
            newestKept = Array(dropped.suffix(Self.newestKeptCount))
            isAtNewest = false
        }
        for message in dropped {
            polls.server[message.id] = nil
            // Only a refused vote that is there (see `trimOlder`).
            if pollFailures[message.id] != nil { pollFailures[message.id] = nil }
            indexByID[message.id] = nil
        }
        changingMessages(from: keep) { messages.removeLast(dropped.count) }
        notify(.reset)
        refreshReadState()
        return true
    }

    /// Bounds a window larger than `windowTrimThreshold` to `windowKeepCount` messages around
    /// the reader, who reads the message at `readerIndex`: the side farther from them goes
    /// (the newest side for a reader in the window's upper half, else the oldest). The gap
    /// between the two numbers keeps a reader moving through history from trimming and
    /// reading back on every page.
    ///
    /// The reader's own message and `windowReaderMargin` more beyond it always stay. A window
    /// can pass twice `windowKeepCount` (a trim is refused while a Send Later row or an unsent
    /// send sits at the bottom, or a reply bar is open), and there the half the reader is not
    /// in is more than `windowKeepCount` messages away from an edge: keeping that many alone
    /// would drop the rows on screen.
    @discardableResult
    public func boundWindow(readerIndex: Int, preserving pinned: Set<String> = []) -> Bool {
        guard messages.count > Self.windowTrimThreshold else { return false }
        if readerIndex < messages.count - readerIndex {
            return trimNewer(keepingOldest: max(Self.windowKeepCount, readerIndex + 1 + Self.windowReaderMargin), preserving: pinned)
        }
        return trimOlder(keepingNewest: max(Self.windowKeepCount, messages.count - readerIndex + Self.windowReaderMargin), preserving: pinned)
    }

    /// Requests the page below the window's newest message, for a reader coming back down.
    /// Safe to call on every scroll tick. The page comes from the device's history; from the
    /// server when the device does not hold it.
    public func loadNewer() {
        guard hasLoadedNewest, !isAtNewest, !isLoadingNewer,
              let newestSeq = messages.last(where: { $0.seq != nil })?.seq else { return }
        isLoadingNewer = true
        let generation = newerGeneration
        let cache = transcriptCache, key = transcriptCacheKey, limit = pageSize
        // The last number below the newest messages kept aside: nothing to look for above it.
        let ceiling = (newestKept.first?.seq ?? 0) - 1
        newerTask = Task { [weak self] in
            var page: [ConversationMessage] = []
            if let cache, let key { page = await cache.newer(key, afterSeq: newestSeq, limit: limit) ?? [] }
            var attempt = 0
            var upper = newestSeq + limit
            while page.isEmpty {
                guard let self, self.newerGeneration == generation else { return }
                do {
                    // The server pages downward only: the page that ends `limit` numbers above
                    // the window starts at or below the window's newest message (numbers are
                    // whole), so what it holds above that message continues the window.
                    let served = try await self.backend.history(beforeSeq: upper + 1, limit: limit)
                    page = served.messages.filter { ($0.seq ?? 0) > newestSeq }
                    // A stretch of numbers the server no longer holds: the page above it
                    // continues the window (joining the newest messages here would skip
                    // whatever lies between).
                    guard page.isEmpty, upper < ceiling else { break }
                    upper += limit
                    attempt = 0
                } catch {
                    attempt += 1
                    guard attempt <= 4 else {
                        // Not read: the window stays where it is, and the next scroll asks again.
                        self.isLoadingNewer = false
                        return
                    }
                    try? await self.clock.sleep(for: Self.backoff(attempt))
                }
            }
            guard let self, self.newerGeneration == generation else { return }
            self.applyNewer(page, after: newestSeq)
        }
    }

    private func applyNewer(_ page: [ConversationMessage], after newestSeq: Int) {
        isLoadingNewer = false
        guard !isAtNewest else { return }
        var added: [ConversationMessage] = []
        for message in withKeptBytes(page).sorted(by: { ($0.seq ?? 0) < ($1.seq ?? 0) }) {
            guard let seq = message.seq, seq > newestSeq, !message.isScheduled, indexByID[message.id] == nil,
                  !deletedMessageIDs.contains(message.id) else { continue }
            added.append(absorbPoll(message))
        }
        // The page reached the newest messages kept aside (or nothing lies below the window):
        // they join it, and the window holds the newest message again.
        let reached = added.last?.seq ?? newestSeq
        if added.isEmpty || newestKept.isEmpty || reached + 1 >= (newestKept.first?.seq ?? 0) {
            for message in newestKept where (message.seq ?? 0) > reached && indexByID[message.id] == nil
                && !deletedMessageIDs.contains(message.id) {
                added.append(absorbPoll(message))
            }
            newestKept = []
            isAtNewest = true
        }
        let reachedNewest = isAtNewest
        let start = messages.count
        let localRowsAtEnd = messages.last?.seq == nil && !messages.isEmpty
        changingMessages(from: localRowsAtEnd ? 0 : start) { messages.append(contentsOf: added) }
        for (offset, message) in added.enumerated() { indexByID[message.id] = start + offset }
        // A Send Later row made meanwhile sits after the acknowledged messages.
        if localRowsAtEnd { sortAndReindex() }
        notify(.appended)
        refreshReadState()
        // A server page joins the device's history (a device page is already there).
        scheduleTranscriptSave()
        if reachedNewest { showWaitingScheduledRows() }
    }

    /// Send Later rows the server listed while the window was away from the newest messages
    /// (``refreshScheduled()`` left them out) are asked for again now that it is back.
    private func showWaitingScheduledRows() {
        guard scheduledRowsWait else { return }
        scheduledRowsWait = false
        refreshScheduled()
    }

    /// Brings the window back to the conversation's newest messages at once, for a reader who
    /// jumps to the bottom or sends: the ones kept aside become the window (the rows above
    /// reload as pages). Returns whether the window changed (observers get `.reset`).
    ///
    /// `quoting` is the message a row about to be added answers (a reply being sent): it is
    /// kept for that row's quote with what the returning rows quote (``quoted(id:)``).
    @discardableResult
    public func showNewest(quoting: String? = nil) -> Bool {
        guard hasLoadedNewest, !isAtNewest else { return false }
        saveTranscript()
        newerGeneration += 1
        newerTask?.cancel()
        newerTask = nil
        isLoadingNewer = false
        olderGeneration += 1
        olderTask?.cancel()
        olderTask = nil
        olderWanted = false
        older = .idle
        // Rows that exist only here stay: an unsent or failed send, a Send Later row.
        let local = messages.filter { $0.seq == nil || $0.isScheduled }
        // What the rows that stay quote, read from the window before it goes.
        var quotes: [String: ConversationMessage] = [:]
        let staying = Set(newestKept.map(\.id))
        func keepQuoted(from start: String?) {
            var next = start
            // A chain of replies is short; the bound stops a cycle in bad data.
            for _ in 0..<64 {
                guard let id = next, !staying.contains(id), quotes[id] == nil,
                      let target = self.message(id: id) ?? quotedAside[id] else { break }
                if target.seq != nil, !target.isScheduled { quotes[id] = target }
                next = target.replyToID
            }
        }
        for message in newestKept + local { keepQuoted(from: message.replyToID) }
        keepQuoted(from: quoting)
        quotedAside = quotes
        for message in messages where message.seq != nil && !message.isScheduled {
            polls.server[message.id] = nil
            pollFailures[message.id] = nil
        }
        // The server's poll is recorded again for the rows that come back (`absorbPoll`).
        messages = newestKept.map { absorbPoll($0) } + local
        newestKept = []
        isAtNewest = true
        sortAndReindex()
        notify(.reset)
        refreshReadState()
        showWaitingScheduledRows()
        return true
    }

    /// A live message below a window that is away from the newest messages: a new one joins the
    /// ones kept aside, a change to one of them applies there, and a change to a message
    /// between the two goes to the device's history, where the page that brings it back reads it.
    private func ingestBelowWindow(_ incoming: ConversationMessage) {
        guard !deletedMessageIDs.contains(incoming.id), let seq = incoming.seq, !incoming.isScheduled else { return }
        var isNew = false
        if let index = newestKept.lastIndex(where: { $0.id == incoming.id }) {
            newestKept[index] = merged(existing: newestKept[index], incoming: incoming)
        } else if seq > (newestKept.last?.seq ?? 0) {
            newestKept.append(incoming)
            isNew = true
            // Trimmed in steps, so a long burst does not shift the array on every arrival.
            if newestKept.count > Self.newestKeptCount * 2 { newestKept.removeFirst(newestKept.count - Self.newestKeptCount) }
        } else if let transcriptCache, let transcriptCacheKey {
            transcriptCache.update(transcriptCacheKey, message: incoming)
        }
        if isNew, incoming.senderID != meID, typingParticipantIDs.contains(incoming.senderID) {
            clearTyping(incoming.senderID, notify: false)
        }
        scheduleTranscriptSave()
        refreshReadState()
        // No row changed; whoever follows the newest message (a list preview) reads it again.
        notify(.readState)
    }

    /// After a reconnect that missed events, with the window away from the newest messages:
    /// the newest page replaces the ones kept aside.
    private func refreshNewestKept() {
        newestTask = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    let page = try await self.backend.history(beforeSeq: nil, limit: self.pageSize)
                    try Task.checkCancellation()
                    guard !self.isAtNewest else { return self.loadNewest(rebase: true) }
                    let windowNewest = self.messages.last(where: { $0.seq != nil })?.seq ?? 0
                    let fresh = page.messages.filter { message in
                        (message.seq ?? 0) > windowNewest && !message.isScheduled && !self.deletedMessageIDs.contains(message.id)
                    }.sorted { ($0.seq ?? 0) < ($1.seq ?? 0) }
                    if !fresh.isEmpty { self.newestKept = Array(fresh.suffix(Self.newestKeptCount * 2)) }
                    self.scheduleTranscriptSave()
                    self.refreshReadState()
                    self.notify(.readState)
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    attempt += 1
                    try? await self.clock.sleep(for: Self.backoff(attempt))
                }
            }
        }
    }

    static func backoff(_ attempt: Int) -> Duration {
        .milliseconds(min(8000, 500 * (1 << min(attempt, 4))))
    }

    // MARK: Sending

    /// Appends the optimistic row at once, then uploads and sends.
    @discardableResult
    public func send(
        text: String,
        images: [(data: Data, width: Int, height: Int, mimeType: String)] = [],
        replyToID: String? = nil,
        mentions: [ConversationMention] = [],
        textRuns: [ConversationTextRun] = [],
        linkPreview: ConversationLinkPreview? = nil,
        effect: ConversationMessageEffect? = nil,
        files: [ConversationPendingFile] = []
    ) -> String? {
        // A row from a notification has no id the service knows: nothing can quote it.
        let replyToID = replyToID.flatMap { notifiedRowIDs.contains($0) ? nil : $0 }
        let (trimmed, runs) = ConversationRichText.trimmed(text, runs: textRuns)
        guard (!trimmed.isEmpty || !images.isEmpty || !files.isEmpty), let meID else { return nil }
        // No room in the outbox: nothing is sent or shown, and the caller keeps the message.
        let mediaBytes = images.reduce(0) { $0 + $1.data.count } + files.reduce(0) { $0 + $1.data.count }
        guard sendRefusal(mediaBytes: mediaBytes) == nil else { return nil }
        // A send lands under the newest message: a window away from it comes back first.
        showNewest(quoting: replyToID)
        let leading = text.prefix { $0.isWhitespace || $0.isNewline }.utf16.count
        let clientID = makeClientMessageID()
        let attachments = images.enumerated().map { offset, image in
            ConversationAttachment(
                id: "local:\(clientID):\(offset)",
                kind: .image,
                width: image.width,
                height: image.height,
                url: nil,
                localData: image.data,
                mimeType: image.mimeType
            )
        } + files.enumerated().map { offset, file in
            ConversationAttachment(
                id: "local:\(clientID):file:\(offset)",
                kind: file.video == nil ? .file : .video,
                width: file.video?.width ?? 0,
                height: file.video?.height ?? 0,
                url: nil,
                localData: file.data,
                file: file.info,
                video: file.video
            )
        }
        let pending = ConversationMessage(
            id: "local:\(clientID)",
            seq: nil,
            clientMessageID: clientID,
            senderID: meID,
            sentAt: Date(),
            text: trimmed,
            replyToID: replyToID,
            attachments: attachments,
            delivery: .sending,
            mentions: ConversationMentionEditing.trimmed(mentions, removedPrefix: leading, textLength: trimmed.utf16.count),
            textRuns: runs,
            linkPreview: linkPreview,
            effect: effect
        )
        upsert(pending)
        sortAndReindexAfterAppend()
        notify(.live(insertedRowIDs: [pending.rowID], sentByMe: true))
        setLocalTyping(false)
        transmit(clientID: clientID, images: images, files: files)
        return pending.rowID
    }

    /// Why a new message with `mediaBytes` of attachments would not be taken now
    /// (``ConversationSendOutbox/refusal(messages:mediaBytes:)``), or nil. `messages`: how many
    /// rows it is sent as (text with a recording is two). A composer asks before it
    /// clears, so a refused message stays in it; ``send(text:images:replyToID:mentions:textRuns:linkPreview:effect:files:)``
    /// and the other sends return nil for one.
    public func sendRefusal(mediaBytes: Int, messages: Int = 1) -> ConversationSendRefusal? {
        sendOutbox?.refusal(messages: messages, mediaBytes: mediaBytes)
    }

    /// Re-sends a failed message with the same client id (server dedupes).
    public func retry(rowID: String) {
        // Try Again is a send made now: a window away from the newest messages comes back first.
        showNewest()
        if message(rowID: rowID)?.isScheduled == true { return retryScheduled(rowID: rowID) }
        guard let message = message(rowID: rowID), message.delivery?.isFailed == true,
              let clientID = message.clientMessageID,
              let index = indexByID[message.id] else { return }
        messages[index].delivery = .sending
        // Try Again is a send made now: the row leaves its failed place for
        // the bottom, with the other sends in flight.
        messages[index].sentAt = Date()
        failedAnchorSeq[message.id] = nil
        sortAndReindex()
        notify(.live(insertedRowIDs: [], sentByMe: true))
        transmitAgain(message, clientID: clientID)
    }

    /// Sends a message that waits for the link (``ConversationDelivery/waiting(_:)``) again, under
    /// its own client id, so the service answers a copy it already has with that copy. The outbox
    /// asks for it (``ConversationSendOutbox``); a row not waiting is left alone (one attempt at a
    /// time). Returns false when there is no such row.
    @discardableResult
    public func resend(clientID: String) -> Bool {
        guard let index = messages.firstIndex(where: { $0.clientMessageID == clientID && $0.seq == nil && !$0.isScheduled }) else {
            return false
        }
        let message = messages[index]
        guard message.delivery?.isWaiting == true else { return true }
        changingMessages(from: index) { messages[index].delivery = .sending }
        notify(.live(insertedRowIDs: [], sentByMe: false))
        transmitAgain(message, clientID: clientID)
        return true
    }

    /// Sends `message` again from the bytes this device holds.
    private func transmitAgain(_ message: ConversationMessage, clientID: String) {
        let images = message.attachments.compactMap { attachment -> (data: Data, width: Int, height: Int, mimeType: String)? in
            guard attachment.kind == .image, let data = attachment.localData else { return nil }
            // The type it was first sent as (kept with the row, and on disk with an unsent one).
            return (data, attachment.width, attachment.height, attachment.mimeType ?? "image/jpeg")
        }
        let audio = message.audioAttachment.flatMap { attachment -> PendingAudio? in
            guard let data = attachment.localData, let info = attachment.audio else { return nil }
            return PendingAudio(data: data, mimeType: Self.audioMimeType(data), info: info)
        }
        // Documents and videos, in the order they were sent (the store puts both after the photos).
        let files = message.attachments.filter { $0.kind == .file || $0.kind == .video }.compactMap { attachment -> ConversationPendingFile? in
            guard let data = attachment.localData, let info = attachment.file else { return nil }
            return ConversationPendingFile(data: data, info: info, video: attachment.kind == .video ? attachment.video : nil)
        }
        transmit(clientID: clientID, images: message.audioAttachment == nil ? images : [], audio: audio, files: files)
    }

    /// What an unsent message shows now, as its outbox decided (a wait that ran out, a link back):
    /// ``ConversationDelivery/waiting(_:)``, ``ConversationDelivery/sending`` or
    /// ``ConversationDelivery/failed(_:)`` (Not Delivered). A row the service already has is left alone.
    public func setUnsentDelivery(clientID: String, _ delivery: ConversationDelivery) {
        if case let .failed(reason) = delivery { return markFailed(clientID: clientID, reason: reason) }
        guard let index = messages.firstIndex(where: { $0.clientMessageID == clientID }),
              messages[index].seq == nil, messages[index].delivery != delivery else { return }
        let wasFailed = messages[index].delivery?.isFailed == true
        changingMessages(from: index) { messages[index].delivery = delivery }
        if wasFailed {
            failedAnchorSeq[messages[index].id] = nil
            sortAndReindex()
        }
        notify(.live(insertedRowIDs: [], sentByMe: false))
    }

    /// Unsent messages of another store for the same conversation (a new link's): they show here as
    /// they were (Not Delivered stays so; anything else waits, saying `waiting`), and their outbox
    /// sends them from here under their own client ids.
    public func adoptUnsent(_ unsent: [ConversationMessage], waiting: String) {
        var inserted: [String] = []
        for var message in unsent where message.seq == nil && message.clientMessageID != nil && !message.isScheduled {
            if message.delivery?.isFailed != true { message.delivery = .waiting(waiting) }
            if upsert(message) { inserted.append(message.rowID) }
        }
        guard !inserted.isEmpty else { return }
        sortAndReindex()
        notify(.live(insertedRowIDs: inserted, sentByMe: false))
    }

    /// Removes a failed local send (never acknowledged by the server).
    public func discardFailed(rowID: String) {
        if message(rowID: rowID)?.isScheduled == true { return cancelScheduled(rowID: rowID) }
        guard let message = message(rowID: rowID), message.seq == nil, message.delivery?.isFailed == true else { return }
        deleteLocally(rowIDs: [rowID])
    }

    /// Delete for me (select mode's trash, a failed send's Delete): the rows
    /// leave this device's transcript for good; nothing is sent. A send still
    /// in flight is dropped when its ack arrives.
    public func deleteLocally(rowIDs: Set<String>) {
        let doomed = messages.filter { rowIDs.contains($0.rowID) }
        guard !doomed.isEmpty else { return }
        for message in doomed {
            deletedMessageIDs.insert(message.id)
            if let clientID = message.clientMessageID {
                deletedClientIDs.insert(clientID)
                if message.seq == nil { sendOutbox?.dropped(clientID: clientID) }
            }
            failedAnchorSeq[message.id] = nil
            unsendOriginals[message.id] = nil
            pendingEdits[message.id] = nil
        }
        messages.removeAll { rowIDs.contains($0.rowID) }
        sortAndReindex()
        notify(.live(insertedRowIDs: [], sentByMe: false))
    }

    private var deletedMessageIDs: Set<String> = []
    private var deletedClientIDs: Set<String> = []

    /// The previous send's work; each send waits for it so the server numbers
    /// messages in the order they were sent (it assigns seq on arrival).
    private var sendTail: Task<Void, Never>?
    /// For each failed send, the newest stored seq when it failed.
    private var failedAnchorSeq: [String: Int] = [:]

    private func transmit(clientID: String, images: [(data: Data, width: Int, height: Int, mimeType: String)], audio: PendingAudio? = nil, files: [ConversationPendingFile] = []) {
        sendOutbox?.willSend(clientID: clientID)
        // The backend and outbox of the moment it was sent: after ``rebind(to:)`` a send queued
        // behind another still goes to the backend it was handed to (closed: it fails, and the
        // outbox that took it decides whether it waits), never half on one and half on the next.
        let backend = backend
        let outbox = sendOutbox
        let previous = sendTail
        sendTail = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            do {
                var attachmentIDs: [String] = []
                if let audio {
                    let uploaded = try await backend.uploadAudio(audio.data, mimeType: audio.mimeType, info: audio.info)
                    attachmentIDs.append(uploaded.id)
                }
                for image in images {
                    let uploaded = try await backend.uploadImage(image.data, mimeType: image.mimeType)
                    attachmentIDs.append(uploaded.id)
                }
                for file in files {
                    let uploaded = if let video = file.video {
                        try await backend.uploadVideo(file.data, info: file.info, video: video)
                    } else {
                        try await backend.uploadFile(file.data, info: file.info)
                    }
                    attachmentIDs.append(uploaded.id)
                }
                guard let current = self.message(id: "local:\(clientID)") ?? self.messages.first(where: { $0.clientMessageID == clientID }) else { return }
                let draft = ConversationOutgoingDraft(
                    clientMessageID: clientID,
                    text: current.text,
                    replyToID: current.replyToID,
                    attachmentIDs: attachmentIDs,
                    mentions: current.mentions,
                    textRuns: current.textRuns,
                    effect: current.effect,
                    poll: current.poll.map { ConversationPollDraft(question: $0.question, options: $0.options.map(\.text)) }
                )
                var acked = try await backend.send(draft)
                if acked.delivery == nil { acked.delivery = .sent }
                // The service has it (a queued send too): the outbox is done with it.
                outbox?.delivered(clientID: clientID)
                if self.upsert(acked) { self.sortAndReindex() }
                self.notify(.live(insertedRowIDs: [], sentByMe: true))
                // Sending reads the conversation (the service moves the marker too).
                if let seq = acked.seq, seq > self.lastReadSeq {
                    self.lastReadSeq = seq
                    self.refreshReadState()
                }
            } catch {
                // A dropped link is not a refusal: the outbox may keep the message waiting.
                let delivery = outbox?.sendFailed(clientID: clientID, error: error) ?? .failed(String(describing: error))
                self.setUnsentDelivery(clientID: clientID, delivery)
            }
        }
    }

    private func markFailed(clientID: String, reason: String) {
        guard let index = messages.firstIndex(where: { $0.clientMessageID == clientID }),
              messages[index].seq == nil else { return }
        changingMessages(from: index) { messages[index].delivery = .failed(reason) }
        failedAnchorSeq[messages[index].id] = messages.last { $0.seq != nil }?.seq ?? 0
        notify(.live(insertedRowIDs: [], sentByMe: true))
    }

    // MARK: Audio messages

    struct PendingAudio: Sendable {
        var data: Data
        var mimeType: String
        var info: ConversationAudioInfo
    }

    static func audioMimeType(_ data: Data) -> String {
        data.prefix(4) == Data("RIFF".utf8) ? "audio/wav" : "audio/mp4"
    }

    /// Sends a recorded audio message (alone, as Messages does). The row
    /// appears at once with the local recording, so it plays before upload.
    @discardableResult
    public func sendAudio(data: Data, info: ConversationAudioInfo, replyToID: String? = nil) -> String? {
        guard let meID, !data.isEmpty, sendRefusal(mediaBytes: data.count) == nil else { return nil }
        // A send lands under the newest message: a window away from it comes back first.
        showNewest(quoting: replyToID)
        let clientID = makeClientMessageID()
        var localInfo = info
        localInfo.expiresAt = nil
        let attachment = ConversationAttachment(
            id: "local:\(clientID):audio",
            kind: .audio,
            width: 0,
            height: 0,
            url: nil,
            localData: data,
            audio: localInfo
        )
        let pending = ConversationMessage(
            id: "local:\(clientID)",
            seq: nil,
            clientMessageID: clientID,
            senderID: meID,
            sentAt: Date(),
            text: "",
            replyToID: replyToID,
            attachments: [attachment],
            delivery: .sending
        )
        upsert(pending)
        sortAndReindex()
        notify(.live(insertedRowIDs: [pending.rowID], sentByMe: true))
        setLocalTyping(false)
        transmit(clientID: clientID, images: [], audio: PendingAudio(data: data, mimeType: Self.audioMimeType(data), info: info))
        return pending.rowID
    }

    /// Keep: the recording no longer expires on this device.
    public func keepAudio(messageID: String) {
        guard let index = indexByID[messageID],
              let offset = messages[index].attachments.firstIndex(where: { $0.kind == .audio }) else { return }
        messages[index].attachments[offset].audio?.isKept = true
        messages[index].attachments[offset].audio?.expiresAt = nil
        notify(.live(insertedRowIDs: [], sentByMe: false))
        guard messages[index].seq != nil else { return }
        Task { [weak self] in
            guard let self else { return }
            if let updated = try? await self.backend.keepAudio(messageID: messageID) {
                self.applyAnswer(updated)
                self.notify(.live(insertedRowIDs: [], sentByMe: false))
            }
        }
    }

    /// The quietly delivered message of mine that still offers Notify
    /// Anyway: the newest one, while its recipient stays silenced.
    public var notifyAnywayMessage: ConversationMessage? {
        guard info?.silencedRecipient != nil,
              let newest = messages.last(where: { $0.senderID == meID && $0.seq != nil && !$0.isUnsent && !$0.isSystemEvent }),
              newest.deliveredQuietly, !newest.notifiedAnyway, !(newest.delivery.map(Self.isRead) ?? false) else { return nil }
        return newest
    }

    private static func isRead(_ delivery: ConversationDelivery) -> Bool {
        if case .read = delivery { return true }
        return false
    }

    /// Notify Anyway: the button leaves at once; it comes back if the
    /// backend refuses.
    public func notifyAnyway(messageID: String) {
        guard let index = indexByID[messageID], messages[index].deliveredQuietly, !messages[index].notifiedAnyway else { return }
        messages[index].notifiedAnyway = true
        notify(.live(insertedRowIDs: [], sentByMe: false))
        Task { [weak self] in
            guard let self else { return }
            do {
                let updated = try await self.backend.notifyAnyway(messageID: messageID)
                self.applyAnswer(updated)
            } catch {
                guard let index = self.indexByID[messageID] else { return }
                self.messages[index].notifiedAnyway = false
            }
            self.notify(.live(insertedRowIDs: [], sentByMe: false))
        }
    }

    /// The reader listened to someone's audio message to the end.
    public func audioPlayed(messageID: String) {
        guard let message = message(id: messageID), message.seq != nil, message.senderID != meID,
              message.audioAttachment?.audio?.isKept != true else { return }
        Task { [backend] in await backend.audioPlayed(messageID: messageID) }
    }

    // MARK: Link previews

    /// Composer preview for a URL being typed, fetched through the backend.
    public func fetchLinkPreview(for url: URL) async -> ConversationLinkPreview? {
        try? await backend.linkPreview(for: url)
    }

    /// Tap to Load Preview: fetches the card for a message from an unknown sender.
    public func loadLinkPreview(messageID: String) {
        guard let index = indexByID[messageID], let preview = messages[index].linkPreview, preview.state == .tapToLoad else { return }
        messages[index].linkPreview?.state = .loading
        notify(.live(insertedRowIDs: [], sentByMe: false))
        Task { [weak self] in
            guard let self else { return }
            let loaded = try? await self.backend.linkPreview(for: preview.url)
            guard let index = self.indexByID[messageID] else { return }
            var result = loaded ?? ConversationLinkPreview(url: preview.url)
            result.state = .loaded
            self.messages[index].linkPreview = result
            self.notify(.live(insertedRowIDs: [], sentByMe: false))
        }
    }

    // MARK: Reactions, typing, read

    public func react(messageID: String, reaction: ConversationReaction?) {
        guard let meID, let index = indexByID[messageID] else { return }
        var message = messages[index]
        message.reactions.removeAll { $0.participantID == meID }
        if let reaction {
            message.reactions.append(ConversationReactionMark(participantID: meID, reaction: reaction))
            reactionRecents.record(reaction)
        }
        changingMessages(from: index) { messages[index] = message }
        notify(.live(insertedRowIDs: [], sentByMe: true))
        Task { [weak self] in
            guard let self else { return }
            if let updated = try? await self.backend.react(messageID: messageID, reaction: reaction) {
                self.applyAnswer(updated)
                self.notify(.live(insertedRowIDs: [], sentByMe: false))
            }
        }
    }

    /// Messages lets you edit your own message for 15 minutes after sending,
    /// up to five times.
    public static let editWindow: TimeInterval = 15 * 60
    public static let maxEdits = 5

    public func canEdit(_ message: ConversationMessage, now: Date = Date()) -> Bool {
        message.senderID == meID && message.seq != nil && message.attachments.isEmpty && message.poll == nil && !message.isNotice
            && message.editCount < Self.maxEdits && now.timeIntervalSince(message.sentAt) < Self.editWindow
    }

    /// Applies the edit at once; reverts if the backend refuses it.
    /// `textRuns` are the edited text's formatting; omitting them clears it.
    /// Mentions survive only where their text is unchanged.
    public func edit(messageID: String, text: String, textRuns: [ConversationTextRun] = []) {
        let (trimmed, runs) = ConversationRichText.trimmed(text, runs: textRuns)
        guard !trimmed.isEmpty, let index = indexByID[messageID],
              messages[index].text != trimmed || messages[index].textRuns != runs,
              canEdit(messages[index]) else { return }
        nextEditToken += 1
        let token = nextEditToken
        // A second edit before the first is confirmed keeps the server copy
        // as its base, not the first edit's optimistic text.
        pendingEdits[messageID] = PendingEdit(
            token: token, text: trimmed, textRuns: runs, editedAt: Date(),
            editCount: messages[index].editCount + 1,
            base: pendingEdits[messageID]?.base ?? messages[index]
        )
        changingMessages(from: index) { layerPendingEdit(at: index) }
        notify(.live(insertedRowIDs: [], sentByMe: false))
        Task { [weak self] in
            guard let self else { return }
            do {
                let updated = try await self.backend.edit(messageID: messageID, text: trimmed, textRuns: runs)
                if self.pendingEdits[messageID]?.token == token { self.pendingEdits[messageID] = nil }
                self.applyAnswer(updated)
            } catch {
                // A later edit owns the row now; its own reply settles it.
                guard let pending = self.pendingEdits[messageID], pending.token == token else { return }
                self.pendingEdits[messageID] = nil
                guard let index = self.indexByID[messageID] else { return }
                // Back to the server's latest copy of the edited fields, which
                // a reconnect may have refreshed since the edit began.
                let base = pending.base
                self.changingMessages(from: index) {
                    self.messages[index].text = base.text
                    self.messages[index].textRuns = base.textRuns
                    self.messages[index].mentions = base.mentions
                    self.messages[index].editedAt = base.editedAt
                    self.messages[index].editCount = base.editCount
                }
            }
            self.notify(.live(insertedRowIDs: [], sentByMe: true))
        }
    }

    /// Messages lets you take a message back for 2 minutes after sending.
    public static let undoSendWindow: TimeInterval = 2 * 60

    public func canUnsend(_ message: ConversationMessage, now: Date = Date()) -> Bool {
        message.senderID == meID && message.seq != nil && !message.isNotice
            && now.timeIntervalSince(message.sentAt) < Self.undoSendWindow
    }

    /// My edits the backend has not confirmed: the intent, and the server's
    /// copy under it (updated as server copies land), which a refusal restores.
    private struct PendingEdit {
        var token: Int
        var text: String
        var textRuns: [ConversationTextRun]
        var editedAt: Date
        /// The count the row showed with this edit applied (earlier
        /// unconfirmed edits included).
        var editCount: Int
        var base: ConversationMessage
    }
    private var pendingEdits: [String: PendingEdit] = [:]
    private var nextEditToken = 0

    /// A server copy just merged at `index`: it is the new base under my
    /// pending edit, which goes back on top unless that copy already carries
    /// the edit (its echo beat the reply).
    private func relayerPendingEdit(at index: Int) {
        let server = messages[index]
        guard let pending = pendingEdits[server.id] else { return }
        pendingEdits[server.id]?.base = server
        guard server.text != pending.text || server.textRuns != pending.textRuns else { return }
        layerPendingEdit(at: index)
    }

    /// Puts my pending edit over the row, counted from the server copy under
    /// it. Never over an unsent message.
    private func layerPendingEdit(at index: Int) {
        guard let pending = pendingEdits[messages[index].id] else { return }
        let base = pending.base
        guard !base.isUnsent else { return }
        messages[index].text = pending.text
        messages[index].textRuns = pending.textRuns
        messages[index].mentions = ConversationMentionEditing.surviving(base.mentions, oldText: base.text, newText: pending.text)
        messages[index].editedAt = pending.editedAt
        // Edits made elsewhere since count too.
        messages[index].editCount = max(pending.editCount, base.editCount + 1)
    }

    /// The pre-unsend message, kept until the backend confirms (and after a
    /// refusal, so Try Again can resend the retraction).
    private var unsendOriginals: [String: ConversationMessage] = [:]

    /// Undo Send: the bubble becomes a notice at once. If the backend refuses,
    /// the notice stays and gains "(!) Not Unsent", as in Messages: the
    /// original is gone here but others may still see it.
    public func unsend(messageID: String) {
        guard let index = indexByID[messageID], canUnsend(messages[index]) else { return }
        unsendOriginals[messageID] = messages[index]
        changingMessages(from: index) {
            messages[index].unsentAt = Date()
            messages[index].text = ""
            messages[index].attachments = []
            messages[index].reactions = []
            messages[index].unsendFailed = false
        }
        notify(.live(insertedRowIDs: [], sentByMe: false))
        sendRetraction(messageID: messageID)
    }

    /// My most recent message Undo Send would act on (macOS Edit > Undo).
    public var lastSentByMe: ConversationMessage? {
        messages.last { $0.senderID == meID && $0.seq != nil && !$0.isUnsent }
    }

    /// A refused unsend can be tried again while the original is inside the
    /// two-minute window.
    public func canRetryUnsend(_ message: ConversationMessage, now: Date = Date()) -> Bool {
        guard message.unsendFailed, let original = unsendOriginals[message.id] else { return false }
        return now.timeIntervalSince(original.sentAt) < Self.undoSendWindow
    }

    /// Try Again on "(!) Not Unsent".
    public func retryUnsend(messageID: String) {
        guard let index = indexByID[messageID], canRetryUnsend(messages[index]) else { return }
        messages[index].unsendFailed = false
        notify(.live(insertedRowIDs: [], sentByMe: false))
        sendRetraction(messageID: messageID)
    }

    private func sendRetraction(messageID: String) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let updated = try await self.backend.unsend(messageID: messageID)
                self.unsendOriginals[messageID] = nil
                self.applyAnswer(updated)
                if let index = self.indexByID[messageID] { self.messages[index].unsendFailed = false }
            } catch {
                guard let index = self.indexByID[messageID], self.messages[index].isUnsent else { return }
                self.messages[index].unsendFailed = true
            }
            self.notify(.live(insertedRowIDs: [], sentByMe: false))
        }
    }

    /// Records the composer's unsent text as this conversation's draft.
    public func setDraft(_ text: String) {
        let next = ConversationDraft.isDraft(text) ? text : ""
        guard next != draft else { return }
        draft = next
        if let id = info?.id { draftStorage?.setDraft(next.isEmpty ? nil : next, conversationID: id) }
        notify(.draft)
    }

    /// The conversation list summary for the draft ("Draft: …" body), nil when none.
    public var draftSummary: String? {
        draft.isEmpty ? nil : ConversationDraft.summaryText(draft)
    }

    /// Composer text changed. Typing stays on while edits keep coming.
    public func composerTextChanged(isEmpty: Bool) {
        setLocalTyping(!isEmpty)
    }

    private func setLocalTyping(_ isTyping: Bool) {
        localTypingTask?.cancel()
        if isTyping {
            let clock = clock
            localTypingTask = Task { [weak self] in
                try? await clock.sleep(for: .seconds(5))
                guard !Task.isCancelled else { return }
                self?.setLocalTyping(false)
            }
        }
        guard isTyping != localTyping else { return }
        localTyping = isTyping
        Task { [backend] in await backend.setTyping(isTyping) }
    }

    /// Called while the newest message is on screen.
    public func markNewestRead() {
        guard let newest = newestIncomingSeq else { return }
        markRead(through: newest)
    }

    // MARK: Read state and catch-up

    private var newestIncomingSeq: Int? {
        newestLoaded.last { $0.seq != nil && $0.senderID != meID }?.seq
    }

    /// Marks everything from others through `seq` read and sends the receipt.
    public func markRead(through seq: Int) {
        guard seq > lastReadSeq else { return }
        lastReadSeq = seq
        pendingReadSeq = max(pendingReadSeq, seq)
        Task { [backend] in await backend.markRead(upToSeq: seq) }
        refreshReadState()
    }

    /// The host reports whether this conversation is on screen in a
    /// foreground window. While it is, everything that arrives is read; the
    /// unread backlog found when the visit begins becomes the catch-up
    /// target. Going inactive (app switch, occlusion) keeps the visit.
    public func setViewing(_ viewing: Bool) {
        guard viewing != isViewing else { return }
        isViewing = viewing
        // Coming back from the background, messages that arrived meanwhile
        // are a backlog of their own (ChatKit re-checks on resume).
        if !viewing { catchUpCaptured = false }
        if viewing { refreshReadState() }
    }

    /// The reader left the conversation (back, another conversation
    /// selected): the catch-up target ends; the next visit finds its own.
    public func endVisit() {
        isViewing = false
        catchUpCaptured = false
        guard catchUpMarker != nil else { return }
        catchUpMarker = nil
        catchUpCount = 0
        notify(.readState)
    }

    /// The reader reached the first unread message (or tapped the arrow).
    public func dismissCatchUp() {
        guard catchUpMarker != nil else { return }
        catchUpMarker = nil
        catchUpCount = 0
        notify(.readState)
    }

    /// The first unread message lies below a window that is away from the newest messages:
    /// nothing above the reader waits to be caught up on (the arrow that points up is for a
    /// first unread message above them).
    public var catchUpIsBelowWindow: Bool {
        guard !isAtNewest, let marker = catchUpMarker,
              let newest = messages.last(where: { $0.seq != nil })?.seq else { return false }
        return marker >= newest
    }

    /// The first message from others after the catch-up marker, once the
    /// window reaches down to the marker (an unread message above the window
    /// is not the first one).
    public var catchUpTarget: ConversationMessage? {
        guard let marker = catchUpMarker,
              let oldest = messages.first(where: { $0.seq != nil })?.seq,
              oldest <= marker + 1 || older == .exhausted else { return nil }
        return messages.first { ($0.seq ?? 0) > marker && $0.senderID != meID && !$0.isSystemEvent }
    }

    /// Loads older pages until the catch-up target is in the window and
    /// returns its row id. Nil when there is no target or loading failed.
    public func loadCatchUpTarget() async -> String? {
        guard let marker = catchUpMarker else { return nil }
        guard await loadThrough(seq: marker + 1) else { return nil }
        guard catchUpMarker == marker else { return nil }
        return catchUpTarget?.rowID
    }

    /// Fetches history above the window until `seq` is loaded (or history
    /// ends), in pages of up to 200, retrying failures with backoff.
    public func loadThrough(seq target: Int) async -> Bool {
        var attempt = 0
        while !Task.isCancelled {
            await olderTask?.value
            guard hasLoadedNewest else { return false }
            guard let oldest = messages.first(where: { $0.seq != nil })?.seq else { return false }
            if oldest <= target || older == .exhausted { return true }
            older = .loading
            notify(.older)
            let generation = olderGeneration
            do {
                // A few messages of context above the target, as Messages shows.
                let limit = min(200, max(pageSize, oldest - target + 8))
                let page = try await backend.history(beforeSeq: oldest, limit: limit)
                // Asked before a lagged reconnect: stale below the recovered
                // window. Drop it and ask again from the current window.
                guard olderGeneration == generation else { continue }
                applyOlder(page, expectedOldest: oldest)
                attempt = 0
            } catch {
                guard olderGeneration == generation else { continue }
                attempt += 1
                older = .idle
                notify(.older)
                if attempt > 4 { return false }
                try? await clock.sleep(for: Self.backoff(attempt))
            }
        }
        return false
    }

    /// Recomputes the unread count from the window (exact when it covers the
    /// marker) or the service's count plus later arrivals; while viewing,
    /// captures the catch-up target and reads everything.
    @discardableResult
    private func refreshReadState() -> Bool {
        // Inside a batch of arrived events the count (a walk of the window) is made once, at its end.
        if arrivalBatch != nil {
            arrivalBatch?.needsReadState = true
            return false
        }
        let before = (lastReadSeq, unreadCount, catchUpMarker)
        // Counting walks the whole window; while viewing it is counted once,
        // after reading, unless the catch-up capture needs the count before.
        let marksRead = isViewing && hasLoadedNewest
        var counted = false
        if !marksRead || (!catchUpCaptured && serverRead != nil) {
            unreadCount = computeUnread()
            counted = true
        }
        if marksRead {
            if !catchUpCaptured, serverRead != nil {
                catchUpCaptured = true
                // An earlier target still pending stays: it is the older one.
                if unreadCount > 0, catchUpMarker == nil {
                    catchUpMarker = lastReadSeq
                    catchUpCount = unreadCount
                }
            }
            if let newest = newestIncomingSeq, newest > lastReadSeq {
                lastReadSeq = newest
                pendingReadSeq = max(pendingReadSeq, newest)
                Task { [backend] in await backend.markRead(upToSeq: newest) }
                unreadCount = computeUnread()
                counted = true
            }
            if !counted { unreadCount = computeUnread() }
        }
        guard before != (lastReadSeq, unreadCount, catchUpMarker) else { return false }
        notify(.readState)
        return true
    }

    private func computeUnread() -> Int {
        // Unread is the service's notion; without its read state there is none.
        guard let serverRead else { return 0 }
        let oldestLoaded = hasLoadedNewest ? messages.first(where: { $0.seq != nil })?.seq : nil
        func incoming(after seq: Int) -> Int {
            // Group status rows ("… named the conversation") are not unread messages.
            // With the window away from the newest messages, the ones kept aside count too.
            (isAtNewest ? messages : messages + newestKept)
                .reduce(0) { $0 + (($1.seq ?? 0) > seq && $1.senderID != meID && !$1.isSystemEvent ? 1 : 0) }
        }
        if let oldestLoaded, lastReadSeq >= oldestLoaded - 1 || older == .exhausted {
            return incoming(after: lastReadSeq)
        }
        let base = serverRead.lastReadSeq == lastReadSeq ? serverRead.unreadCount : 0
        return base + (hasLoadedNewest ? incoming(after: max(serverRead.headSeq, lastReadSeq)) : 0)
    }
    // MARK: Conversation background (state)

    /// A re-delivery of the current background keeps the local copy (and a
    /// photo's picked bytes); while a set of mine is in flight, the pending
    /// one stays until the backend answers.
    private func reconciledBackground(incoming: ConversationBackground?, current: ConversationBackground?) -> ConversationBackground? {
        if backgroundInFlight { return current }
        guard let incoming, let current, incoming.id == current.id else { return incoming }
        return current
    }

    private func commitBackground(
        _ optimistic: ConversationBackground?,
        rejected: (@MainActor (ConversationBackendError) -> Void)?,
        perform: @escaping @Sendable (any ConversationBackend) async throws -> ConversationInfo
    ) {
        guard var current = info else { return }
        let previous = current.background
        backgroundGeneration += 1
        let generation = backgroundGeneration
        current.background = optimistic
        info = current
        notify(.background)
        backgroundInFlight = true
        Task { [weak self, backend] in
            do {
                let confirmed = try await perform(backend)
                guard let self, self.backgroundGeneration == generation, var latest = self.info else { return }
                self.backgroundInFlight = false
                var background = confirmed.background
                // Keep the picked bytes so the photo never reloads from the network.
                if background?.kind == .photo, let local = optimistic?.photo?.localData {
                    background?.photo?.localData = local
                }
                latest.background = background
                self.info = latest
                self.notify(.background)
            } catch {
                rejected?(error as? ConversationBackendError ?? ConversationBackendError(code: -1, message: String(describing: error)))
                guard let self, self.backgroundGeneration == generation, var latest = self.info else { return }
                self.backgroundInFlight = false
                latest.background = previous
                self.info = latest
                self.notify(.background)
            }
        }
    }

    // MARK: Conversation list state

    /// Pin, Hide Alerts, Mark as Unread and delete state; default until connected.
    public var listState: ConversationListState { info?.listState ?? ConversationListState() }

    /// Applies a list action at once and confirms it with the backend. A
    /// rejected action (the pin limit, a network failure) rolls back unless a
    /// newer state arrived meanwhile. `rejected` receives the backend's error
    /// (code `-32004` is the pin limit, reached from another device).
    public func updateListState(_ change: ConversationListStateChange, rejected: (@MainActor (ConversationBackendError) -> Void)? = nil) {
        guard !change.isEmpty, var optimistic = info else { return }
        let previous = optimistic.listState
        optimistic.listState = previous.applying(change)
        guard optimistic.listState != previous else { return }
        listStateGeneration += 1
        let generation = listStateGeneration
        info = optimistic
        notify(.listState)
        Task { [weak self, backend] in
            do {
                let confirmed = try await backend.updateListState(change)
                guard let self, self.listStateGeneration == generation else { return }
                self.info = confirmed
                self.notify(.listState)
            } catch {
                rejected?(error as? ConversationBackendError ?? ConversationBackendError(code: -1, message: String(describing: error)))
                guard let self, self.listStateGeneration == generation, var current = self.info else { return }
                current.listState = previous
                self.info = current
                self.notify(.listState)
            }
        }
    }
}

// MARK: - Conversation background

extension ConversationStore {
    /// The shared background, nil when there is none.
    public var background: ConversationBackground? { info?.background }

    /// Whether the backend carries backgrounds (the picker hides otherwise).
    public var supportsBackgrounds: Bool { backend.supportsBackgrounds }

    /// Sets or (with nil) removes the background at once, then confirms it
    /// with the backend, which tells everyone and writes "You changed the
    /// background." A refusal rolls back unless a newer background arrived.
    public func setBackground(_ draft: ConversationBackgroundDraft?, rejected: (@MainActor (ConversationBackendError) -> Void)? = nil) {
        let optimistic = draft?.optimisticBackground(id: "local:\(makeClientMessageID())", setBy: meID)
        commitBackground(optimistic, rejected: rejected) { backend in
            try await backend.setBackground(draft)
        }
    }

    /// A photo background: shows the picked image at once, uploads it, then
    /// sets it. `luminance` is the image's (`ConversationBackground.luminance(of:)`),
    /// so every device derives the same transcript contrast.
    public func setBackgroundPhoto(
        _ data: Data,
        mimeType: String,
        width: Int,
        height: Int,
        luminance: Double,
        rejected: (@MainActor (ConversationBackendError) -> Void)? = nil
    ) {
        let draft = ConversationBackgroundDraft(kind: .photo, luminance: luminance)
        let optimistic = draft.optimisticBackground(
            id: "local:\(makeClientMessageID())",
            setBy: meID,
            photo: ConversationBackground.Photo(url: nil, width: width, height: height, localData: data)
        )
        commitBackground(optimistic, rejected: rejected) { backend in
            let uploaded = try await backend.uploadImage(data, mimeType: mimeType)
            var photoDraft = draft
            photoDraft.attachmentID = uploaded.id
            return try await backend.setBackground(photoDraft)
        }
    }
}

/// Unread totals across conversations: the iOS back-button count (every
/// other conversation) and the Dock badge (all of them).
@MainActor
public final class ConversationUnreadBadge {
    public let stores: [ConversationStore]
    public var onChange: (@MainActor () -> Void)?

    public init(stores: [ConversationStore]) {
        self.stores = stores
        for store in stores {
            store.addObserver { [weak self] change in
                guard change == .readState else { return }
                self?.onChange?()
            }
        }
    }

    public var total: Int { stores.reduce(0) { $0 + $1.unreadCount } }

    public func total(excluding store: ConversationStore) -> Int {
        stores.reduce(0) { $0 + ($1 === store ? 0 : $1.unreadCount) }
    }

}

// MARK: - Polls

/// Local poll intent layered over the server's copy: votes and choices the
/// backend has not confirmed yet (the votes it refused are `pollFailures`).
private struct PollState {
    struct PendingVote {
        var selected: Bool
        var token: Int
    }

    /// The last poll each message carried from the backend, before overlays.
    var server: [String: ConversationPoll] = [:]
    /// messageID -> optionID -> my unconfirmed vote.
    var pendingVotes: [String: [String: PendingVote]] = [:]
    /// messageID -> choices I added that the backend has not confirmed.
    var pendingOptions: [String: [ConversationPollOption]] = [:]
    var nextToken = 0
}

extension ConversationStore {
    /// The vote the backend refused for this poll message, if any.
    public func pollVoteFailure(messageID: String) -> ConversationPollVoteFailure? {
        pollFailures[messageID]
    }

    /// Whether I can vote on or add choices to this poll (it reached the server).
    public func canInteractWithPoll(_ message: ConversationMessage) -> Bool {
        message.poll != nil && message.seq != nil && meID != nil
    }

    /// Creates a poll. Empty choices are dropped; 2 to 12 must remain.
    @discardableResult
    public func sendPoll(question: String, choices: [String], replyToID: String? = nil) -> String? {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let choices = choices.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard (2...ConversationPoll.maxOptions).contains(choices.count), let meID, sendRefusal(mediaBytes: 0) == nil else { return nil }
        // A send lands under the newest message: a window away from it comes back first.
        showNewest(quoting: replyToID)
        let clientID = makeClientMessageID()
        let poll = ConversationPoll(
            question: question,
            options: choices.enumerated().map { ConversationPollOption(id: "local:\(clientID):\($0.offset)", text: $0.element) }
        )
        let pending = ConversationMessage(
            id: "local:\(clientID)",
            seq: nil,
            clientMessageID: clientID,
            senderID: meID,
            sentAt: Date(),
            text: question,
            replyToID: replyToID,
            delivery: .sending,
            poll: poll
        )
        upsert(pending)
        sortAndReindex()
        notify(.live(insertedRowIDs: [pending.rowID], sentByMe: true))
        setLocalTyping(false)
        transmit(clientID: clientID, images: [])
        return pending.rowID
    }

    /// Tap on a choice: votes for it, or takes my vote back.
    public func togglePollVote(messageID: String, optionID: String) {
        guard let meID, let poll = message(id: messageID)?.poll else { return }
        setPollVote(messageID: messageID, optionID: optionID, selected: !poll.hasVote(participantID: meID, optionID: optionID))
    }

    /// Applies my vote at once and sends it; a refusal rolls the poll back to
    /// the server's copy and records a failure the transcript surfaces.
    public func setPollVote(messageID: String, optionID: String, selected: Bool) {
        guard let meID, let index = indexByID[messageID], canInteractWithPoll(messages[index]),
              messages[index].poll?.option(optionID) != nil else { return }
        pollFailures[messageID] = nil
        polls.nextToken += 1
        let token = polls.nextToken
        polls.pendingVotes[messageID, default: [:]][optionID] = PollState.PendingVote(selected: selected, token: token)
        messages[index].poll?.setVote(participantID: meID, optionID: optionID, selected: selected, at: Date())
        notify(.live(insertedRowIDs: [], sentByMe: false))
        Task { [weak self] in
            guard let self else { return }
            do {
                let updated = try await self.backend.votePoll(messageID: messageID, optionID: optionID, selected: selected)
                if self.polls.pendingVotes[messageID]?[optionID]?.token == token {
                    self.polls.pendingVotes[messageID]?[optionID] = nil
                }
                self.applyAnswer(updated)
            } catch {
                guard self.polls.pendingVotes[messageID]?[optionID]?.token == token else { return }
                self.polls.pendingVotes[messageID]?[optionID] = nil
                self.pollFailures[messageID] = ConversationPollVoteFailure(optionID: optionID, selected: selected)
                self.rederivePoll(messageID: messageID)
            }
            self.notify(.live(insertedRowIDs: [], sentByMe: false))
        }
    }

    /// "Try Again" on a failed vote resends the same intent.
    public func retryPollVote(messageID: String) {
        guard let failure = pollFailures[messageID] else { return }
        setPollVote(messageID: messageID, optionID: failure.optionID, selected: failure.selected)
    }

    public func dismissPollVoteFailure(messageID: String) {
        guard pollFailures.removeValue(forKey: messageID) != nil else { return }
        notify(.live(insertedRowIDs: [], sentByMe: false))
    }

    /// Adds a choice; it appears at once and is removed if the backend refuses it.
    public func addPollChoice(messageID: String, text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let meID, let index = indexByID[messageID], canInteractWithPoll(messages[index]),
              let poll = messages[index].poll, poll.options.count < ConversationPoll.maxOptions else { return }
        let option = ConversationPollOption(id: "local:\(makeClientMessageID())", text: text, addedByID: meID)
        polls.pendingOptions[messageID, default: []].append(option)
        messages[index].poll?.options.append(option)
        notify(.live(insertedRowIDs: [], sentByMe: false))
        Task { [weak self] in
            guard let self else { return }
            let updated = try? await self.backend.addPollOption(messageID: messageID, text: text)
            self.polls.pendingOptions[messageID]?.removeAll { $0.id == option.id }
            if let updated {
                self.applyAnswer(updated)
            } else {
                self.rederivePoll(messageID: messageID)
            }
            self.notify(.live(insertedRowIDs: [], sentByMe: false))
        }
    }

    /// Records the server's poll and layers my unconfirmed intent over it.
    fileprivate func absorbPoll(_ incoming: ConversationMessage) -> ConversationMessage {
        guard let poll = incoming.poll else { return incoming }
        polls.server[incoming.id] = poll
        var result = incoming
        result.poll = overlaid(poll, messageID: incoming.id)
        return result
    }

    private func overlaid(_ poll: ConversationPoll, messageID: String) -> ConversationPoll {
        var poll = poll
        // The server's event for an added choice can beat the RPC response;
        // skip a pending choice the server already lists.
        for option in polls.pendingOptions[messageID] ?? []
        where !poll.options.contains(where: { $0.id == option.id || ($0.text == option.text && $0.addedByID == option.addedByID) }) {
            poll.options.append(option)
        }
        if let meID {
            for (optionID, vote) in polls.pendingVotes[messageID] ?? [:] {
                poll.setVote(participantID: meID, optionID: optionID, selected: vote.selected, at: Date())
            }
        }
        return poll
    }

    private func rederivePoll(messageID: String) {
        guard let index = indexByID[messageID], let server = polls.server[messageID] else { return }
        messages[index].poll = overlaid(server, messageID: messageID)
    }
}

/// Where each message sits in `ConversationStore.messages`, by id. An older
/// page goes in front of the loaded window, so every loaded position moves
/// by the page's size: `shift(by:)` moves them all at once instead of
/// rewriting each one.
struct ConversationMessagePositions: ExpressibleByDictionaryLiteral {
    private var stored: [String: Int] = [:]
    private var base = 0

    init(dictionaryLiteral elements: (String, Int)...) {
        for (id, position) in elements { stored[id] = position }
    }

    subscript(id: String) -> Int? {
        get { stored[id].map { $0 + base } }
        set { stored[id] = newValue.map { $0 - base } }
    }

    mutating func removeAll(keepingCapacity: Bool) {
        stored.removeAll(keepingCapacity: keepingCapacity)
        base = 0
    }

    /// Every position moves `count` places down (a page went in front).
    mutating func shift(by count: Int) {
        base += count
    }
}
