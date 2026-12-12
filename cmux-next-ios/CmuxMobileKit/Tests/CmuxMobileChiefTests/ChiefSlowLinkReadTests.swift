import CmuxConversationCore
import CmuxMobileTransport
import CryptoKit
import Foundation
import Testing
@testable import CmuxMobileChief

/// Chief's file reads on a slow link (the cellular relay, 2026-12-11): a 2 MB photo's chunk was
/// 2.7 MB on the wire and needed 18 to 34 s, the phone gave each one up 15 s after asking and
/// asked for the whole file again, 33 times, while the Mac kept sending the replies nobody
/// waited for (58 of that session's 66 MB of Chief traffic).
@Suite struct ChiefSlowLinkReadTests {
    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func bytes(_ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 / 251) })
    }

    /// A chunk that takes longer to arrive than the reply window is still arriving: it is waited
    /// for and the file is asked for once, not given up at 15 s and asked again.
    @Test(.timeLimit(.minutes(2))) func aChunkStillArrivingPastTheReplyWindowIsReadOnce() async throws {
        let daemon = FakeDaemon()
        let file = bytes(200_000)
        let hash = daemon.seedChiefPhoto(file, hash: sha256(file))
        // Eighteen pieces a second apart: 18 s, past the 15 s a reply had in all.
        let channel = SlowReplyChannel(daemon: daemon, pieces: 18, every: .seconds(1))
        let backend = ChiefDaemonBackend(client: DaemonClient(channel: channel), conversationID: "conv_chief",
                                         keptBytes: ChiefAttachmentBytes())
        let read = try await backend.videoData(for: ConversationAttachment(id: "att:\(hash)", kind: .video, width: 0, height: 0, url: nil))
        #expect(read == file)
        #expect(daemon.readOffsets == [0])
        backend.close()
    }

    /// A read that stopped partway (the link dropped under its second chunk) keeps what it
    /// brought: the next link asks for the rest, never the whole file again, and the photo that
    /// draws is the whole file.
    @Test(.timeLimit(.minutes(1))) func aReadCutPartwayAsksOnlyForTheRest() async throws {
        let daemon = FakeDaemon()
        let chunk = 256 * 1024
        let photo = bytes(chunk * 2 + 1_000)
        let hash = daemon.seedChiefPhoto(photo, hash: sha256(photo))
        let kept = ChiefAttachmentBytes()

        // The first link answers the first chunk and goes silent under the second.
        let cut = SlowReplyChannel(daemon: daemon, pieces: 1, every: .zero, silentFromRead: 2)
        let first = ChiefDaemonBackend(client: DaemonClient(channel: cut), conversationID: "conv_chief", keptBytes: kept)
        var events = first.events().makeAsyncIterator()
        _ = await events.next()
        _ = try await first.newestPage(limit: ChiefDaemonBackend.newestPageSize)
        try await cut.waitUntilSilent()
        first.close()
        await cut.close(code: "eof", reason: "")
        for _ in 0..<1_000 where kept.part(hash) == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(kept.part(hash) == photo.prefix(chunk))

        let link = MockMacLink { _, request in daemon.respond(request) }
        let second = ChiefDaemonBackend(client: DaemonClient(channel: try await link.openChannel(service: ChiefDaemonBackend.service, args: [:])),
                                        conversationID: "conv_chief", keptBytes: kept)
        var next = second.events().makeAsyncIterator()
        _ = await next.next()
        let page = try await second.newestPage(limit: ChiefDaemonBackend.newestPageSize)
        let shown = try #require(page.messages.first { !$0.attachments.isEmpty })
        var drawn: Data? = shown.attachments.first?.localData
        while drawn == nil, let event = await next.next() {
            if case .message(let message, _) = event, message.id == shown.id { drawn = message.attachments.first?.localData }
        }
        #expect(drawn == photo)
        // Chunk one, chunk two (cut), then chunk two and three: offset 0 is asked for once.
        #expect(daemon.readOffsets == [0, chunk, chunk, chunk * 2])
        #expect(kept.part(hash) == nil)
        second.close()
    }

    /// Bytes joined across two reads that are not the file the hash names are never drawn.
    @Test(.timeLimit(.minutes(1))) func aKeptPartThatIsNotTheFilesIsNotShown() async throws {
        let daemon = FakeDaemon()
        let photo = bytes(300_000)
        let hash = daemon.seedChiefPhoto(photo, hash: sha256(photo))
        let kept = ChiefAttachmentBytes()
        kept.keepPart(Data(repeating: 7, count: 1_000), hash: hash)
        let link = MockMacLink { _, request in daemon.respond(request) }
        let backend = ChiefDaemonBackend(client: DaemonClient(channel: try await link.openChannel(service: ChiefDaemonBackend.service, args: [:])),
                                         conversationID: "conv_chief", keptBytes: kept)
        await #expect(throws: (any Error).self) {
            _ = try await backend.videoData(for: ConversationAttachment(id: "att:\(hash)", kind: .video, width: 0, height: 0, url: nil))
        }
        #expect(kept.part(hash) == nil)
        // With the wrong part gone, the next read is the whole file.
        let read = try await backend.videoData(for: ConversationAttachment(id: "att:\(hash)", kind: .video, width: 0, height: 0, url: nil))
        #expect(read == photo)
        backend.close()
    }
}

/// A channel to ``FakeDaemon`` whose `conversation-attachment-read` replies arrive in `pieces`,
/// one every `every`, and which answers nothing from the `silentFromRead`th read on.
final class SlowReplyChannel: LinkChannel, @unchecked Sendable {
    let id: UInt32 = 1
    private let daemon: FakeDaemon
    private let pieces: Int
    private let every: Duration
    private let silentFromRead: Int?
    private let lock = NSLock()
    private var readsSeen = 0
    private var silent = false
    private let (lines, feed) = AsyncStream<(Data, Duration)>.makeStream()

    init(daemon: FakeDaemon, pieces: Int, every: Duration, silentFromRead: Int? = nil) {
        self.daemon = daemon
        self.pieces = max(1, pieces)
        self.every = every
        self.silentFromRead = silentFromRead
    }

    func send(_ data: Data) async throws {
        for line in data.split(separator: 0x0A) {
            let request = Data(line) + Data([0x0A])
            let cmd = (try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])?["cmd"] as? String
            guard cmd == "conversation-attachment-read" else {
                for reply in daemon.respond(request) { feed.yield((reply, .zero)) }
                continue
            }
            let quiet = lock.withLock {
                readsSeen += 1
                if let silentFromRead, readsSeen >= silentFromRead { silent = true }
                return silent
            }
            let replies = daemon.respond(request)
            guard !quiet else { continue }
            for reply in replies {
                let size = reply.count / pieces + 1
                for start in stride(from: 0, to: reply.count, by: size) {
                    feed.yield((reply.subdata(in: start..<min(start + size, reply.count)), every))
                }
            }
        }
    }

    func receive() async throws -> Data? {
        var iterator = lines.makeAsyncIterator()
        guard let (data, wait) = await iterator.next() else { return nil }
        if wait > .zero { try await Task.sleep(for: wait) }
        return data
    }

    /// Returns once a read went unanswered, waiting up to 10 s for it.
    func waitUntilSilent() async throws {
        for _ in 0..<1_000 {
            if lock.withLock({ silent }) { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw LinkError(code: "test", message: "no read went unanswered")
    }

    func close(code: String, reason: String) async {
        feed.finish()
    }
}
