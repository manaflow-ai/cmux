import CmuxMobileAgentChat
import Foundation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "acpmux")

/// Reads the open agent chat's older pages ahead of the reader and keeps them on disk
/// (``AgentChatPageCache``), newest older page first, down to the chat's start; and answers the
/// reader's own older reads from disk when the page is there.
///
/// One per chat source (`AcpmuxSessionSource`), on the main actor. It never touches what the
/// chat shows: a page read ahead goes to disk only, and reaches the transcript through the same
/// older read a scroll up always made (which then finds it on disk).
///
/// - One page on the wire at a time, sized and paced by ``ChatPrefetchPace``; none while
///   anything of a higher class wants the link (``ChatPrefetchConditions/hold``).
/// - The reader's read goes first: a page the reader waits for is asked for at once, the
///   read-ahead waits until it lands, and a page already on its way for the same place is
///   awaited, not asked for twice.
/// - A turn longer than a page is read as the reader reads it: its newest page, then its prompt
///   alone (``turnStart(before:)``), kept on disk as a page that holds only the prompt; the
///   records between are never read (`AcpmuxSessionSource+TurnStart.swift`).
/// - It resumes: what is on disk is never read again (``AgentChatPageCache/next(_:version:from:)``),
///   across link drops and relaunches, unless the Mac says the log changed (`logStamp`).
@MainActor
final class ChatPagePrefetcher {
    /// The chat whose pages are kept: its cache key and the log they are read from.
    struct Chat: Equatable {
        var key: String
        var version: ChatPagesVersion
    }

    enum State: Equatable {
        /// Not started (no chat, an older Mac, the chat closed).
        case idle
        case held(ChatPrefetchHold)
        case reading(before: Int)
        /// Every page before the anchor is on disk.
        case whole
        /// Pages kept failing at one place: nothing more until the chat opens again.
        case stopped
    }

    /// One read from the Mac: the page before `before`, at most `maxBytes`. The `_acpmux/events` reply.
    typealias Request = @MainActor (_ before: Int, _ maxBytes: Int) async throws -> JSONValue
    /// The user messages before `before` (``AcpmuxSessionSource/userMessages(_:sessionID:before:)``).
    typealias UserMessages = @MainActor (_ before: Int) async throws -> JSONValue

    private let cache: AgentChatPageCache
    private let request: Request
    /// Nil: a turn longer than a page is read back page by page to its prompt, as before.
    private let userMessages: UserMessages?
    private let conditions: @MainActor () -> ChatPrefetchConditions
    /// Waits between pages and while held (tests pass their own clock).
    private let rest: @MainActor (Duration) async -> Void
    private let now: @MainActor () -> Duration
    /// The reader's page size (`AcpmuxSessionSource.olderBytes`).
    private let readerBytes: Int

    private(set) var chat: Chat?
    /// The oldest seq the chat showed when it opened: pages are kept below it.
    private(set) var anchor: Int?
    private(set) var state: State = .idle
    /// The chat has a reader (it is open on screen or kept running behind one).
    private var open = false
    private var task: Task<Void, Never>?
    /// Counts the loops started: an ended loop clears `task` only when none started after it.
    private var runs = 0
    /// Pages on the wire for the read-ahead, by their `before`: true when kept.
    private var flights: [Int: Task<Int?, Never>] = [:]
    /// The reader's reads on the wire.
    private var readerReads = 0
    /// Searches for a long turn's prompt on the wire, by their `before` (``keptTurnStart(before:for:)``).
    private var starts: [Int: Task<Result<TurnStart?, any Error>, Never>] = [:]
    /// The chat holds no prompt below this seq (it starts inside a turn): not searched for again.
    private var noPromptBelow: Int?

    /// Counters (logs, tests): pages and bytes read ahead, and the reader's pages by where they came from.
    private(set) var pagesAhead = 0
    private(set) var bytesAhead = 0
    private(set) var readerFromDisk = 0
    private(set) var readerFromMac = 0
    private(set) var readerJoinedFlight = 0

