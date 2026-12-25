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
///   alone (``turnStart(before:)``), kept on disk as a page that holds only the prompt, so the
///   turns above it come next (`AcpmuxSessionSource+TurnStart.swift`). The records between (its
///   middle, which its opened fold shows) are read once every page above the anchor is on disk,
///   newest first, in pages of up to ``turnFillBytes``, into a folder of their own
///   (``turnKey(_:after:)``); the reader's read of them (``turnPage(after:before:maxBytes:)``)
///   comes off disk then.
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
    /// One read of a long turn's middle from the Mac: its records after `after` (the prompt's
    /// seq) and before `before`, newest first, at most `maxBytes`.
    typealias TurnRequest = @MainActor (_ after: Int, _ before: Int, _ maxBytes: Int) async throws -> JSONValue

    private let cache: AgentChatPageCache
    private let request: Request
    /// Nil: a turn longer than a page is read back page by page to its prompt, as before.
    private let userMessages: UserMessages?
    /// Nil: a long turn's middle is not read ahead (the reader reads it from the Mac).
    private let turnRequest: TurnRequest?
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
    /// The turns longer than a page found so far: each one's prompt seq, and the oldest of its
    /// records read after it (its middle is the records between).
    private(set) var longTurns: [Int: Int] = [:]
    /// Reads of a long turn's middle on the wire, by turn and `before`: true when kept.
    private var turnFlights: [TurnPlace: Task<Int?, Never>] = [:]
    /// Pages of each long turn's middle read ahead so far (the first is smaller: ``turnFillBytes``).
    private var turnPages: [Int: Int] = [:]
    private struct TurnPlace: Hashable {
        var after: Int
        var before: Int
    }

    /// A long turn's middle is read ahead in pages this big (the first of each turn in
    /// ``turnFirstBytes``): bigger than the chat's own pages, since nobody waits on one (the
    /// reader's read of the middle is the reader's size, `AcpmuxSessionSource.olderBytes`), and
    /// a turn's middle can be the most of a chat (Aziz's of 2026-12-18: 80 MB of a 2-turn chat).
    /// The Mac pages at most `MAX_PAGE_BYTES`, 4 MiB (acpmux hub/paging.rs).
    static let turnFillBytes = 4 << 20
    static let turnFirstBytes = 1 << 20

    /// Where a long turn's middle is kept: a folder of its own beside the chat's pages, so the
    /// chat's pages stay one span per place (the turn's prompt-only page stands over its middle).
    static func turnKey(_ key: String, after: Int) -> String { "\(key)-turn-\(after)" }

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
         turnRequest: TurnRequest? = nil,
         conditions: @escaping @MainActor () -> ChatPrefetchConditions,
         rest: @escaping @MainActor (Duration) async -> Void = ChatPagePrefetcher.sleep,
         now: @escaping @MainActor () -> Duration = { ContinuousClock.now - ChatPagePrefetcher.epoch }) {
        self.cache = cache
        self.readerBytes = readerBytes
        self.request = request
        self.userMessages = userMessages
        self.turnRequest = turnRequest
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
        if let chat {
            let keys = [chat.key] + longTurns.keys.map { Self.turnKey(chat.key, after: $0) }
            inOrder { cache in for key in keys { await cache.use(key) } }
        }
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
            for flight in turnFlights.values { flight.cancel() }
            for search in starts.values { search.cancel() }
        }
        if let chat {
            let landing = Array(flights.values) + Array(turnFlights.values)
            let keys = [chat.key] + longTurns.keys.map { Self.turnKey(chat.key, after: $0) }
            inOrder { cache in
                // After the page on its way, so the trim counts it.
                for flight in landing { _ = await flight.value }
                for key in keys { await cache.release(key) }
            }
        }
    }

    /// The chat dropped what it shows, went away or bound another session: nothing is read or
    /// served until the next attach.
    func forget() {
        task?.cancel()
        task = nil
        for flight in flights.values { flight.cancel() }
        for flight in turnFlights.values { flight.cancel() }
        for search in starts.values { search.cancel() }
        if let chat, open {
            let keys = [chat.key] + longTurns.keys.map { Self.turnKey(chat.key, after: $0) }
            inOrder { cache in for key in keys { await cache.release(key) } }
        }
        chat = nil
        anchor = nil
        noPromptBelow = nil
        longTurns = [:]
        turnPages = [:]
        state = .idle
    }

    /// The chat's log was rewritten under its kept pages (history that arrived after a move):
    /// they are deleted, and nothing is read or served until the next attach says the new stamp.
    func drop() {
        let was = chat
        let turns = Array(longTurns.keys)
        // The pages on their way were read from the old log: none is kept (`forget` gives them up).
        let landing = Array(flights.values) + Array(turnFlights.values)
        forget()
        guard let was else { return }
        inOrder { cache in
            for flight in landing { _ = await flight.value }
            await cache.remove(was.key)
            for after in turns { await cache.remove(Self.turnKey(was.key, after: after)) }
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
            noteLongTurn(after: start.seq, before: before)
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
                    self.noteLongTurn(after: start.seq, before: before)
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

    // MARK: A long turn's middle

    /// A turn longer than a page: its prompt is at `after`, and its records from `before` on are
    /// read. Its middle is read ahead once the pages above the anchor are on disk.
    func noteLongTurn(after: Int, before: Int) {
        guard turnRequest != nil, before > after + 1, (longTurns[after] ?? 0) < before else { return }
        let fresh = longTurns[after] == nil
        longTurns[after] = before
        if fresh, open, let chat {
            let key = Self.turnKey(chat.key, after: after)
            inOrder { await $0.use(key) }
        }
        // A loop that found everything on disk ended: the new middle starts it again.
        if state == .whole || state == .idle { start() }
    }

    /// The records of a long turn's middle just before `before` for the reader (its opened fold's
    /// loading row): off disk when read ahead, else the read on its way for the same place, else
    /// from the Mac at once, `maxBytes` of them (and kept).
    func turnPage(after: Int, before: Int, maxBytes: Int) async throws -> JSONValue {
        guard let turnRequest else { throw CancellationError() }
        guard let chat else { return try await turnRequest(after, before, maxBytes) }
        let key = Self.turnKey(chat.key, after: after)
        if let page = await cache.read(key, version: chat.version, before: before) {
            readerFromDisk += 1
            return Self.reply(page)
        }
        if let flight = turnFlights[TurnPlace(after: after, before: before)] {
            readerJoinedFlight += 1
            _ = await flight.value
            if let page = await cache.read(key, version: chat.version, before: before) { return Self.reply(page) }
        }
        readerReads += 1
        defer { readerReads -= 1 }
        readerFromMac += 1
        let reply = try await turnRequest(after, before, maxBytes)
        if self.chat == chat { _ = await keep(reply, before: before, for: chat, key: key) }
        return reply
    }

    /// The next long turn's middle to read ahead, newest turn first: its prompt seq and the
    /// `before` of the page it is missing next (nil: every one is on disk).
    private func nextMiddle(_ chat: Chat) async -> (after: Int, before: Int)? {
        for (after, before) in longTurns.sorted(by: { $0.key > $1.key }) {
            if case .fetch(let cursor) = await cache.next(Self.turnKey(chat.key, after: after), version: chat.version, from: before),
               cursor > after + 1 {
                return (after, cursor)
            }
        }
        return nil
    }

    static func reply(_ page: AgentChatPageCache.Page) -> JSONValue {
        .object(["events": .array(page.records), "hasMore": .bool(page.hasMore)])
    }

    // MARK: Reading ahead

    private func start() {
        guard task == nil, open, chat != nil else { return }
        guard anchor != nil || !longTurns.isEmpty else {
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
        while !Task.isCancelled, open, let chat {
            let anchor = self.anchor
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
            let next: AgentChatPageCache.Next = if let anchor { await cache.next(chat.key, version: chat.version, from: anchor) } else { .whole }
            // The chat may have changed, closed or been held while the disk was read.
            guard !Task.isCancelled, open, self.chat == chat, self.anchor == anchor else { continue }
            guard case .fetch(let before) = next else {
                // Every page above is on disk: the long turns' middles next, newest first.
                if let middle = await nextMiddle(chat) {
                    guard !Task.isCancelled, open, self.chat == chat, self.anchor == anchor else { continue }
                    if self.hold != nil { continue }
                    await readMiddle(middle, of: chat, pace: &pace, failedAt: &failedAt)
                    if state == .stopped { return }
                    continue
                }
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

    /// Reads one page of a long turn's middle ahead, before `middle.before`, and keeps it.
    private func readMiddle(_ middle: (after: Int, before: Int), of chat: Chat, pace: inout ChatPrefetchPace,
                            failedAt: inout (before: Int, tries: Int)?) async {
        guard let turnRequest else { return }
        let (after, before) = middle
        state = .reading(before: before)
        let asked = now()
        let size = conditions().turnRunning ? ChatPrefetchPace.minBytes
            : (turnPages[after] ?? 0) == 0 ? Self.turnFirstBytes : Self.turnFillBytes
        let key = Self.turnKey(chat.key, after: after)
        let place = TurnPlace(after: after, before: before)
        let flight = Task { [weak self] () -> Int? in
            guard let self, let reply = try? await turnRequest(after, before, size), !Task.isCancelled else { return nil }
            return await self.keep(reply, before: before, for: chat, key: key)
        }
        turnFlights[place] = flight
        let kept = await flight.value
        turnFlights[place] = nil
        if let kept, kept > 0 {
            pagesAhead += 1
            bytesAhead += kept
            turnPages[after, default: 0] += 1
            failedAt = nil
            pace.landed(bytes: kept, took: now() - asked)
        } else {
            let tries = (failedAt?.before == before ? failedAt?.tries ?? 0 : 0) + 1
            failedAt = (before, tries)
            pace.failed()
            if tries >= Self.triesAtOnePlace {
                state = .stopped
                log.error("pages ahead \(chat.version.sessionID, privacy: .public): stopped in the turn at \(after, privacy: .public) before \(before, privacy: .public) after \(tries, privacy: .public) tries")
                return
            }
        }
        await rest(pace.rest)
    }

    /// Keeps a page the Mac sent for `before`; the bytes written (nil: it is no page to keep).
    /// A reply whose `logStamp` differs says the log changed: the chat's pages start again on it.
    /// `key`: where (the chat's pages, or a long turn's middle, ``turnKey(_:after:)``).
    private func keep(_ reply: JSONValue, before: Int, for chat: Chat, key: String? = nil) async -> Int? {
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
        return await cache.write(key ?? chat.key, version: version, before: before, records: events, hasMore: hasMore,
                                 createdAt: reply["createdAt"]?.numberValue)
    }
}
