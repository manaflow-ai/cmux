import CmuxConversationCore
import CmuxMobileArtifacts
import CmuxMobileTransport
import CryptoKit
import Foundation
import Testing
@testable import CmuxMobileChief

/// Chief's pictures across launches: read from the Mac once, then shown from this phone's disk.
/// Before, they were kept in memory only, and every cold launch read each picture of the newest
/// page whole again (84 `conversation-attachment-read` requests, 21.75 MB, for one 21.6 MB
/// picture, on each of three launches, 2026-12-13).
@Suite struct ChiefAttachmentDiskTests {
    /// One phone's disk. Each ``launch()`` is a new run of the app over it: nothing in memory.
    struct Disk {
        let files: KeptAttachmentCopies
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("chief-kept-test-\(UUID().uuidString)")

        init(limitBytes: Int64 = 1 << 20) {
            files = KeptAttachmentCopies(root: root, limitBytes: limitBytes, largestBytes: limitBytes)
        }

        func launch() -> ChiefAttachmentBytes { ChiefAttachmentBytes(files: files) }
        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    static let scope = ChiefAttachmentBytes.scope(accountID: "user_a", macID: "mac_1")

    private func open(_ daemon: FakeDaemon, kept: ChiefAttachmentBytes, scope: String? = ChiefAttachmentDiskTests.scope) async throws -> ChiefDaemonBackend {
        let link = MockMacLink { _, request in daemon.respond(request) }
        let channel = try await link.openChannel(service: ChiefDaemonBackend.service, args: [:])
        return ChiefDaemonBackend(client: DaemonClient(channel: channel), conversationID: "conv_chief", keptBytes: kept, keptScope: scope)
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Opens Chief and returns the newest page's first message with an attachment, once that
    /// message has its bytes: from the page itself when the phone holds them, else drawn again
    /// after the read.
    private func shownPicture(_ backend: ChiefDaemonBackend) async throws -> (onPage: Data?, drawn: Data?) {
        var events = backend.events().makeAsyncIterator()
        _ = await events.next()
        let page = try await backend.newestPage(limit: ChiefDaemonBackend.newestPageSize)
        let shown = try #require(page.messages.first { !$0.attachments.isEmpty })
        if let data = shown.attachments.first?.localData { return (data, data) }
        while let event = await events.next() {
            if case .message(let message, _) = event, message.id == shown.id, let data = message.attachments.first?.localData {
                return (nil, data)
            }
        }
        return (nil, nil)
    }

    /// The second launch shows the picture from disk, on the page itself, with no read at all.
    @Test func theSecondLaunchReadsNoAttachment() async throws {
        let disk = Disk()
        defer { disk.remove() }
        let daemon = FakeDaemon()
        _ = daemon.seedChiefPhoto(tinyPNG, hash: sha256(tinyPNG))

        let first = try await open(daemon, kept: disk.launch())
        let read = try await shownPicture(first)
        #expect(read.onPage == nil)
        #expect(read.drawn == tinyPNG)
        #expect(daemon.reads.count == 1)
        first.close()

        for _ in 0..<2 {
            let later = try await open(daemon, kept: disk.launch())
            let shown = try await shownPicture(later)
            #expect(shown.onPage == tinyPNG)
            // A round trip later nothing was asked for.
            await later.setTyping(true)
            #expect(daemon.reads.count == 1)
            later.close()
        }
    }

    /// A picture this phone sent is never read back from the Mac: not by the next connection of
    /// this run, and not by the next launch.
    @Test func aPictureThePhoneSentIsNeverReadBack() async throws {
        let disk = Disk()
        defer { disk.remove() }
        let daemon = FakeDaemon()
        let run = disk.launch()
        let sender = try await open(daemon, kept: run)
        var events = sender.events().makeAsyncIterator()
        _ = await events.next()
        let uploaded = try await sender.uploadImage(tinyPNG, mimeType: "image/png")
        _ = try await sender.send(ConversationOutgoingDraft(clientMessageID: "p-1", text: "", replyToID: nil, attachmentIDs: [uploaded.id]))
        sender.close()

        for kept in [run, disk.launch()] {
            let later = try await open(daemon, kept: kept)
            let shown = try await shownPicture(later)
            #expect(shown.onPage == tinyPNG)
            await later.setTyping(true)
            later.close()
        }
        #expect(daemon.reads.isEmpty)
    }

    /// The disk holds at most its limit: past it the picture shown longest ago leaves first, and
    /// one larger than the largest file allowed is not kept at all.
    @Test func evictionKeepsTheBound() throws {
        let disk = Disk(limitBytes: 10)
        defer { disk.remove() }
        let scope = try #require(Self.scope)
        let (a, b, c) = (Data([1, 2, 3, 4]), Data([5, 6, 7, 8]), Data([9, 10, 11, 12]))
        let first = disk.launch()
        first.keep(a, hash: sha256(a), scope: scope)
        first.keep(b, hash: sha256(b), scope: scope)
        #expect(disk.files.byteCount == 8)
        // The next launch shows `a`: `b` is now the one shown longest ago.
        let second = disk.launch()
        #expect(second.data(sha256(a), scope: scope) == a)
        second.keep(c, hash: sha256(c), scope: scope)
        #expect(disk.files.byteCount == 8)
        let third = disk.launch()
        #expect(third.data(sha256(b), scope: scope) == nil)
        #expect(third.data(sha256(a), scope: scope) == a)
        #expect(third.data(sha256(c), scope: scope) == c)
        let large = Data(repeating: 7, count: 11)
        third.keep(large, hash: sha256(large), scope: scope)
        #expect(disk.launch().data(sha256(large), scope: scope) == nil)
        #expect(disk.files.byteCount <= 10)
        // Bytes that are not their hash's are kept nowhere.
        third.keep(a, hash: sha256(b), scope: scope)
        #expect(disk.launch().data(sha256(b), scope: scope) == nil)
    }

    /// Sign-out (``ChiefSession/discardTranscripts()`` empties the store) leaves nothing on disk.
    @Test func signOutClearsTheDisk() throws {
        let disk = Disk()
        defer { disk.remove() }
        let scope = try #require(Self.scope)
        let run = disk.launch()
        run.keep(tinyPNG, hash: sha256(tinyPNG), scope: scope)
        #expect(disk.launch().data(sha256(tinyPNG), scope: scope) == tinyPNG)
        run.removeAll()
        #expect(disk.files.byteCount == 0)
        #expect(run.data(sha256(tinyPNG), scope: scope) == nil)
        #expect(disk.launch().data(sha256(tinyPNG), scope: scope) == nil)
    }

    /// What one account read from one Mac is shown to no other account and for no other Mac: each
    /// reads the picture from its own Mac.
    @Test func anotherAccountOrMacReadsNothingFromDisk() async throws {
        let disk = Disk()
        defer { disk.remove() }
        let daemon = FakeDaemon()
        let hash = daemon.seedChiefPhoto(tinyPNG, hash: sha256(tinyPNG))
        let first = try await open(daemon, kept: disk.launch())
        _ = try await shownPicture(first)
        first.close()
        #expect(daemon.reads.count == 1)

        let others = [
            ChiefAttachmentBytes.scope(accountID: "user_b", macID: "mac_1"),
            ChiefAttachmentBytes.scope(accountID: "user_a", macID: "mac_2"),
            nil,
        ]
        for (index, other) in others.enumerated() {
            #expect(disk.launch().data(hash, scope: other) == nil)
            let backend = try await open(daemon, kept: disk.launch(), scope: other)
            let shown = try await shownPicture(backend)
            #expect(shown.onPage == nil)
            #expect(shown.drawn == tinyPNG)
            #expect(daemon.reads.count == 2 + index)
            backend.close()
        }
        // No account or no Mac known: no scope, so nothing is kept on disk.
        #expect(ChiefAttachmentBytes.scope(accountID: nil, macID: "mac_1") == nil)
        #expect(ChiefAttachmentBytes.scope(accountID: "user_a", macID: nil) == nil)
    }
}
