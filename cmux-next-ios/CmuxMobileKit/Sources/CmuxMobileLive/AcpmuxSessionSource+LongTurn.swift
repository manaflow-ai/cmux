import CmuxMobileAgentChat
import Foundation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "acpmux")

/// An older turn longer than a page, as an older page showed it: its prompt and its newest
/// records (`AcpmuxSessionSource+TurnStart.swift`), and where its middle is.
struct AcpmuxLongTurn: Sendable {
    var turnID: String
    /// The turn's prompt record.
    var prompt: JSONValue
    /// Its records read after the middle, oldest first.
    var tail: [JSONValue]
    var missing: MissingSteps
}

/// What one long turn's middle read holds so far (``AcpmuxSessionSource/loadMissingSteps(turnID:_:)``).
/// Only chat events are kept, mapped off the main actor as each read lands, never the raw records.
@MainActor
final class AcpmuxLongTurnFill {
    let turnID: String
    /// The prompt's seq: the middle is after it.
    let after: Int
    /// The oldest record of the turn's newest records: the middle is before it.
    let tailFrom: Int
    /// The prompt's events and the newest records' (nil until read: a fill asked for a turn this
    /// source did not show, its turns restored from disk).
    var head: Task<[AgentSessionEvent], Never>?
    var tail: Task<[AgentSessionEvent], Never>?
    /// Each read of the middle, newest first: its events, and how many records it held.
    var chunks: [(events: Task<[AgentSessionEvent], Never>, records: Int)] = []
    /// The oldest record read of the middle (`tailFrom` before the first read).
    var below: Int
    /// Every record of the middle is read.
    var done = false
    /// Reads put in the turn shown, and their records.
    var shownChunks = 0
    var shownRecords = 0
    /// The turn's loading row is on screen: what lands next shows at once.
    var wanted = false
    var task: Task<Void, Never>?
    /// Counts the fills started: an ended one clears `task` only when none started after it.
    var runs = 0
    var failures = 0
    /// Reads made from the Mac or the disk (tests, the log).
    var reads = 0
    /// When the first ask came (the log's time to each part).
    var askedAt: ContinuousClock.Instant?
    #if DEBUG
    /// Each step of the fill, in ms after the first ask (tests, `LONGTURN_TRACE`).
    var trace: [String] = []
    func mark(_ step: String) {
        let at = askedAt.map { ContinuousClock.now - $0 } ?? .zero
        let ms = Int(Double(at.components.seconds) * 1000 + Double(at.components.attoseconds) / 1e15)
        trace.append("\(ms) ms \(step)")
    }
    #else
    func mark(_ step: String) {}
    #endif

    init(turnID: String, after: Int, before: Int) {
        self.turnID = turnID
        self.after = after
        tailFrom = before
        below = before
    }

    var readRecords: Int { chunks.reduce(0) { $0 + $1.records } }
}

/// A long older turn's middle: read when its opened fold's loading row is drawn, newest first,
/// and put in the turn shown as it comes (Aziz, 2026-12-18: no turn that opens looking whole
/// without its steps, and "make it as fast as possible").
///
/// - The first read is the reader's size (`olderBytes`), next to the records shown, so the screen
///   above them fills after one round trip; the reads after it grow to
///   ``ChatPagePrefetcher/turnFillBytes``, one already on the wire while the last is mapped.
/// - Each read comes off this phone's disk when the read-ahead kept it
///   (``ChatPagePrefetcher/turnPage(after:before:maxBytes:)``), else from the Mac.
/// - The turn is rebuilt from its prompt with every record read, in order
///   (``AgentSessionEvent/turnRebuilt(turnId:events:missing:)``), never merged: a tool call begun
///   in the middle and ended in the newest records is whole only that way. It is rebuilt after the
///   first read, whenever the loading row is on screen, once what is read but not shown is as much
///   as what is shown (so a whole turn is rebuilt a few times, not once per read), and at the end.
/// - A read that fails or stalls (``AcpmuxHub/steady``'s recovery, its deadline) is asked again
///   after ``retryDelay(afterFailures:)``; the fill stops only when no chat reads this source.
extension AcpmuxSessionSource {
    /// A read of a turn's middle holds at most this many records (its bytes bound it first).
    static let turnPageLimit = 20_000

    /// An older page showed `long`: its middle is read when asked, and kept ahead on disk.
    func noteLongTurn(_ long: AcpmuxLongTurn) {
        let mapper = recordMapper
        let fill = longTurnFills[long.turnID] ?? AcpmuxLongTurnFill(turnID: long.turnID, after: long.missing.after, before: long.missing.before)
        if fill.head == nil {
            let prompt = long.prompt, tail = long.tail
            fill.head = Task.detached(priority: .userInitiated) { mapper.map(prompt) }
            fill.tail = Task.detached(priority: .userInitiated) { tail.flatMap(mapper.map) }
        }
        longTurnFills[long.turnID] = fill
        keptAhead?.noteLongTurn(after: long.missing.after, before: long.missing.before)
    }

