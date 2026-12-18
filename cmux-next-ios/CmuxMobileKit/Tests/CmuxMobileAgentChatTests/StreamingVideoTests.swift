import AVFoundation
import CmuxStreamingVideo
import Foundation
import Testing

/// A source over bytes in memory that counts its reads and fails on cue.
final class MemorySource: StreamingVideoSource, @unchecked Sendable {
    let bytes: Data
    let cacheKey: String
    let contentType = "public.mpeg-4"
    private let lock = NSLock()
    private var _reads: [Range<Int64>] = []
    /// Fail this many reads first with a link error (a drop that comes back).
    var failuresLeft = 0
    /// Every read fails with this.
    var alwaysFail: StreamingVideoError?
    var delay: Duration = .zero
    /// A delay for the read at this offset, over ``delay``.
    var delayAt: (@Sendable (Int64) -> Duration)?
    private var _inFlight = 0
    private var _maxInFlight = 0
    private var _cancelled = 0
    /// The most reads that were running at once.
    var maxInFlight: Int { lock.withLock { _maxInFlight } }
    /// Reads cancelled while they waited.
    var cancelled: Int { lock.withLock { _cancelled } }

    init(count: Int, key: String = UUID().uuidString) {
        bytes = Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        cacheKey = key
    }

    init(bytes: Data, key: String = UUID().uuidString) {
        self.bytes = bytes
        cacheKey = key
    }

    var byteCount: Int64 { Int64(bytes.count) }
    var reads: [Range<Int64>] { lock.withLock { _reads } }

    func read(offset: Int64, length: Int) async throws -> Data {
        lock.withLock { _inFlight += 1; _maxInFlight = max(_maxInFlight, _inFlight) }
        defer { lock.withLock { _inFlight -= 1 } }
        let wait = delayAt?(offset) ?? delay
        if wait > .zero {
            do { try await Task.sleep(for: wait) } catch {
                lock.withLock { _cancelled += 1 }
                throw error
            }
        }
        let fail = lock.withLock { () -> Bool in
            if failuresLeft > 0 { failuresLeft -= 1; return true }
            return false
        }
        if let alwaysFail { throw alwaysFail }
        if fail { throw URLError(.networkConnectionLost) }
        let end = min(byteCount, offset + Int64(length))
        lock.withLock { _reads.append(offset..<end) }
        return bytes.subdata(in: Int(offset)..<Int(end))
    }
}

private func tempDirectory() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("streaming-video-tests-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Suite struct ByteRangesTests {
    @Test func mergesTouchingAndOverlappingRanges() {
        var ranges = ByteRanges()
        ranges.insert(10..<20)
        ranges.insert(30..<40)
        ranges.insert(20..<25)
        #expect(ranges.ranges == [10..<25, 30..<40])
        ranges.insert(24..<31)
        #expect(ranges.ranges == [10..<40])
        #expect(ranges.byteCount == 30)
    }

    @Test func missingListsTheGapsInOrder() {
        let ranges = ByteRanges([10..<20, 30..<40])
        #expect(ranges.missing(in: 0..<50) == [0..<10, 20..<30, 40..<50])
        #expect(ranges.missing(in: 12..<18) == [])
        #expect(ranges.missing(in: 15..<35) == [20..<30])
        #expect(ranges.contains(31..<39))
        #expect(!ranges.contains(19..<21))
    }
}

@Suite struct StreamingVideoCacheTests {
    @Test func readsOnlyTheChunksARangeTouches() async throws {
        let source = MemorySource(count: 1_000_000)
        let cache = StreamingVideoCache(source: source, chunkBytes: 64 * 1024, directory: tempDirectory())
        // A seek to the middle reads the chunk there, nothing before it.
        let data = try await cache.data(offset: 500_000, length: 1000)
        #expect(data == source.bytes.subdata(in: 500_000..<501_000))
        #expect(source.reads == [458_752..<524_288])
        // Read again: from disk, no new read.
        _ = try await cache.data(offset: 500_100, length: 100)
        #expect(source.reads.count == 1)
        await cache.discard()
    }