    /// How long a held read-ahead waits before it looks again.
    static let heldRest: Duration = .seconds(2)
    static let fullRest: Duration = .seconds(30)
    /// Failures in a row at one place before it stops.
    static let triesAtOnePlace = 3

    init(cache: AgentChatPageCache, readerBytes: Int, request: @escaping Request, userMessages: UserMessages? = nil,
         conditions: @escaping @MainActor () -> ChatPrefetchConditions,
         rest: @escaping @MainActor (Duration) async -> Void = ChatPagePrefetcher.sleep,
         now: @escaping @MainActor () -> Duration = { ContinuousClock.now - ChatPagePrefetcher.epoch }) {
        self.cache = cache
        self.readerBytes = readerBytes
        self.request = request
        self.userMessages = userMessages
        self.conditions = conditions
        self.rest = rest
        self.now = now
    }

    static let epoch = ContinuousClock.now

    /// The rest between pages, and the wait of a held read-ahead before it looks again: pacing of
    /// a background read, not a synchronization.
    static let sleep: @MainActor (Duration) async -> Void = { duration in
        _ = try? await Task.sleep(for: duration)
    }

    // MARK: The chat's life

    /// An attach landed on a Mac that says its log's stamp. `anchor` is the oldest seq shown
    /// (nil: the chat shows its start); `reset` when the chat opened on a new newest page.
    func attached(_ chat: Chat, anchor: Int?, reset: Bool) {
        if self.chat != chat {
            self.chat = chat
            self.anchor = anchor
        } else if reset || self.anchor == nil {
            self.anchor = anchor
        }
        if open { inOrder { await $0.use(chat.key) } }
        start()
    }

    /// The chat got its first reader.
    func readerCame() {
        guard !open else { return }
        open = true
        if let chat { inOrder { await $0.use(chat.key) } }
        start()
    }

    /// The chat lost its last reader. The page on its way is kept unless the link is constrained
    /// (Low Data Mode, a slow link); nothing more is asked for. Its pages may now be trimmed.
    func readersLeft() {
        guard open else { return }
        open = false
        if conditions().constrained {
            task?.cancel()
            task = nil
            for flight in flights.values { flight.cancel() }
            for search in starts.values { search.cancel() }
        }
        if let chat {
            let landing = Array(flights.values)
            inOrder {
                // After the page on its way, so the trim counts it.
                for flight in landing { _ = await flight.value }
                await $0.release(chat.key)
            }
        }
    }

    /// The chat dropped what it shows, went away or bound another session: nothing is read or
    /// served until the next attach.
    func forget() {
        task?.cancel()
        task = nil
        for flight in flights.values { flight.cancel() }
        for search in starts.values { search.cancel() }
        if let chat, open { inOrder { await $0.release(chat.key) } }
        chat = nil
        anchor = nil
        noPromptBelow = nil
        state = .idle
    }

    /// The chat's log was rewritten under its kept pages (history that arrived after a move):
    /// they are deleted, and nothing is read or served until the next attach says the new stamp.
    func drop() {
        let was = chat
        // The pages on their way were read from the old log: none is kept (`forget` gives them up).
        let landing = Array(flights.values)
        forget()
        guard let was else { return }
        inOrder {
            for flight in landing { _ = await flight.value }
            await $0.remove(was.key)
        }
    }

    /// The cache's word of which chat is open, in the order it was said: a chat closed right
    /// after it opened is released after it was taken, never before.
    private var said: Task<Void, Never>?

    private func inOrder(_ word: @escaping @Sendable (AgentChatPageCache) async -> Void) {
        let before = said
        let cache = cache
        said = Task {
            await before?.value
            await word(cache)
        }
    }

    // MARK: The reader's read

