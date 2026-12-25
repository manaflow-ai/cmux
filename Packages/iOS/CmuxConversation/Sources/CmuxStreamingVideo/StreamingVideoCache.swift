import Foundation

/// The byte ranges of a file held so far: sorted, never overlapping or touching.
public struct ByteRanges: Sendable, Equatable {
    public private(set) var ranges: [Range<Int64>] = []

    public init(_ ranges: [Range<Int64>] = []) {
        for range in ranges { insert(range) }
    }

    public var byteCount: Int64 { ranges.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) } }

    public mutating func insert(_ range: Range<Int64>) {
        guard !range.isEmpty else { return }
        var merged = range
        var kept: [Range<Int64>] = []
        kept.reserveCapacity(ranges.count + 1)
        for existing in ranges {
            if existing.upperBound < merged.lowerBound || existing.lowerBound > merged.upperBound {
                kept.append(existing)
            } else {
                merged = min(existing.lowerBound, merged.lowerBound)..<max(existing.upperBound, merged.upperBound)
            }
        }
        kept.append(merged)
        kept.sort { $0.lowerBound < $1.lowerBound }
        ranges = kept
    }

    public func contains(_ range: Range<Int64>) -> Bool {
        range.isEmpty || ranges.contains { $0.lowerBound <= range.lowerBound && $0.upperBound >= range.upperBound }
    }

    /// The parts of `range` not held, in order.
    public func missing(in range: Range<Int64>) -> [Range<Int64>] {
        var gaps: [Range<Int64>] = []
        var cursor = range.lowerBound
        for held in ranges where held.upperBound > cursor && held.lowerBound < range.upperBound {
            if held.lowerBound > cursor { gaps.append(cursor..<held.lowerBound) }
            cursor = max(cursor, held.upperBound)
            if cursor >= range.upperBound { break }
        }
        if cursor < range.upperBound { gaps.append(cursor..<range.upperBound) }
        return gaps
    }
}