    @Test func theFileEndIsCutAndAShortLastChunkReads() async throws {
        let source = MemorySource(count: 100_000)
        let cache = StreamingVideoCache(source: source, chunkBytes: 64 * 1024, directory: tempDirectory())
        let tail = try await cache.data(offset: 99_000, length: 10_000)
        #expect(tail == source.bytes.subdata(in: 99_000..<100_000))
        #expect(try await cache.data(offset: 100_000, length: 10).isEmpty)
        await cache.discard()
    }

    @Test func twoReadsOfOneChunkAtOnceReadItOnce() async throws {
        let source = MemorySource(count: 300_000)
        source.delay = .milliseconds(50)
        let cache = StreamingVideoCache(source: source, chunkBytes: 64 * 1024, directory: tempDirectory())
        async let first = cache.data(offset: 0, length: 1000)
        async let second = cache.data(offset: 2000, length: 1000)
        let (a, b) = try await (first, second)
        #expect(a == source.bytes.subdata(in: 0..<1000))
        #expect(b == source.bytes.subdata(in: 2000..<3000))
        #expect(source.reads == [0..<65_536])
        await cache.discard()
    }

    /// Each read from the Mac is a round trip; one chunk at a time capped a stream at a chunk per
    /// round trip (about 1 Mbit/s over the relay on Aziz's iPhone, 2026-12-17). The read ahead keeps
    /// several in flight, so playing through eight chunks costs about two round trips, not eight.
    @Test func theReadAheadKeepsSeveralReadsInFlight() async throws {
        let source = MemorySource(count: 16 * 64 * 1024)
        source.delay = .milliseconds(200)
        let cache = StreamingVideoCache(source: source, chunkBytes: 64 * 1024, directory: tempDirectory(),
                                        readAheadBytes: 4 * 64 * 1024)
        let started = ContinuousClock.now
        var offset: Int64 = 0
        while offset < 8 * 64 * 1024 {
            let bytes = try await cache.data(offset: offset, length: 64 * 1024)
            #expect(bytes == source.bytes.subdata(in: Int(offset)..<Int(offset) + 64 * 1024))
            offset += 64 * 1024
        }
        #expect(source.maxInFlight == 5)
        #expect(ContinuousClock.now - started < .milliseconds(1000))
        // Every chunk was read once.
        #expect(Set(source.reads.map(\.lowerBound)).count == source.reads.count)
        await cache.discard()
    }

    /// A miss (a seek, or the movie's index at the file's end before the first frame) leaves the read
    /// ahead: those reads are cancelled, so the chunk the player waits on has the link to itself.
    @Test func aSeekCancelsTheOldReadAhead() async throws {
        let chunk = 64 * 1024
        // The chunks after the first are slow: they are still coming when the person seeks.
        // The chunks past the second are slow: they are still coming when the person seeks.
        let cache = StreamingVideoCache(source: source, chunkBytes: chunk, directory: tempDirectory(),
                                        readAheadBytes: Int64(4 * chunk))
        // The head, then the player's next read: the read ahead past it starts (chunks 2 to 5).
        _ = try await cache.data(offset: 0, length: 10)
        source.delayAt = { offset in offset > Int64(chunk) && offset < Int64(32 * chunk) ? .seconds(30) : .zero }
        _ = try await cache.data(offset: Int64(chunk), length: 10)
        let started = ContinuousClock.now
        let far = try await cache.data(offset: Int64(40 * chunk), length: 10)
        #expect(far == source.bytes.subdata(in: 40 * chunk..<40 * chunk + 10))
        #expect(ContinuousClock.now - started < .seconds(2))
        // The old place's read ahead (chunks 2 to 5) was dropped.
        for _ in 0..<50 where source.cancelled < 4 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(source.cancelled == 4)
        await cache.discard()
    }