    /// The page before `before` for the reader: off disk when it is there, else the one already
    /// on its way, else from the Mac at once (and kept).
    func page(before: Int) async throws -> JSONValue {
        guard let chat else { return try await request(before, readerBytes) }
        if let page = await cache.read(chat.key, version: chat.version, before: before) {
            readerFromDisk += 1
            return Self.reply(page)
        }
        if let flight = flights[before] {
            readerJoinedFlight += 1
            _ = await flight.value
            if let page = await cache.read(chat.key, version: chat.version, before: before) { return Self.reply(page) }
        }
        readerReads += 1
        defer { readerReads -= 1 }
        readerFromMac += 1
        let reply = try await request(before, readerBytes)
        // Forgotten or dropped while it was on the wire (the log was rewritten): it is shown, not kept.
        if self.chat == chat { _ = await keep(reply, before: before, for: chat) }
        return reply
    }

    /// The prompt of the turn holding the records before `before`, for the reader: off disk when
    /// it was kept, else from the Mac, and then kept as a page of its own that holds only the
    /// prompt, so the turn's other records are never read ahead (``AcpmuxSessionSource/turnStart(before:read:)``).
    func turnStart(before: Int) async throws -> TurnStart? {
        readerReads += 1
        defer { readerReads -= 1 }
        guard let chat else {
            guard let userMessages else { return nil }
            return try await AcpmuxSessionSource.turnStart(before: before, read: userMessages)
        }
        return try await keptTurnStart(before: before, for: chat)
    }

    /// One search for the prompt before `before` at a time: the reader and the read-ahead that
    /// want the same one wait on the same read (it is not asked for twice).
    private func keptTurnStart(before: Int, for chat: Chat) async throws -> TurnStart? {
        guard userMessages != nil else { return nil }
        // A chat that starts inside a turn: no prompt below where none was found.
        if let none = noPromptBelow, before <= none { return nil }
        if let page = await cache.read(chat.key, version: chat.version, before: before),
           let start = AcpmuxSessionSource.heldTurnStart(page.records, before: before, more: page.hasMore) {
            return start
        }
        if let search = starts[before] { return try await search.value.get() }
        let search = Task { @MainActor [weak self] () -> Result<TurnStart?, any Error> in
            guard let self, let userMessages = self.userMessages else { return .success(nil) }
            do {
                let start = try await AcpmuxSessionSource.turnStart(before: before, read: userMessages)
                // Forgotten, dropped or given up while it was on the wire: it is shown, not kept.
                guard !Task.isCancelled, self.chat == chat else { return .success(start) }
                if let start {
                    await self.cache.write(chat.key, version: chat.version, before: before, records: [start.prompt],
                                           hasMore: start.earlier)
                } else {
                    self.noPromptBelow = max(self.noPromptBelow ?? 0, before)
                }
                return .success(start)
            } catch {
                return .failure(error)
            }
        }
        starts[before] = search
        defer { starts[before] = nil }
        return try await search.value.get()
    }

    static func reply(_ page: AgentChatPageCache.Page) -> JSONValue {
        .object(["events": .array(page.records), "hasMore": .bool(page.hasMore)])
    }

    // MARK: Reading ahead

    private func start() {
        guard task == nil, open, chat != nil else { return }
        guard anchor != nil else {
            state = .whole
            return
        }
        runs += 1
        let run = runs
        task = Task { [weak self] in await self?.run(run) }
    }

    /// What holds the next page now.
    private var hold: ChatPrefetchHold? {
        var now = conditions()
        if readerReads > 0 { now.userRead = true }
        return now.hold
    }