/// A streamed video's bytes on disk as they arrive: a sparse file the size of the video, and the
/// ranges of it written so far. The player's reads come from here; bytes not held yet come from
/// the source in runs, each one ordered read that hands its bytes over as they land
/// (``StreamingVideoSource/read(offset:length:receive:)``), so the bytes the player waits for
/// next never share the link with bytes it wants later.
///
/// What a run covers (Aziz's iPhone over the relay, 2026-12-17, where six half-megabyte reads at
/// once split the link and the next megabyte came last):
/// - a read the runs did not guess (a seek, a first read): a run from it, ``readAheadBytes`` long;
/// - playing on: the next run starts when the player is halfway into the last one, so the next
///   round trip hides behind the bytes still coming;
/// - a new stream: its start and its end (``StreamingVideoPolicy/tailBytes(of:)``) at once, since
///   a recording written as it went keeps its index after the media and the first frame needs
///   both; when the head says the index is elsewhere, that part at once too.
/// A miss cancels the runs no read waits on. Bytes stay for the next seek back. The file is in
/// Caches, removed with the cache (``StreamingVideo``).
public actor StreamingVideoCache {
    public nonisolated let source: any StreamingVideoSource
    /// Runs start and end on these boundaries, and the player's reads are answered a chunk at a time.
    public nonisolated let chunkBytes: Int
    public nonisolated let fileURL: URL
    /// How far a run reaches past the byte that started it (0: only the chunks a read touches).
    public nonisolated let readAheadBytes: Int64
    private var held = ByteRanges()
    private var runs: [UUID: Run] = [:]
    private var waiters: [UUID: Waiter] = [:]
    private var handle: FileHandle?
    private let clock = ContinuousClock()
    private let retryWindow: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    /// Whether the start and end of a new stream were asked for, and the head read for its index.
    private var opened = false
    private var headRead = false
    /// What was read from the source and how (DEBUG stats, the streaming report).
    public private(set) var fetchedBytes: Int64 = 0
    public private(set) var fetches = 0
    public private(set) var failures = 0
    /// DEBUG: what happened, in order, in milliseconds from the first event (the HUD's trace).
    public private(set) var trace: [String] = []
    private var traceStart: ContinuousClock.Instant?
    /// Set when a part went unanswered for the whole retry window: until then, a read of bytes
    /// not held fails at once, so the player's next request does not wait out another window
    /// (AVFoundation asks again after each failure, and the stream would buffer for ever).
    private var lostUntil: ContinuousClock.Instant?
    /// Set when the file changed or its bytes made no sense: every later read fails with it.
    private var gone: (any Error)?
    /// How long a lost stream fails at once before it tries the link again.
    static let lostFor: Duration = .seconds(60)

    /// One ordered read: `range`, of which everything before `next` has arrived.
    private struct Run {
        var range: Range<Int64>
        var next: Int64
        var task: Task<Void, Never>?
        /// Its end was moved in while it read (``StreamingVideoCache/trim(before:)``): bytes past
        /// the new end end it, not fail it.
        var trimmed = false
        var remaining: Range<Int64> { next..<range.upperBound }
    }

    /// A read waiting for `range` to be held.
    private struct Waiter {
        let range: Range<Int64>
        let continuation: CheckedContinuation<Void, any Error>
    }

    public init(source: any StreamingVideoSource, chunkBytes: Int = 512 * 1024, directory: URL? = nil,
                readAheadBytes: Int64 = 0,
                retryWindow: Duration = StreamingVideoPolicy.retryWindow,
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.source = source
        self.chunkBytes = max(16 * 1024, chunkBytes)
        self.readAheadBytes = max(0, readAheadBytes)
        let folder = directory ?? StreamingVideoCache.defaultDirectory
        self.fileURL = folder.appendingPathComponent(StreamingVideoCache.fileName(for: source.cacheKey))
        self.retryWindow = retryWindow
        self.sleep = sleep
    }

    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("streaming-video", isDirectory: true)
    }

    /// A file name for `key` that holds no path characters.
    static func fileName(for key: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in key.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return String(format: "%016llx.part", hash)
    }

    public var heldRanges: ByteRanges { held }

    /// DEBUG: adds `event` to ``trace`` (at most 160 events).
    public func note(_ event: String) {
        #if DEBUG
        let start = traceStart ?? clock.now
        traceStart = start
        guard trace.count < 160 else { return }
        let elapsed = clock.now - start
        let ms = elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000
        trace.append("\(ms):\(event)")
        #endif
    }

    /// Bytes `offset..<offset+length`, cut to the file's end: read from disk, the missing ones
    /// fetched first.
    public func data(offset: Int64, length: Int) async throws -> Data {
        let end = min(source.byteCount, offset + Int64(length))
        guard offset >= 0, offset < end else { return Data() }
        try await ensure(offset..<end)
        return try readHeld(offset..<end)
    }

    /// Makes `range` held: runs for what is neither held nor coming, then a wait for it.
    public func ensure(_ range: Range<Int64>) async throws {
        guard !range.isEmpty else { return }
        if !opened {
            opened = true
            openStream()
        }
        while !held.contains(range) {
            try Task.checkCancellation()
            if let gone { throw gone }
            if let lostUntil, clock.now < lostUntil { throw StreamingVideoError.unavailable("the Mac stopped answering") }
            let gap = held.missing(in: range)[0]
            if !isComingSoon(gap.lowerBound) {
                // A miss: what the runs did not guess, or a run brings only after much else (a seek
                // ahead into a long run). They give it the link.
                trim(before: gap.lowerBound)
                dropUnwanted()
                startRun(at: gap.lowerBound, through: range.upperBound)
            }
            readAhead(past: range)
            try await wait(for: range)
        }
        readAhead(past: range)
    }

    // MARK: Runs

    private var size: Int64 { source.byteCount }

    private func alignDown(_ offset: Int64) -> Int64 { offset / Int64(chunkBytes) * Int64(chunkBytes) }

    private func alignUp(_ offset: Int64) -> Int64 {
        min(size, (offset + Int64(chunkBytes) - 1) / Int64(chunkBytes) * Int64(chunkBytes))
    }

    /// Whether a run will bring the byte at `offset`.
    private func isComing(_ offset: Int64) -> Bool {
        runs.values.contains { $0.remaining.contains(offset) }
    }

    /// Whether a run brings the byte at `offset` within ``StreamingVideoPolicy/soonBytes`` of
    /// where it reads now: nearer than a new read's round trip would.
    private func isComingSoon(_ offset: Int64) -> Bool {
        runs.values.contains { $0.remaining.contains(offset) && offset - $0.next < StreamingVideoPolicy.soonBytes }
    }

    /// Ends each run that would bring `offset` only later at `offset`'s chunk, so a run started there
    /// reads it now and the old one stops short of it; one that has not got that far before is ended.
    private func trim(before offset: Int64) {
        for (id, run) in runs where run.remaining.contains(offset) {
            let cut = max(alignDown(offset), run.next)
            if cut <= run.next {
                run.task?.cancel()
                runs[id] = nil
                note("x\(run.next / 1024)k")
            } else {
                runs[id]?.range = run.range.lowerBound..<cut
                runs[id]?.trimmed = true
                note("t\(run.range.lowerBound / 1024)k-\(cut / 1024)k")
            }
        }
    }

    /// A new stream: its start, and with a read ahead its end too (the index of a recording
    /// written as it went).
    private func openStream() {
        guard readAheadBytes > 0 else { return }
        startRun(at: 0, through: min(size, readAheadBytes))
        let tail = StreamingVideoPolicy.tailBytes(of: size)
        if tail > 0, size - tail > readAheadBytes {
            startRun(at: alignDown(size - tail), through: size)
        }
    }

    /// A run from `offset`'s chunk to at least `upTo` (and the read ahead past `offset`), stopping
    /// at the first byte already held or coming.
    private func startRun(at offset: Int64, through upTo: Int64) {
        // From the chunk's start when nothing before `offset` in it is held or coming, else from `offset`.
        var start = alignDown(offset)
        if start < offset, held.missing(in: start..<offset) != [start..<offset]
            || runs.values.contains(where: { $0.remaining.overlaps(start..<offset) }) {
            start = offset
        }
        guard start < size, !held.contains(start..<start + 1), !isComing(start) else { return }
        var end = alignUp(max(upTo, start + readAheadBytes))
        if end <= start { end = alignUp(start + 1) }
        if let held = held.ranges.first(where: { $0.lowerBound > start }) { end = min(end, held.lowerBound) }
        for run in runs.values where run.range.lowerBound > start { end = min(end, run.range.lowerBound) }
        guard start < end else { return }
        let id = UUID()
        runs[id] = Run(range: start..<end, next: start)
        note("r\(start / 1024)k+\((end - start) / 1024)k")
        runs[id]?.task = Task { await self.perform(id) }
    }

    /// Playing on: the next run starts while the player is halfway into the last, so its round
    /// trip hides behind the bytes still coming. At most ``StreamingVideoPolicy/maximumParallelReads``.
    private func readAhead(past range: Range<Int64>) {
        guard readAheadBytes > 0, runs.count < StreamingVideoPolicy.maximumParallelReads else { return }
        var covered = range.upperBound
        while covered < size {
            if let held = held.ranges.first(where: { $0.contains(covered) }) {
                covered = held.upperBound
            } else if let run = runs.values.first(where: { $0.remaining.contains(covered) }) {
                covered = run.range.upperBound
            } else {
                break
            }
        }
        guard covered < size, covered < range.upperBound + readAheadBytes / 2 else { return }
        startRun(at: covered, through: covered + readAheadBytes)
    }

    /// Cancels the runs no waiting read needs: the read ahead of a place the player left.
    private func dropUnwanted() {
        for (id, run) in runs where !waiters.values.contains(where: { $0.range.overlaps(run.remaining) }) {
            run.task?.cancel()
            runs[id] = nil
            note("x\(run.next / 1024)k")
        }
    }

    /// Reads a run from its next byte until it is done, again after a failure (a link that drops
    /// and comes back) until ``retryWindow`` passes with no byte; a changed file fails at once.
    private func perform(_ id: UUID) async {
        var lastProgress = clock.now
        var delay: Duration = .milliseconds(250)
        while let run = runs[id], run.next < run.range.upperBound {
            if let lostUntil, clock.now < lostUntil {
                finish(id, error: StreamingVideoError.unavailable("the Mac stopped answering"))
                return
            }
            let before = run.next
            do {
                fetches += 1
                try await source.read(offset: run.next, length: Int(run.range.upperBound - run.next)) { bytes in
                    try await self.received(bytes, for: id)
                }
                guard let after = runs[id] else { return }
                if after.next < after.range.upperBound { throw StreamingVideoError.malformed }
            } catch is TrimmedRun {
                break
            } catch is CancellationError where Task.isCancelled || runs[id] == nil {
                finish(id, error: nil)
                return
            } catch let error as StreamingVideoError where error == .changed || error == .malformed {
                failures += 1
                gone = error
                finish(id, error: error)
                return
            } catch {
                guard runs[id] != nil else { return }
                failures += 1
                if let now = runs[id]?.next, now > before { lastProgress = clock.now; delay = .milliseconds(250) }
                if clock.now - lastProgress + delay > retryWindow {
                    lostUntil = clock.now + Self.lostFor
                    finish(id, error: error)
                    return
                }
                do { try await sleep(delay) } catch {
                    finish(id, error: nil)
                    return
                }
                delay = min(delay * 2, .seconds(4))
            }
        }
        if let run = runs[id] { note("g\(run.range.lowerBound / 1024)k") }
        finish(id, error: nil)
    }

    /// Bytes of run `id` arrived: written, held, and the reads they complete resumed.
    private func received(_ bytes: Data, for id: UUID) throws {
        try Task.checkCancellation()
        guard var run = runs[id] else { throw CancellationError() }
        guard !bytes.isEmpty else { throw StreamingVideoError.malformed }
        var bytes = bytes
        if run.next + Int64(bytes.count) > run.range.upperBound {
            // A trimmed run keeps the part before its new end; any other overrun is a bad answer.
            guard run.trimmed else { throw StreamingVideoError.malformed }
            bytes = bytes.prefix(Int(max(0, run.range.upperBound - run.next)))
        }
        if bytes.isEmpty { throw TrimmedRun() }
        try write(bytes, at: run.next)
        held.insert(run.next..<run.next + Int64(bytes.count))
        if run.next == run.range.lowerBound { note("b\(run.next / 1024)k") }
        run.next += Int64(bytes.count)
        runs[id] = run
        fetchedBytes += Int64(bytes.count)
        lostUntil = nil
        resumeHeld()
        if !headRead, held.contains(0..<min(size, 64 * 1024)) { readHead() }
        if run.trimmed, run.next >= run.range.upperBound { throw TrimmedRun() }
    }

    /// A trimmed run reached its new end: its read stops there.
    private struct TrimmedRun: Error {}

    /// The run ended (done, cancelled, or failed for good): a read whose next byte nothing brings
    /// now fails with it, or looks again (and starts a run) when it ended without an error.
    private func finish(_ id: UUID, error: (any Error)?) {
        runs[id]?.task = nil
        guard runs.removeValue(forKey: id) != nil else { return }
        if error != nil { note("e") }
        for (key, waiter) in waiters {
            guard let first = held.missing(in: waiter.range).first, !isComing(first.lowerBound) else { continue }
            waiters[key] = nil
            if let error { waiter.continuation.resume(throwing: error) } else { waiter.continuation.resume() }
        }
    }

    // MARK: Waiting

    private func wait(for range: Range<Int64>) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if held.contains(range) {
                    continuation.resume()
                } else if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if let first = held.missing(in: range).first, !isComing(first.lowerBound) {
                    // Nothing brings the next byte (its run failed or was cancelled): look again.
                    continuation.resume()
                } else {
                    waiters[id] = Waiter(range: range, continuation: continuation)
                }
            }
        } onCancel: {
            Task { await self.cancelWait(id) }
        }
    }

    private func cancelWait(_ id: UUID) {
        waiters.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError())
    }

    /// Resumes each read whose bytes are all held, and each whose next byte nothing brings any more.
    private func resumeHeld() {
        for (key, waiter) in waiters {
            if held.contains(waiter.range) {
                waiters[key] = nil
                waiter.continuation.resume()
            }
        }
    }

    // MARK: The movie's index

    /// The head is here: when the movie's index comes after the media and the end's run does not
    /// bring it, a run for it now.
    private func readHead() {
        headRead = true
        guard readAheadBytes > 0,
              let head = try? readHeld(0..<min(size, 64 * 1024)),
              let offset = Self.indexOffset(after: head, fileSize: size),
              !held.contains(offset..<min(size, offset + 8)), !isComing(offset) else { return }
        startRun(at: offset, through: min(size, offset + Int64(chunkBytes)))
    }

    /// Where the first top-level box past `head` starts when `head` holds no `moov` (the index) and
    /// a box runs past its end (the media, `mdat`): the index follows it. Nil when the index is in
    /// `head` already (a file made for streaming) or the boxes don't parse.
    public static func indexOffset(after head: Data, fileSize: Int64) -> Int64? {
        func word(_ at: Int, _ count: Int) -> UInt64 {
            head[head.startIndex + at..<head.startIndex + at + count].reduce(0) { $0 << 8 | UInt64($1) }
        }
        var offset = 0
        while offset + 8 <= head.count {
            var size = Int64(word(offset, 4))
            let type = String(decoding: head[head.startIndex + offset + 4..<head.startIndex + offset + 8], as: UTF8.self)
            if type == "moov" { return nil }
            if size == 1 {
                guard offset + 16 <= head.count else { return nil }
                size = Int64(clamping: word(offset + 8, 8))
            } else if size == 0 {
                return nil
            }
            guard size >= 8 else { return nil }
            let next = Int64(offset) + size
            if next >= Int64(head.count) { return next < fileSize ? next : nil }
            offset = Int(next)
        }
        return nil
    }

    // MARK: The file

    private func openHandle() throws -> FileHandle {
        if let handle { return handle }
        let manager = FileManager.default
        try manager.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        // A file left by an earlier run holds bytes this run cannot vouch for: start empty.
        try? manager.removeItem(at: fileURL)
        guard manager.createFile(atPath: fileURL.path, contents: nil) else {
            throw StreamingVideoError.unavailable("Couldn't save the video on this device.")
        }
        let opened = try FileHandle(forUpdating: fileURL)
        handle = opened
        return opened
    }

    private func write(_ bytes: Data, at offset: Int64) throws {
        let handle = try openHandle()
        try handle.seek(toOffset: UInt64(offset))
        try handle.write(contentsOf: bytes)
    }

    private func readHeld(_ range: Range<Int64>) throws -> Data {
        let handle = try openHandle()
        try handle.seek(toOffset: UInt64(range.lowerBound))
        let data = try handle.read(upToCount: Int(range.upperBound - range.lowerBound)) ?? Data()
        guard data.count == Int(range.upperBound - range.lowerBound) else { throw StreamingVideoError.malformed }
        return data
    }

    /// Closes and removes the file (the stream is gone).
    public func discard() {
        for run in runs.values { run.task?.cancel() }
        runs = [:]
        for waiter in waiters.values { waiter.continuation.resume(throwing: CancellationError()) }
        waiters = [:]
        opened = false
        headRead = false
        gone = nil
        lostUntil = nil
        try? handle?.close()
        handle = nil
        held = ByteRanges()
        try? FileManager.default.removeItem(at: fileURL)
    }
}