    public func loadMissingSteps(turnID: String, _ missing: MissingSteps) {
        let fill: AcpmuxLongTurnFill
        if let known = longTurnFills[turnID], known.after == missing.after {
            fill = known
        } else {
            fill = AcpmuxLongTurnFill(turnID: turnID, after: missing.after, before: missing.before)
            longTurnFills[turnID] = fill
        }
        if fill.askedAt == nil { fill.askedAt = .now }
        // The chat shows less of the turn than is read (a reader that came after, reads that
        // landed while the row was off screen): it gets what is read now. Else what lands next
        // shows at once: the row waits on it.
        let behind = !fill.chunks.isEmpty && (fill.shownChunks < fill.chunks.count || missing.before > fill.below)
        if fill.done || behind { Task { await self.showLongTurn(fill) } }
        if !behind { fill.wanted = true }
        startFill(fill)
    }

    /// Starts a run of `fill` unless one runs or the middle is whole.
    func startFill(_ fill: AcpmuxLongTurnFill) {
        guard fill.task == nil, !fill.done else { return }
        fill.runs += 1
        let run = fill.runs
        fill.task = Task { [weak self] in
            await self?.fillLongTurn(fill, run: run)
            if fill.runs == run { fill.task = nil }
        }
    }

    /// Reads the middle of `fill`'s turn, newest first, until it is whole or nobody reads the chat.
    /// `run`: this run's number; a read that lands after a newer run started is dropped, so a
    /// stretch of the middle is never added twice.
    private func fillLongTurn(_ fill: AcpmuxLongTurnFill, run: Int) async {
        let mapper = recordMapper
        var next: Task<JSONValue, any Error>?
        var nextBefore = fill.below
        defer { next?.cancel() }
        while !Task.isCancelled, !fill.done {
            do {
                if fill.head == nil || fill.tail == nil { try await readEnds(fill) }
                let before = fill.below
                let read = next.flatMap { nextBefore == before ? $0 : nil } ?? startRead(fill, before: before)
                next = nil
                // A fill that stops (nobody reads the chat) stops its read on the wire too.
                let reply = try await withTaskCancellationHandler { try await read.value } onCancel: { read.cancel() }
                // Stopped meanwhile, or another run read this stretch: its records are not added.
                guard !Task.isCancelled, fill.runs == run, fill.below == before else { return }
                fill.reads += 1
                let events = reply["events"]?.arrayValue ?? []
                fill.mark("read \(fill.reads) answered: \(events.count) records")
                let hasMore = reply["hasMore"] == .bool(true)
                // Only the middle's records (a Mac that reads past `afterSeq` sends the turn above too).
                let middle = events.filter { (Self.firstSeq($0) ?? 0) > Double(fill.after) && (Self.firstSeq($0) ?? .infinity) < Double(before) }
                let oldest = middle.first.flatMap(Self.firstSeq).map { Int($0) }
                // A page that promises more and does not move toward the prompt is a failed read.
                if hasMore, middle.count == events.count, oldest == nil { throw StalledMiddle() }
                let readNumber = fill.reads
                fill.chunks.append((Task.detached(priority: .userInitiated) { [weak fill] in
                    let events = middle.flatMap(mapper.map)
                    let note = "read \(readNumber) mapped: \(events.count) events"
                    await fill?.mark(note)
                    return events
                }, middle.count))
                fill.below = oldest ?? fill.after + 1
                fill.done = !hasMore || middle.count < events.count || fill.below <= fill.after + 1
                fill.failures = 0
                // The next read goes out now; this one is mapped and shown while it is on the wire.
                if !fill.done {
                    nextBefore = fill.below
                    next = startRead(fill, before: fill.below)
                }
                let unshown = fill.readRecords - fill.shownRecords
                if fill.shownChunks == 0 || fill.wanted || fill.done || unshown >= fill.shownRecords {
                    await showLongTurn(fill)
                }
            } catch {
                next?.cancel()
                next = nil
                guard !Task.isCancelled else { return }
                fill.failures += 1
                let wait = Self.retryDelay(afterFailures: fill.failures)
                log.info("turn \(fill.turnID, privacy: .public) middle before \(fill.below, privacy: .public): failed \(fill.failures, privacy: .public) in a row, again in \(wait, privacy: .public)")
                // The pace of a read that keeps failing, as an older page's (`earlierRetryAt`).
                try? await Task.sleep(for: wait)
            }
        }
    }

    private struct StalledMiddle: Error {}

