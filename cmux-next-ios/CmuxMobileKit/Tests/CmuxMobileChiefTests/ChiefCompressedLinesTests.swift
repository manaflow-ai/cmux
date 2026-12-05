import Compression
import Foundation
import Testing
@testable import CmuxMobileTransport

/// The `chief` channel's compressed lines: a phone that opens it with ``DaemonClient/compressedLineArgs``
/// gets each line of 16 KiB or more as one envelope in its place (cmux-mobile-host `link_deflate.rs`
/// `line_frame`), and its ``DaemonClient`` made with `compressedLines: true` reads each as the line it
/// stands for. A long Chief's 100-message history page is 69 KB of JSON and about 18 KB as an envelope.
/// Here, not in CmuxMobileTransportTests: that bundle runs only on the Linux package lane, which has no
/// Compression framework.
@Suite(.timeLimit(.minutes(1))) struct ChiefCompressedLinesTests {
    /// Envelopes between plain lines, with newlines inside them and none after them, split at every
    /// chunk size: the reply and the events come out as the lines they stand for, in order.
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
            for start in stride(from: 0, to: stream.count, by: size) {
                channel.deliver(stream.subdata(in: start..<min(start + size, stream.count)))
            }
            channel.finish()
            let client = DaemonClient(channel: channel, compressedLines: true)
            // The read loop starts inside the request, after its id is registered.
            #expect(try await client.request("conversation-snapshot") == Data(page.utf8), "chunks of \(size)")
            var events = client.events.makeAsyncIterator()
            var seen: [String] = []
            while let next = await events.next() { seen.append(String(decoding: next, as: UTF8.self)) }
            #expect(seen == [event, big, event], "chunks of \(size)")
        }
    }

    /// An envelope that does not inflate to its stated length ends the channel instead of being read
    /// as a line.
    @Test func aBadEnvelopeEndsTheChannel() async throws {
        var envelope = try #require(Self.envelope(Data(String(repeating: #"{"a":1}"#, count: 4000).utf8)))
        envelope[4] &+= 1  // the text length, one more than the stream holds
        let channel = ChunkChannel()
        channel.deliver(envelope)
        let client = DaemonClient(channel: channel, compressedLines: true)
        await #expect(throws: LinkError.self) { try await client.request("conversation-snapshot") }
    }

    /// A channel that did not ask (a terminal's `daemon` channel) reads a line that starts with 0x00
    /// as a line: it is never taken for an envelope header that would hold back the lines after it.
    @Test func aChannelThatDidNotAskReadsEveryLineAsALine() async throws {
        let reply = #"{"id":"m1","ok":true}"#
        let channel = ChunkChannel()
        channel.deliver(Data([0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x10, 0x0A]) + Data((reply + "\n").utf8))
        let client = DaemonClient(channel: channel)
        #expect(try await client.request("identify") == Data(reply.utf8))
        await client.close()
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
