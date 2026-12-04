import Foundation
import Testing
@testable import CmuxMobileTransport

/// The daemon channel's line reading (DaemonClient.readLoop and route): lines split anywhere across chunks,
/// many lines in one chunk, and a multi-MB replay line searched once, never again from its start per chunk.
@Suite(.timeLimit(.minutes(1))) struct DaemonClientLineReadingTests {
    /// A replay line of 4 MB in 16 KiB chunks: every byte is searched for its newline about once. Before,
    /// each chunk searched the line from its start (about 128 MB here, a second of CPU on an M4 Pro).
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