    /// One read of the middle before `before`: the reader's size first and while its row is on
    /// screen, bigger after.
    private func startRead(_ fill: AcpmuxLongTurnFill, before: Int) -> Task<JSONValue, any Error> {
        let size = fill.chunks.isEmpty || fill.wanted ? Self.olderBytes
            : fill.chunks.count == 1 ? ChatPagePrefetcher.turnFirstBytes : ChatPagePrefetcher.turnFillBytes
        let after = fill.after, sessionID = sessionID
        let ahead = keptAhead
        let hub = linkHub
        fill.mark("read \(fill.reads + 1) asked before \(before), \(size) bytes")
        return Task { @MainActor [weak fill] in
            fill?.mark("read before \(before) leaves")
            if let ahead { return try await ahead.turnPage(after: after, before: before, maxBytes: size) }
            guard let hub else { throw CancellationError() }
            return try await Self.turnPage(hub, sessionID: sessionID, after: after, before: before, maxBytes: size)
        }
    }

    /// A turn this source did not show (its turns came off disk): its prompt, and its records from
    /// the middle's end to the next prompt, read from the Mac.
    private func readEnds(_ fill: AcpmuxLongTurnFill) async throws {
        guard let hub = linkHub else { throw CancellationError() }
        let mapper = recordMapper
        let shape = Self.lean([
            "sessionId": .string(sessionID), "toolOutputMaxBytes": .number(Double(Self.toolOutputMaxBytes)),
            "kinds": Self.kinds(hub), "joinChunks": .bool(true),
        ], hub)
        var prompt = shape
        prompt["afterSeq"] = .number(Double(fill.after - 1))
        prompt["beforeSeq"] = .number(Double(fill.after + 1))
        prompt["limit"] = .number(1)
        let head = try await hub.request("_acpmux/events", .object(prompt), timeout: Self.pageTimeout)["events"]?.arrayValue ?? []
        var tail: [JSONValue] = []
        var cursor = fill.tailFrom - 1
        reading: while true {
            var forward = shape
            forward["afterSeq"] = .number(Double(cursor))
            forward["limit"] = .number(Double(Self.turnPageLimit))
            forward["maxBytes"] = .number(Double(ChatPagePrefetcher.turnFillBytes))
            let reply = try await hub.request("_acpmux/events", .object(forward), timeout: Self.pageTimeout)
            let events = reply["events"]?.arrayValue ?? []
            for record in events {
                if Self.isPrompt(record) { break reading }
                tail.append(record)
            }
            guard reply["hasMore"] == .bool(true), let last = events.last?["seq"]?.numberValue, Int(last) > cursor else { break }
            cursor = Int(last)
        }
        fill.head = Task.detached(priority: .userInitiated) { head.flatMap(mapper.map) }
        fill.tail = Task.detached(priority: .userInitiated) { tail.flatMap(mapper.map) }
    }

    /// Puts the turn in the chat again with every record of it read: prompt, middle (oldest
    /// first), newest records.
    private func showLongTurn(_ fill: AcpmuxLongTurnFill) async {
        guard let head = fill.head, let tail = fill.tail else { return }
        let chunks = fill.chunks
        let done = fill.done, below = fill.below
        // Another show with as much or more went first: this one is older.
        guard chunks.count >= fill.shownChunks || done else { return }
        fill.mark("show \(chunks.count) reads: start")
        var events = await head.value
        for chunk in chunks.reversed() { events += await chunk.events.value }
        events += await tail.value
        fill.mark("show \(chunks.count) reads: \(events.count) events joined")
        guard chunks.count >= fill.shownChunks else { return }
        fill.shownChunks = chunks.count
        fill.shownRecords = chunks.reduce(0) { $0 + $1.records }
        fill.wanted = false
        let missing = done ? nil : MissingSteps(after: fill.after, before: below)
        let since = fill.askedAt.map { ContinuousClock.now - $0 }
        log.info("turn \(fill.turnID, privacy: .public): \(fill.shownRecords, privacy: .public) records of its middle shown after \(fill.reads, privacy: .public) reads, \(since.map { "\($0)" } ?? "-", privacy: .public) after the ask, whole \(done, privacy: .public)")
        yieldToReaders(.turnRebuilt(turnId: fill.turnID, events: events, missing: missing))
        fill.mark("show \(chunks.count) reads: yielded")
    }

    /// One read of a long turn's middle from the Mac: its records after `after` (the prompt's seq)
    /// and before `before`, the newest first, at most `maxBytes`, as the chat shows them.
    static func turnPage(_ hub: AcpmuxHub, sessionID: String, after: Int, before: Int, maxBytes: Int) async throws -> JSONValue {
        try await hub.request("_acpmux/events", .object(lean([
            "sessionId": .string(sessionID), "afterSeq": .number(Double(after)), "beforeSeq": .number(Double(before)),
            "limit": .number(Double(turnPageLimit)), "maxBytes": .number(Double(maxBytes)),
            "toolOutputMaxBytes": .number(Double(toolOutputMaxBytes)), "kinds": kinds(hub),
            "joinChunks": .bool(true),
        ], hub)), timeout: pageTimeout)
    }
}
