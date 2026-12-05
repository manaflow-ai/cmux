import Compression
import Foundation
import Testing
@testable import CmuxMobileTransport

/// The daemon channel's line reading (DaemonClient.readLoop and route): lines split anywhere across chunks,
/// many lines in one chunk, and a multi-MB replay line searched once, never again from its start per chunk.
@Suite(.timeLimit(.minutes(1))) struct DaemonClientLineReadingTests {
    /// A replay line of 4 MB in 16 KiB chunks: every byte is searched for its newline about once. Before,
    /// each chunk searched the line from its start (about 128 MB here, a second of CPU on an M5 Max).
    @Test func aLongLineInManyChunksIsSearchedOnce() async throws {
        let payload = String(repeating: "QUJD", count: 1 << 20)  // 4 MiB of base64
        let line = Data(#"{"event":"resized","surface":1,"replay":""#.utf8) + Data(payload.utf8) + Data(#""}"#.utf8)
        let channel = ChunkChannel()
        let stream = line + Data([0x0A])
        for start in stride(from: 0, to: stream.count, by: 16 << 10) {
            channel.deliver(stream.subdata(in: start..<min(start + (16 << 10), stream.count)))
        }
        channel.finish()
        let client = DaemonClient(channel: channel)
        await client.start()
        var events = client.events.makeAsyncIterator()
        #expect(await events.next() == line)
        #expect(await events.next() == nil)
        let searched = await client.newlineSearchBytes
        #expect(searched <= stream.count * 2, "searched \(searched) bytes for one line of \(stream.count)")
    }

    /// Lines split at every position and packed many to a chunk keep their order; replies still find their
    /// requests, events with an `id` nested in their data stay events.
    @Test func linesSplitAnywhereKeepOrderAndRouting() async throws {
        let lines = [
            #"{"event":"output","surface":1,"data":"aGk="}"#,
            #"{"id":"m1","ok":true,"data":{"cmd":"identify"}}"#,
            #"{"event":"tree.changed","data":{"id":"m2","title":"t"}}"#,
            #"{"event":"output","surface":1,"data":"eQo="}"#,
        ]
        let stream = Data((lines.joined(separator: "\n") + "\n").utf8)
        for size in [1, 2, 3, 7, 50, stream.count] {
            let channel = ChunkChannel()
            let client = DaemonClient(channel: channel)
            let reply = Task { try await client.request("identify") }
            try await Task.sleep(for: .milliseconds(10))
            for start in stride(from: 0, to: stream.count, by: size) {
                channel.deliver(stream.subdata(in: start..<min(start + size, stream.count)))
            }
            channel.finish()
            let answered = try await reply.value
            #expect(answered == Data(lines[1].utf8), "chunks of \(size)")
            var events = client.events.makeAsyncIterator()
            var seen: [String] = []
            while let event = await events.next() { seen.append(String(decoding: event, as: UTF8.self)) }
            #expect(seen == [lines[0], lines[2], lines[3]], "chunks of \(size)")
        }
    }

    /// A `chief` channel opened with ``DaemonClient/compressedLineArgs``: the Mac sends each line of
    /// 16 KiB or more as one envelope in its place (no newline after it, newlines inside it), between
    /// plain lines. Split anywhere, the reply and the events come out as the lines they stand for.
    @Test func compressedLinesReadAsTheLinesTheyStandFor() async throws {
        let messages = (1...100).map { #"{"seq":\#($0),"text":"the nightly is green and two PRs wait for review"}"# }
        let page = #"{"id":"m1","ok":true,"data":{"messages":["# + messages.joined(separator: ",") + "]}}"
        let event = #"{"event":"conversation-changed","conversation":"conv_CHIEF","rev":9}"#
        let big = #"{"event":"conversation-changed","text":""# + String(repeating: "line\nbreak ", count: 3000) + #""}"#
        let envelope = try #require(Self.envelope(Data(page.utf8)))
        let bigEnvelope = try #require(Self.envelope(Data(big.utf8)))
        #expect(envelope.count * 3 < page.utf8.count, "\(envelope.count) bytes for a \(page.utf8.count)-byte line")
        let stream = Data((event + "\n").utf8) + envelope + bigEnvelope + Data((event + "\n").utf8)
        for size in [1, 2, 9, 10, 500, 16 << 10, stream.count] {
            let channel = ChunkChannel()
            let client = DaemonClient(channel: channel)
            let reply = Task { try await client.request("conversation-snapshot") }
            try await Task.sleep(for: .milliseconds(10))
            for start in stride(from: 0, to: stream.count, by: size) {
                channel.deliver(stream.subdata(in: start..<min(start + size, stream.count)))
            }
            channel.finish()
            #expect(try await reply.value == Data(page.utf8), "chunks of \(size)")
            var events = client.events.makeAsyncIterator()
            var seen: [String] = []
            while let next = await events.next() { seen.append(String(decoding: next, as: UTF8.self)) }
            #expect(seen == [event, big, event], "chunks of \(size)")
        }
    }

    /// An envelope that does not inflate to its stated length ends the channel instead of being read as
    /// a line.
    @Test func aBadEnvelopeEndsTheChannel() async throws {
        var envelope = try #require(Self.envelope(Data(String(repeating: #"{"a":1}"#, count: 4000).utf8)))
        envelope[4] &+= 1  // the text length, one more than the stream holds
        let channel = ChunkChannel()
        let client = DaemonClient(channel: channel)
        let reply = Task { try await client.request("conversation-snapshot") }
        try await Task.sleep(for: .milliseconds(10))
        channel.deliver(envelope)
        await #expect(throws: LinkError.self) { try await reply.value }
    }

    /// The mobile host's envelope (`link_deflate.rs`): 0x00, text length, deflate length, raw deflate.
    static func envelope(_ text: Data) -> Data? {
        var body = Data(count: text.count + 4096)
        let written = body.withUnsafeMutableBytes { out -> Int in
            text.withUnsafeBytes { input -> Int in
                guard let dst = out.bindMemory(to: UInt8.self).baseAddress,
                      let src = input.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(dst, out.count, src, text.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { return nil }
        body.count = written
        func u32(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (24 - 8 * $0)) } }
        return Data([DeflatedMessage.marker] + u32(text.count) + u32(written)) + body
    }

    /// The fast path skips the JSON parse only for a line that cannot hold an `id` key: one that spells
    /// the key with an escape is still read as the reply it is.
    @Test func anEscapedIDKeyIsStillAReply() async throws {
        #expect(!DaemonClient.mayBeReply(Data(#"{"event":"output","surface":1,"data":"aGk="}"#.utf8)))
        #expect(DaemonClient.mayBeReply(Data(#"{"id":"m1","ok":true}"#.utf8)))
        #expect(DaemonClient.mayBeReply(Data(#"{"ok":true,"id":"m1"}"#.utf8)))
        let escaped = Data(#"{"\u0069d":"m1","ok":true}"#.utf8)
        #expect(DaemonClient.mayBeReply(escaped))
        let channel = ChunkChannel()
        let client = DaemonClient(channel: channel)
        let reply = Task { try await client.request("identify") }
        try await Task.sleep(for: .milliseconds(10))
        channel.deliver(escaped + Data([0x0A]))
        #expect(try await reply.value == escaped)
        await client.close()
    }
}

private final class ChunkChannel: LinkChannel, @unchecked Sendable {
    let id: UInt32 = 1
    private let stream: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private var iterator: AsyncStream<Data>.Iterator

    init() {
        (stream, continuation) = AsyncStream.makeStream()
        iterator = stream.makeAsyncIterator()
    }

    func send(_ data: Data) async throws {}
    func receive() async throws -> Data? { await iterator.next() }
    func deliver(_ data: Data) { continuation.yield(data) }
    func finish() { continuation.finish() }
    func close(code: String, reason: String) async { continuation.finish() }
}
