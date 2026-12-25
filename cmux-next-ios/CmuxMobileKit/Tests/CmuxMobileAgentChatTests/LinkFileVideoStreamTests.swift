import CmuxMobileTransport
import CmuxStreamingVideo
import Foundation
import Testing
@testable import CmuxMobileArtifacts

/// A large video on the Mac plays as it arrives: the phone reads its parts over `file-preview`
/// with `offset`, `modified` and `length` (PROTOCOL.md "Ranges"), each read checked against the
/// file the stream opened on.
@Suite struct LinkFileVideoStreamTests {
    /// A Mac that answers `file-preview` as cmux-mobile-host's `file_range` does.
    final class RangeMac: MacLink, @unchecked Sendable {
        var bytes: Data
        var modified: Int64
        var tag = "tag-1"
        /// Answer reads with no range header fields, as a Mac before ranges.
        var legacy = false
        private let lock = NSLock()
        private var _opened: [[String: String]] = []
        var opened: [[String: String]] { lock.withLock { _opened } }

        init(count: Int, modified: Int64 = 1_700_000_000_000) {
            bytes = Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 13) })
            self.modified = modified
        }

        var transport: TransportKind { .webRTC }
        var states: AsyncStream<LinkState> { AsyncStream { $0.finish() } }
        func ping() async throws -> UInt32 { 0 }
        func close() async {}

        func openChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
            lock.withLock { _opened.append(args) }
            let size = Int64(bytes.count)
            var start: Int64 = 0
            if let offset = args["offset"].flatMap(Int64.init), let seen = args["modified"].flatMap(Int64.init),
               seen == modified, offset <= size { start = offset }
            let rest = size - start
            let count = args["length"].flatMap(Int64.init).map { min($0, rest) } ?? rest
            var header: [String: Any] = ["size": size]
            if !legacy {
                header["offset"] = start
                header["modified"] = modified
                header["tag"] = tag
            }
            var frames = [try JSONSerialization.data(withJSONObject: header)]
            var at = start
            while at < start + count {
                let end = min(start + count, at + 64 * 1024)
                frames.append(bytes.subdata(in: Int(at)..<Int(end)))
                at = end
            }
            return Channel(frames: frames)
        }
    }

    final class Channel: LinkChannel, @unchecked Sendable {
        let id: UInt32 = 1
        private var frames: [Data]
        private let lock = NSLock()
        init(frames: [Data]) { self.frames = frames }
        func send(_ data: Data) async throws {}
        func receive() async throws -> Data? { lock.withLock { frames.isEmpty ? nil : frames.removeFirst() } }
        func close(code: String, reason: String) async {}
        var closedBy: LinkError? { lock.withLock { frames.isEmpty ? LinkError(code: "eof", message: "") : nil } }
    }

    @Test func aLargeVideoGetsAStreamAndASmallOneReadsWhole() async throws {
        let large = RangeMac(count: 5 * 1024 * 1024)
        let url = try await LinkFileArtifactSource.videoStreamURL(path: "/tmp/rec.mov", over: large, macName: "Studio",
                                                                  reconnect: { large })
        #expect(url.map(StreamingVideo.isStream) == true)
        #expect(url?.pathExtension == "mov")
        // The probe is one header and no bytes.
        #expect(large.opened.first?["length"] == "0")

        let small = RangeMac(count: 1024 * 1024)
        #expect(try await LinkFileArtifactSource.videoStreamURL(path: "/tmp/clip.mp4", over: small, macName: "Studio",
                                                                reconnect: { small }) == nil)
    }

    @Test func aMacWithoutRangesReadsWhole() async throws {
        let mac = RangeMac(count: 5 * 1024 * 1024)
        mac.legacy = true
        #expect(try await LinkFileArtifactSource.videoStreamURL(path: "/tmp/rec.mp4", over: mac, macName: "Studio",
                                                                reconnect: { mac }) == nil)
    }

    @Test func aReadAsksForItsRangeAndGetsThoseBytes() async throws {
        let mac = RangeMac(count: 3_000_000)
        let source = LinkFileVideoStreamSource(link: { mac }, path: "/tmp/rec.mp4", macName: "Studio", byteCount: 3_000_000,
                                               modified: mac.modified, tag: mac.tag, contentType: "public.mpeg-4")
        let data = try await source.read(offset: 1_000_000, length: 300_000)
        #expect(data == mac.bytes.subdata(in: 1_000_000..<1_300_000))
        let args = try #require(mac.opened.last)
        #expect(args["offset"] == "1000000")
        #expect(args["length"] == "300000")
        #expect(args["modified"] == String(mac.modified))
        // The end of the file: fewer bytes.
        #expect(try await source.read(offset: 2_900_000, length: 300_000).count == 100_000)
    }

    @Test func aFileChangedOnTheMacEndsTheStream() async throws {
        let mac = RangeMac(count: 3_000_000)
        let source = LinkFileVideoStreamSource(link: { mac }, path: "/tmp/rec.mp4", macName: "Studio", byteCount: 3_000_000,
                                               modified: mac.modified, tag: mac.tag, contentType: "public.mpeg-4")
        // Rewritten: a new modification time, so the Mac answers from 0.
        mac.modified += 1
        await #expect(throws: StreamingVideoError.changed) { try await source.read(offset: 1_000_000, length: 10) }
    }

    @Test func noLinkIsAReadThatMayWorkAgain() async throws {
        let source = LinkFileVideoStreamSource(link: { nil }, path: "/tmp/rec.mp4", macName: "Studio", byteCount: 3_000_000,
                                               modified: 1, tag: nil, contentType: "public.mpeg-4")
        do {
            _ = try await source.read(offset: 0, length: 10)
            Issue.record("a read with no link throws")
        } catch let error as StreamingVideoError {
            guard case .unavailable = error else { Issue.record("not a changed file: \(error)"); return }
        }
    }

    /// The player reads through the cache and the link: a stream of a real Mac file plays its
    /// parts and the cache holds what was read.
    @Test func theCacheReadsTheLinkInChunks() async throws {
        let mac = RangeMac(count: 3_000_000)
        let source = LinkFileVideoStreamSource(link: { mac }, path: "/tmp/rec.mp4", macName: "Studio", byteCount: 3_000_000,
                                               modified: mac.modified, tag: mac.tag, contentType: "public.mpeg-4")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("stream-link-\(UUID().uuidString)")
        let cache = StreamingVideoCache(source: source, chunkBytes: 1 << 20, directory: folder)
        let data = try await cache.data(offset: 2_500_000, length: 1000)
        #expect(data == mac.bytes.subdata(in: 2_500_000..<2_501_000))
        // The read is answered as its bytes land; the rest of its chunk keeps coming.
        for _ in 0..<100 where await cache.heldRanges.ranges != [2_097_152..<3_000_000] {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await cache.heldRanges.ranges == [2_097_152..<3_000_000])
        await cache.discard()
    }

    @Test func contentTypeFollowsTheExtension() {
        #expect(LinkFileVideoStreamSource.contentType(forPath: "/a/b.MOV") == "com.apple.quicktime-movie")
        #expect(LinkFileVideoStreamSource.contentType(forPath: "/a/b.mp4") == "public.mpeg-4")
        #expect(LinkFileVideoStreamSource.contentType(forPath: "/a/b.m4v") == "com.apple.m4v-video")
    }
}
