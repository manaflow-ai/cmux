#if canImport(Compression)
import Compression
import Foundation
import Testing
@testable import CmuxMobileTransport

/// The daemon channel's compressed lines (`DeflatedMessage`, a list channel opened with
/// `DeflatedMessage.channelArgs`): the mobile host sends each daemon line of 16 KiB or more as one
/// envelope with no newline after it, and smaller lines as text. The client reads both, in order,
/// split anywhere across chunks, with newline bytes inside an envelope's deflate stream.
@Suite(.timeLimit(.minutes(1))) struct DaemonClientDeflateTests {
    /// A page of workspace rows as `list-workspaces` sends it, and its envelope, grown until the
    /// deflate stream holds a newline byte (what a newline search would split it at).
    static func page(id: String) -> (text: Data, envelope: Data) {
        var rows = 120
        while true {
            let items = (0..<rows).map { i in
                #"{"id":\#(i),"key":"ws-\#(i)","name":"Agent step \#(i)","screens":[{"id":\#(i * 10),"panes":[{"tabs":[{"surface":\#(i * 100),"cwd":"/Users/me/work/p\#(i % 7)","git_branch":"main"}]}]}]}"#
            }
            let text = Data(#"{"id":"\#(id)","ok":true,"data":{"workspaces":[\#(items.joined(separator: ","))],"next":\#(rows)}}"#.utf8)
            let envelope = deflated(text)
            if envelope.dropFirst(DeflatedMessage.headerBytes).contains(0x0A) { return (text, envelope) }
            rows += 7
        }
    }

    static func deflated(_ text: Data) -> Data {
        var body = Data(count: text.count + 4096)
        let written = body.withUnsafeMutableBytes { out -> Int in
            text.withUnsafeBytes { input -> Int in
                guard let dst = out.bindMemory(to: UInt8.self).baseAddress,
                      let src = input.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(dst, out.count, src, text.count, nil, COMPRESSION_ZLIB)
            }
        }
        body.count = written
        func u32(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (24 - 8 * $0)) } }
        return Data([DeflatedMessage.marker] + u32(text.count) + u32(written)) + body
    }

    /// Text lines and envelopes in any mix and any chunking: replies find their requests, events
    /// keep their order, and no line is cut at a newline byte inside an envelope.
    @Test func envelopesAndTextLinesSplitAnywhereKeepOrderAndRouting() async throws {
        let reply = Self.page(id: "m1")
        let event = Self.page(id: "not-a-request")
        let small = Data(#"{"event":"tree.changed","data":{"id":"m9"}}"#.utf8)
        let output = Data(#"{"event":"output","surface":1,"data":"aGk="}"#.utf8)
        let stream = small + Data([0x0A]) + reply.envelope + output + Data([0x0A]) + event.envelope + event.envelope
            + small + Data([0x0A])
        for size in [1, 3, 9, 10, 500, 16 << 10, stream.count] {
            let channel = ChunkChannel()
            let client = DaemonClient(channel: channel, compressed: true)
            let answer = Task { try await client.request("list-workspaces") }
            try await Task.sleep(for: .milliseconds(10))
            for start in stride(from: 0, to: stream.count, by: size) {
                channel.deliver(stream.subdata(in: start..<min(start + size, stream.count)))
            }
            channel.finish()
            #expect(try await answer.value == reply.text, "chunks of \(size)")
            var events = client.events.makeAsyncIterator()
            var seen: [Data] = []
            while let line = await events.next() { seen.append(line) }
            #expect(seen == [small, output, event.text, event.text, small], "chunks of \(size)")
        }
    }

    /// A compressed reply counts as reply progress while it arrives (the list's stall timer reads
    /// ``DaemonClient/replyBytes``), by its bytes on the channel, once each.
    @Test func aCompressedReplyCountsItsWireBytesAsProgress() async throws {
        let reply = Self.page(id: "m1")
        let channel = ChunkChannel()
        let client = DaemonClient(channel: channel, compressed: true)
        let answer = Task { try await client.request("list-workspaces") }
        try await Task.sleep(for: .milliseconds(10))
        let half = reply.envelope.count / 2
        channel.deliver(reply.envelope.prefix(half))
        var progress: UInt64 = 0
        for _ in 0..<200 where progress == 0 {
            try await Task.sleep(for: .milliseconds(5))
            progress = await client.replyBytes
        }
        #expect(progress == UInt64(half))
        channel.deliver(reply.envelope.dropFirst(half))
        #expect(try await answer.value == reply.text)
        #expect(await client.replyBytes == UInt64(reply.envelope.count))
        await client.close()
    }

    /// The phone's cost of reading compressed pages, printed for the bench report
    /// (`DAEMON-DEFLATE-PHONE-CPU`): ms per MB of text to inflate, with Apple's Compression, on
    /// about 4 MB of page lines (64 pages of a list's rows).
    @Test func inflateCostPerMegabyte() throws {
        let page = Self.page(id: "m1")
        let rounds = max(1, (4 << 20) / page.text.count)
        var best = Double.infinity
        for _ in 0..<5 {
            let started = ContinuousClock.now
            for _ in 0..<rounds {
                guard case let .whole(text, _) = DeflatedMessage.state(page.envelope, limit: DaemonClient.envelopeTextLimit) else {
                    Issue.record("not whole"); return
                }
                #expect(text.count == page.text.count)
            }
            let elapsed = ContinuousClock.now - started
            let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            best = min(best, seconds)
        }
        let megabytes = Double(page.text.count * rounds) / 1e6
        print("DAEMON-DEFLATE-PHONE-CPU inflate \(String(format: "%.2f", best * 1000 / megabytes)) ms/MB of text, ratio \(String(format: "%.2f", Double(page.text.count) / Double(page.envelope.count)))x, \(rounds) pages of \(page.text.count) bytes")
    }

    /// A bad envelope ends the channel: the bytes after it cannot be framed, so the request fails
    /// instead of waiting for a reply that will never be read.
    @Test func aBadEnvelopeEndsTheChannel() async throws {
        var bad = Self.page(id: "m1").envelope
        bad.replaceSubrange((bad.startIndex + 1)..<(bad.startIndex + 5), with: [0x7F, 0xFF, 0xFF, 0xFF])
        let channel = ChunkChannel()
        let client = DaemonClient(channel: channel, compressed: true)
        let answer = Task { try await client.request("list-workspaces") }
        try await Task.sleep(for: .milliseconds(10))
        channel.deliver(bad)
        await #expect(throws: LinkError.self) { try await answer.value }
    }

    /// A channel not opened with `DeflatedMessage.channelArgs` (terminal attach, input, host size)
    /// never reads an envelope: a terminal line that starts with a NUL byte is delivered as the text
    /// it is, in order, and the channel stays up (a later request is still answered), as before the
    /// daemon channel could be compressed.
    @Test func aChannelWithoutCompressionDeliversANulLineAsText() async throws {
        let nulLine = Data([0x00, 0x7F, 0xFF, 0xFF, 0xFF]) + Data("terminal output".utf8)
        let after = Data(#"{"event":"output","surface":1,"data":"aGk="}"#.utf8)
        let reply = Data(#"{"id":"m1","ok":true,"data":{}}"#.utf8)
        for size in [1, 4, 1 << 10] {
            let channel = ChunkChannel()
            let client = DaemonClient(channel: channel)
            let answer = Task { try await client.request("list-workspaces") }
            try await Task.sleep(for: .milliseconds(10))
            let stream = nulLine + Data([0x0A]) + after + Data([0x0A]) + reply + Data([0x0A])
            for start in stride(from: 0, to: stream.count, by: size) {
                channel.deliver(stream.subdata(in: start..<min(start + size, stream.count)))
            }
            #expect(try await answer.value == reply, "chunks of \(size)")
            channel.finish()
            var events = client.events.makeAsyncIterator()
            var seen: [Data] = []
            while let line = await events.next() { seen.append(line) }
            #expect(seen == [nulLine, after], "chunks of \(size)")
        }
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
#endif