    /// A movie whose index (`moov`) comes after its media, as a recording written as it went: an
    /// `ftyp`, an `mdat` to 900,000 and the `moov` after it.
    static func movieWithIndexAtTheEnd(size: Int = 1_000_000, mediaEnd: Int = 900_000) -> Data {
        var bytes = Data(count: size)
        func put(_ value: UInt32, at offset: Int) {
            for i in 0..<4 { bytes[offset + i] = UInt8(truncatingIfNeeded: value >> (24 - 8 * UInt32(i))) }
        }
        func box(_ type: String, at offset: Int, size: Int) {
            put(UInt32(size), at: offset)
            for (i, c) in type.utf8.enumerated() { bytes[offset + 4 + i] = c }
        }
        box("ftyp", at: 0, size: 32)
        box("mdat", at: 32, size: mediaEnd - 32)
        box("moov", at: mediaEnd, size: size - mediaEnd)
        return bytes
    }

    @Test func theIndexAfterTheMediaIsFoundInTheHead() {
        let movie = Self.movieWithIndexAtTheEnd()
        #expect(StreamingVideoCache.indexOffset(after: movie.prefix(65_536), fileSize: 1_000_000) == 900_000)
        // A file made for streaming holds its index first: nothing to fetch early.
        var streaming = Data(count: 64)
        streaming.replaceSubrange(0..<8, with: [0, 0, 0, 16] + Array("ftyp".utf8))
        streaming.replaceSubrange(16..<24, with: [0, 0, 0, 48] + Array("moov".utf8))
        #expect(StreamingVideoCache.indexOffset(after: streaming, fileSize: 10_000_000) == nil)
        #expect(StreamingVideoCache.indexOffset(after: Data([1, 2, 3]), fileSize: 100) == nil)
    }

    /// The first frame needs the head and the index. With the index at the end (a Mac's screen
    /// recording), the player found it missing only after the head, and then waited behind the read
    /// ahead (2.5 s to the first frame on a 16 Mbit/s link, 1.4 s before the read ahead). The head
    /// now names the index's chunk, which is fetched at once, and the read ahead waits for it.
    @Test func theHeadFetchesTheIndexBeforeAnyReadAhead() async throws {
        let source = MemorySource(bytes: Self.movieWithIndexAtTheEnd())
        let cache = StreamingVideoCache(source: source, chunkBytes: 64 * 1024, directory: tempDirectory(),
                                        readAheadBytes: 4 * 64 * 1024)
        _ = try await cache.data(offset: 0, length: 64 * 1024)
        // The index's chunk (851,968 to 917,504) is read beside the head, unasked.
        for _ in 0..<50 where await !cache.heldRanges.contains(851_968..<917_504) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(source.reads == [0..<65_536, 851_968..<917_504])
        // Then the player's next read, and the read ahead past it.
        _ = try await cache.data(offset: 65_536, length: 10)
        for _ in 0..<50 where source.reads.count < 7 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(source.reads.count == 7)
        await cache.discard()
    }

    @Test func aLinkThatDropsIsReadAgain() async throws {
        let source = MemorySource(count: 100_000)
        source.failuresLeft = 3
        let cache = StreamingVideoCache(source: source, chunkBytes: 64 * 1024, directory: tempDirectory(),
                                        retryWindow: .seconds(20), sleep: { _ in })
        let data = try await cache.data(offset: 0, length: 10)
        #expect(data == source.bytes.prefix(10))
        #expect(await cache.failures == 3)
        await cache.discard()
    }

    @Test func aLinkGoneForGoodFailsAfterTheWindow() async throws {
        let source = MemorySource(count: 100_000)
        source.failuresLeft = .max
        let cache = StreamingVideoCache(source: source, chunkBytes: 64 * 1024, directory: tempDirectory(),
                                        retryWindow: .milliseconds(300), sleep: { try await Task.sleep(for: $0) })
        await #expect(throws: URLError.self) { try await cache.data(offset: 0, length: 10) }
        await cache.discard()
    }

