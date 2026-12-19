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
/// ranges of it written so far. The player's reads come from here; a part not held yet is read
/// from the source in whole chunks (``chunkBytes``), each once even when the player asks for it
/// twice at the same time (playback and a seek's look ahead), and the bytes stay for the next
/// seek back. The file is in Caches, removed with the cache (``StreamingVideo``).
public actor StreamingVideoCache {
    public nonisolated let source: any StreamingVideoSource
    public nonisolated let chunkBytes: Int
    public nonisolated let fileURL: URL
    private var held = ByteRanges()
    private var inflight: [Int64: Task<Void, any Error>] = [:]
    /// How many chunks past the one a read waits for are fetched at the same time (``readAheadBytes``
    /// in chunks). Each read from the Mac is a round trip (the link opens a channel, the Mac answers
    /// with a header, then the bytes), so one chunk at a time caps a stream at a chunk per round
    /// trip: over the relay, about 1 Mbit/s for an 8 Mbit/s video (Aziz's iPhone, 2026-12-17).
    /// Several at once fill the link instead.
    public nonisolated let readAheadChunks: Int
    /// The chunk each running ``ensure`` waits on; every other fetch is read ahead, which a miss
    /// (``dropReadAhead()``) cancels.
    private var waiting: [UUID: Int64] = [:]
    /// Whether the first chunk was read and the movie's index found (``indexOffset(after:fileSize:)``).
    private var headRead = false
    /// The chunk holding the movie's index when it comes after the media (a recording written as it
    /// went, a Mac's screen recording): fetched as soon as the head says where, and no read ahead
    /// starts before it is held, since the first frame needs it and nothing guessed.
    private var indexChunk: Int64?
    /// Which fetch an ``inflight`` entry is, so a cancelled one that ends late leaves a newer one.
    private var tokens: [Int64: UUID] = [:]
    private var handle: FileHandle?
    private let clock = ContinuousClock()
    private let retryWindow: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    /// What was read from the source and how (DEBUG stats, the streaming report).
    public private(set) var fetchedBytes: Int64 = 0
    public private(set) var fetches = 0
    public private(set) var failures = 0
    /// DEBUG: what happened, in order, in milliseconds from the first event (the HUD's trace).
    public private(set) var trace: [String] = []
    private var traceStart: ContinuousClock.Instant?

    /// DEBUG: adds `event` to ``trace`` (at most 120 events).
    public func note(_ event: String) {
        #if DEBUG
        let start = traceStart ?? clock.now
        traceStart = start
        guard trace.count < 120 else { return }
        let elapsed = clock.now - start
        let ms = elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000
        trace.append("\(ms):\(event)")
        #endif
    }
    /// Set when a part went unanswered for the whole retry window: until then, a read of bytes
    /// not held fails at once, so the player's next request does not wait out another window
    /// (AVFoundation asks again after each failure, and the stream would buffer for ever).
    private var lostUntil: ContinuousClock.Instant?
    /// How long a lost stream fails at once before it tries the link again.
    static let lostFor: Duration = .seconds(60)

    public init(source: any StreamingVideoSource, chunkBytes: Int = 512 * 1024, directory: URL? = nil,
                readAheadBytes: Int64 = 0,
                retryWindow: Duration = StreamingVideoPolicy.retryWindow,
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.source = source
        self.chunkBytes = max(16 * 1024, chunkBytes)
        let aheadChunks: Int64 = max(0, readAheadBytes) / Int64(self.chunkBytes)
        let mostAhead: Int64 = Int64(StreamingVideoPolicy.maximumParallelReads - 1)
        self.readAheadChunks = Int(min(mostAhead, aheadChunks))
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

    /// Bytes `offset..<offset+length`, cut to the file's end: read from disk, the missing chunks
    /// fetched first.
    public func data(offset: Int64, length: Int) async throws -> Data {
        let end = min(source.byteCount, offset + Int64(length))
        guard offset >= 0, offset < end else { return Data() }
        try await ensure(offset..<end)
        return try readHeld(offset..<end)
    }

    /// Makes `range` held, fetching each chunk it touches that is not, and starting the chunks of
    /// the read ahead (``readAheadChunks``) beside them so the next reads find them held or coming.
    public func ensure(_ range: Range<Int64>) async throws {
        guard !range.isEmpty else { return }
        let size = Int64(chunkBytes)
        let last = (range.upperBound - 1) / size
        let id = UUID()
        defer { waiting[id] = nil }
        var index = range.lowerBound / size
        var retries = 0
        while index <= last {
            try Task.checkCancellation()
            waiting[id] = index
            if inflight[index] == nil, !held.contains(chunk(index)) {
                // A miss: the player wants bytes the read ahead did not guess (a seek, or the movie's
                // index at the file's end before its first frame). The guesses give it the link.
                dropReadAhead()
            }
            startWindow(from: index)
            if !held.contains(chunk(index)) {
                let task = inflight[index] ?? start(index)
                do {
                    try await task.value
                } catch is CancellationError where !Task.isCancelled && retries < 3 {
                    // Another read's miss cancelled this fetch between its check and this read's
                    // wait: fetch it again.
                    retries += 1
                    continue
                }
            }
            retries = 0
            index += 1
        }
    }

    private var lastChunk: Int64 { max(0, (source.byteCount - 1) / Int64(chunkBytes)) }

    private func chunk(_ index: Int64) -> Range<Int64> {
        let size = Int64(chunkBytes)
        return index * size..<min(source.byteCount, (index + 1) * size)
    }

    /// Starts `index` and the read ahead past it that is neither held nor coming, at most
    /// ``StreamingVideoPolicy/maximumParallelReads`` at once, none past the file's end.
    private func startWindow(from index: Int64) {
        let end = min(lastChunk, index + Int64(readAheadChunks))
        guard index <= end else { return }
        // The read ahead waits for the head and the movie's index: the first frame needs those.
        let indexHeld = indexChunk.map { held.contains(chunk($0)) } ?? true
        let headPending = !headRead && (index == 0 || inflight[0] != nil)
        let last = !headPending && indexHeld ? end : index
        for next in index...last where inflight[next] == nil && !held.contains(chunk(next)) {
            if next > index, inflight.count >= StreamingVideoPolicy.maximumParallelReads { break }
            _ = start(next)
        }
    }

    /// One chunk's fetch, which clears its own entry when it ends (its reader may have gone).
    private func start(_ index: Int64) -> Task<Void, any Error> {
        let chunk = self.chunk(index)
        let token = UUID()
        let task = Task {
            defer { self.finished(index, token: token) }
            try await self.fetch(chunk)
        }
        inflight[index] = task
        tokens[index] = token
        return task
    }

    private func finished(_ index: Int64, token: UUID) {
        guard tokens[index] == token else { return }
        tokens[index] = nil
        inflight[index] = nil
    }

    /// Cancels every fetch no running read waits on: the read ahead, so the chunk a miss needs
    /// gets the link to itself. The movie's index stays: the first frame needs it.
    private func dropReadAhead() {
        var wanted = Set(waiting.values)
        if let indexChunk { wanted.insert(indexChunk) }
        for (index, task) in inflight where !wanted.contains(index) {
            task.cancel()
            inflight[index] = nil
            tokens[index] = nil
        }
    }

    private func fetch(_ chunk: Range<Int64>) async throws {
        for gap in held.missing(in: chunk) {
            let bytes = try await readRetrying(gap)
            try write(bytes, at: gap.lowerBound)
            held.insert(gap.lowerBound..<gap.lowerBound + Int64(bytes.count))
        }
        if chunk.lowerBound == 0, !headRead { readHead(chunk) }
    }

    /// The first chunk is here: when the movie's index comes after the media, fetch its chunk now,
    /// beside the player's next read, instead of after the player found it missing.
    private func readHead(_ chunk: Range<Int64>) {
        headRead = true
        guard let head = try? readHeld(chunk),
              let offset = Self.indexOffset(after: head, fileSize: source.byteCount) else { return }
        let index = offset / Int64(chunkBytes)
        indexChunk = index
        if inflight[index] == nil, !held.contains(self.chunk(index)) { _ = start(index) }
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

    /// One part from the source, read again after a failure (a link that dropped and comes
    /// back) until ``retryWindow`` has passed with no answer. A changed file fails at once.
    private func readRetrying(_ gap: Range<Int64>) async throws -> Data {
        if let lostUntil, clock.now < lostUntil { throw StreamingVideoError.unavailable("the Mac stopped answering") }
        let started = clock.now
        var delay: Duration = .milliseconds(250)
        while true {
            try Task.checkCancellation()
            do {
                note("r\(gap.lowerBound / 1024)k+\((gap.upperBound - gap.lowerBound) / 1024)k")
                let bytes = try await source.read(offset: gap.lowerBound, length: Int(gap.upperBound - gap.lowerBound))
                note("g\(gap.lowerBound / 1024)k")
                fetches += 1
                guard !bytes.isEmpty, Int64(bytes.count) <= gap.upperBound - gap.lowerBound else {
                    throw StreamingVideoError.malformed
                }
                fetchedBytes += Int64(bytes.count)
                lostUntil = nil
                return bytes
            } catch let error as StreamingVideoError where error == .changed || error == .malformed {
                failures += 1
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                failures += 1
                if clock.now - started + delay > retryWindow {
                    lostUntil = clock.now + Self.lostFor
                    throw error
                }
                try await sleep(delay)
                delay = min(delay * 2, .seconds(4))
            }
        }
    }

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
        for task in inflight.values { task.cancel() }
        inflight = [:]
        tokens = [:]
        headRead = false
        indexChunk = nil
        try? handle?.close()
        handle = nil
        held = ByteRanges()
        try? FileManager.default.removeItem(at: fileURL)
    }
}