    private func run(_ run: Int) async {
        // Cleared as the loop ends, in the same turn as its last state: an attach right after
        // starts a new one. A loop that `forget` or a constrained close ended leaves the one
        // started since alone.
        defer { if runs == run { task = nil } }
        var pace = ChatPrefetchPace()
        var failedAt: (before: Int, tries: Int)?
        while !Task.isCancelled, open, let chat, let anchor {
            if let hold = self.hold {
                if state != .held(hold) {
                    state = .held(hold)
                    log.info("pages ahead \(chat.version.sessionID, privacy: .public): held, \(hold.rawValue, privacy: .public)")
                }
                await rest(Self.heldRest)
                continue
            }
            guard await cache.hasRoom(chat.key) else {
                state = .held(.diskFull)
                await rest(Self.fullRest)
                continue
            }
            let next = await cache.next(chat.key, version: chat.version, from: anchor)
            // The chat may have changed, closed or been held while the disk was read.
            guard !Task.isCancelled, open, self.chat == chat, self.anchor == anchor else { continue }
            guard case .fetch(let before) = next else {
                let bytes = await cache.bytes(chat.key), pages = await cache.pages(chat.key)
                // The loop ends in the turn that says `whole`: an attach that names another log
                // (a new stamp) right then starts its own loop, where one that landed while the
                // disk was counted found this loop still running and was never read.
                guard !Task.isCancelled, open, self.chat == chat, self.anchor == anchor else { continue }
                state = .whole
                log.info("pages ahead \(chat.version.sessionID, privacy: .public): whole, \(pages, privacy: .public) pages, \(bytes, privacy: .public) bytes on disk; read now \(self.pagesAhead, privacy: .public) pages, \(self.bytesAhead, privacy: .public) bytes")
                return
            }
            if self.hold != nil { continue }
            state = .reading(before: before)
            let asked = now()
            let size = conditions().turnRunning ? ChatPrefetchPace.minBytes : pace.pageBytes
            let flight = Task { [weak self] () -> Int? in
                guard let self, let reply = try? await self.request(before, size) else { return nil }
                // Given up (the chat closed on a constrained link, or went away): its reply is not kept.
                guard !Task.isCancelled else { return nil }
                guard let kept = await self.keep(reply, before: before, for: chat) else { return nil }
                // Inside a turn longer than the page: its prompt next, as the reader reads it. A
                // failed read of it reads the next page, which tries again.
                if !Task.isCancelled, let events = reply["events"]?.arrayValue, reply["hasMore"] == .bool(true),
                   !events.contains(where: AcpmuxSessionSource.isPrompt), let oldest = events.first.flatMap(AgentChatPageCache.firstSeq) {
                    _ = try? await self.keptTurnStart(before: Int(oldest), for: chat)
                }
                return kept
            }
            flights[before] = flight
            let kept = await flight.value
            flights[before] = nil
            if let kept, kept > 0 {
                pagesAhead += 1
                bytesAhead += kept
                failedAt = nil
                pace.landed(bytes: kept, took: now() - asked)
            } else {
                let tries = (failedAt?.before == before ? failedAt?.tries ?? 0 : 0) + 1
                failedAt = (before, tries)
                pace.failed()
                if tries >= Self.triesAtOnePlace {
                    state = .stopped
                    log.error("pages ahead \(chat.version.sessionID, privacy: .public): stopped before \(before, privacy: .public) after \(tries, privacy: .public) tries")
                    return
                }
            }
            await rest(pace.rest)
        }
        if state != .whole, state != .stopped { state = .idle }
    }

    /// Keeps a page the Mac sent for `before`; the bytes written (nil: it is no page to keep).
    /// A reply whose `logStamp` differs says the log changed: the chat's pages start again on it.
    private func keep(_ reply: JSONValue, before: Int, for chat: Chat) async -> Int? {
        guard case .array(let events)? = reply["events"] else { return nil }
        let hasMore = reply["hasMore"] == .bool(true)
        var version = chat.version
        if let stamp = reply["logStamp"]?.numberValue.map({ Int($0) }), stamp != version.stamp {
            version.stamp = stamp
            if self.chat == chat { self.chat?.version = version }
            log.info("pages ahead \(version.sessionID, privacy: .public): the Mac's log changed (stamp \(stamp, privacy: .public)); kept pages start again")
        }
        // A page that promises older records and does not move toward them is a failed read.
        if hasMore {
            guard let oldest = events.first.flatMap(AgentChatPageCache.firstSeq), oldest >= 0, oldest < Double(before) else { return nil }
        }
        return await cache.write(chat.key, version: version, before: before, records: events, hasMore: hasMore,
                                 createdAt: reply["createdAt"]?.numberValue)
    }
}