    /// The player asks again after each failed read: once a window passed with no answer, the
    /// next read fails at once instead of waiting out another (the viewer stalled on "buffering"
    /// for ever, and never said it can't play), and bytes already held still play.
    @Test func aLostStreamFailsTheNextReadAtOnce() async throws {
        let source = MemorySource(count: 200_000)
        let cache = StreamingVideoCache(source: source, chunkBytes: 64 * 1024, directory: tempDirectory(),
                                        retryWindow: .milliseconds(300), sleep: { try await Task.sleep(for: $0) })
        _ = try await cache.data(offset: 0, length: 10)
        source.failuresLeft = .max
        await #expect(throws: URLError.self) { try await cache.data(offset: 100_000, length: 10) }
        let failuresAfterWindow = await cache.failures
        let started = ContinuousClock.now
        await #expect(throws: StreamingVideoError.self) { try await cache.data(offset: 150_000, length: 10) }
        #expect(ContinuousClock.now - started < .milliseconds(200))
        #expect(await cache.failures == failuresAfterWindow)
        #expect(try await cache.data(offset: 0, length: 10) == source.bytes.prefix(10))
        await cache.discard()
    }

    @Test func aChangedFileFailsAtOnce() async throws {
        let source = MemorySource(count: 100_000)
        source.alwaysFail = .changed
        let cache = StreamingVideoCache(source: source, chunkBytes: 64 * 1024, directory: tempDirectory(),
                                        retryWindow: .seconds(20), sleep: { _ in Issue.record("a changed file is never retried") })
        await #expect(throws: StreamingVideoError.changed) { try await cache.data(offset: 0, length: 10) }
        await cache.discard()
    }
}

@Suite struct StreamingVideoPolicyTests {
    @Test func streamsOnlyPastFourMebibytes() {
        #expect(StreamingVideoPolicy.defaultMinimumBytes == 4 * 1024 * 1024)
        #expect(!StreamingVideoPolicy.streams(byteCount: nil))
        #expect(!StreamingVideoPolicy.streams(byteCount: 0))
        #expect(!StreamingVideoPolicy.streams(byteCount: 4 * 1024 * 1024))
        #expect(StreamingVideoPolicy.streams(byteCount: 4 * 1024 * 1024 + 1))
    }
}

@Suite struct StreamingVideoRegistryTests {
    @Test func aStreamIsACmuxStreamURLAndTheSameSourceGetsTheSameURL() {
        let source = MemorySource(count: 10, key: "same-\(UUID().uuidString)")
        let first = StreamingVideo.register(source, fileExtension: "mov")
        let again = StreamingVideo.register(source, fileExtension: "mov")
        #expect(first.scheme == StreamingVideo.scheme)
        #expect(first.pathExtension == "mov")
        #expect(first == again)
        #expect(StreamingVideo.isStream(first))
        #expect(!StreamingVideo.isStream(URL(fileURLWithPath: "/tmp/a.mp4")))
    }

    @Test func aStreamAssetReadsThroughItsLoaderAndOtherURLsDoNot() {
        let url = StreamingVideo.register(MemorySource(count: 10))
        #expect(StreamingVideo.asset(for: url).resourceLoader.delegate != nil)
        #expect(StreamingVideo.asset(for: URL(fileURLWithPath: "/tmp/a.mp4")).resourceLoader.delegate == nil)
    }

    /// A real movie played through the loader: AVFoundation reads its length and a frame from the
    /// ranges it asks for, and reads no more of a large file than those.
    @Test func avFoundationReadsAMovieThroughTheLoader() async throws {
        let movie = try await writeMovie(seconds: 4)
        let source = FileSource(url: movie)
        let url = StreamingVideo.register(source)
        let asset = StreamingVideo.asset(for: url)
        let duration = try await asset.load(.duration)
        #expect(abs(duration.seconds - 4) < 0.2)
        let generator = AVAssetImageGenerator(asset: asset)
        let frame = try await generator.image(at: CMTime(seconds: 3, preferredTimescale: 600)).image
        #expect(frame.width == 320)
        let stats = try #require(await StreamingVideo.stats(for: url))
        #expect(stats.fetchedBytes > 0)
        #expect(stats.byteCount == source.byteCount)
    }
}

/// A scrubber's drag: one seek runs at a time, the values that came meanwhile collapse to the
/// newest, and the release's exact seek is the last one (the viewer's clock read 0:31 while the
/// picture stayed where the drag began, behind a seek for every value the finger passed).
@Suite @MainActor struct SeekChaserTests {
    @Test func aDragsBurstSeeksOnceAtATimeAndEndsExactlyOnTheLastValue() {
        var seeks: [(Double, Bool)] = []
        var finish: [@MainActor () -> Void] = []
        let chaser = SeekChaser { seconds, exact, done in
            seeks.append((seconds, exact))
            finish.append(done)
        }
        for step in 1...10 { chaser.chase(to: Double(step) * 3, exact: false) }
        chaser.chase(to: 30, exact: true)
        #expect(seeks.count == 1)
        #expect(seeks[0] == (3, false))
        finish.removeFirst()()
        #expect(seeks.count == 2)
        #expect(seeks[1] == (30, true))
        finish.removeFirst()()
        #expect(seeks.count == 2)
        #expect(!chaser.isSeeking)
    }
}

@Suite struct StreamingVideoBufferTests {
    @Test func loadedRangesBecomeMergedFractions() {
        let duration = CMTime(seconds: 100, preferredTimescale: 600)
        let ranges = [
            CMTimeRange(start: CMTime(seconds: 50, preferredTimescale: 600), duration: CMTime(seconds: 10, preferredTimescale: 600)),
            CMTimeRange(start: .zero, duration: CMTime(seconds: 20, preferredTimescale: 600)),
            CMTimeRange(start: CMTime(seconds: 15, preferredTimescale: 600), duration: CMTime(seconds: 10, preferredTimescale: 600)),
        ]
        let fractions = StreamingVideoBuffer.fractions(loaded: ranges, duration: duration)
        #expect(fractions.count == 2)
        #expect(abs(fractions[0].lowerBound - 0) < 0.001 && abs(fractions[0].upperBound - 0.25) < 0.001)
        #expect(abs(fractions[1].lowerBound - 0.5) < 0.001 && abs(fractions[1].upperBound - 0.6) < 0.001)
        #expect(StreamingVideoBuffer.fractions(loaded: ranges, duration: .indefinite).isEmpty)
    }
}

/// A file on disk read in parts.
struct FileSource: StreamingVideoSource {
    let url: URL
    var byteCount: Int64 { ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0 }
    var contentType: String { "public.mpeg-4" }
    var cacheKey: String { "file:\(url.path)" }

    func read(offset: Int64, length: Int) async throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        return try handle.read(upToCount: length) ?? Data()
    }
}

/// A small H.264 movie, its index at the end (as a Mac recording's is).
func writeMovie(seconds: Int) async throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("stream-test-\(UUID().uuidString).mp4")
    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 240,
    ])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 240,
    ])
    writer.add(input)
    writer.startWriting()
    writer.startSession(atSourceTime: .zero)
    for frame in 0..<(seconds * 10) {
        while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_32BGRA, nil, &buffer)
        guard let buffer else { continue }
        CVPixelBufferLockBaseAddress(buffer, [])
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            memset(base, Int32(frame * 5 % 255), CVPixelBufferGetBytesPerRow(buffer) * 240)
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 10))
    }
    input.markAsFinished()
    await writer.finishWriting()
    return url
}
