import CmuxConversationCore
import CmuxMobileTransport
import CryptoKit
import Foundation
import os
import Testing
@testable import CmuxMobileChief

/// Opening Chief on a Mac: how many reads it takes, and that nothing waits on a photo's bytes.
@Suite struct ChiefOpenTripsTests {
    private func open(_ daemon: FakeDaemon, conversation: String? = "conv_chief",
                      keptBytes: ChiefAttachmentBytes = ChiefAttachmentBytes()) async throws -> ChiefDaemonBackend {
        let link = MockMacLink { _, request in daemon.respond(request) }
        let channel = try await link.openChannel(service: ChiefDaemonBackend.service, args: [:])
        return ChiefDaemonBackend(client: DaemonClient(channel: channel), conversationID: conversation, keptBytes: keptBytes)
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The conversation the link's probe found, `subscribe` and one snapshot: the store's first
    /// page and the history sync's are that snapshot, not two more reads.
    @Test func openingReadsTheNewestPageOnce() async throws {
        let daemon = FakeDaemon()
        daemon.queueChiefMessage("earlier")
        let backend = try await open(daemon)
        var events = backend.events().makeAsyncIterator()
        guard case .connected? = await events.next() else {
            Issue.record("expected connected first")
            return
        }
        let page = try await backend.newestPage(limit: ChiefDaemonBackend.newestPageSize)
        let kept = try await backend.historyForKeeping(beforeSeq: nil, limit: ChiefDaemonBackend.newestPageSize)
        #expect(page.messages.map(\.text) == ["earlier"])
        #expect(kept.messages.map(\.id) == page.messages.map(\.id))
        #expect(daemon.commands == ["subscribe", "conversation-snapshot"])
        backend.close()
    }

    /// A Mac from before a phone had its owner's rights refuses a conversation its channel has
    /// not listed: the connection reads the list once and asks again, so it still opens.
    @Test func aMacThatWantsTheListFirstStillOpens() async throws {
        let daemon = FakeDaemon()
        daemon.queueChiefMessage("earlier")
        let listed = OSAllocatedUnfairLock(initialState: false)
        let link = MockMacLink { _, request in
            let object = (try? JSONSerialization.jsonObject(with: request.dropLast())) as? [String: Any] ?? [:]
            let cmd = object["cmd"] as? String
            if cmd == "conversation-list" { listed.withLock { $0 = true } }
            if cmd == "conversation-snapshot", !listed.withLock({ $0 }), let id = object["id"] {
                return [daemon.line(["id": id, "ok": false, "error_code": "conversation_rejected", "reason": "unknown_conversation"])]
            }
            return daemon.respond(request)
        }
        let channel = try await link.openChannel(service: ChiefDaemonBackend.service, args: [:])
        let backend = ChiefDaemonBackend(client: DaemonClient(channel: channel), conversationID: "conv_chief",
                                         keptBytes: ChiefAttachmentBytes())
        var events = backend.events().makeAsyncIterator()
        guard case .connected? = await events.next() else {
            Issue.record("expected connected after the list")
            return
        }
        let page = try await backend.newestPage(limit: ChiefDaemonBackend.newestPageSize)
        #expect(page.messages.map(\.text) == ["earlier"])
        #expect(daemon.commands == ["subscribe", "conversation-list", "subscribe", "conversation-snapshot"])
        backend.close()
    }

    /// The kept snapshot is the newest page only while nothing changed: after a change the page is
    /// read again, so what was read at connect is never shown as current.
    @Test func aChangeAfterTheConnectReadsThePageAgain() async throws {
        let daemon = FakeDaemon()
        daemon.queueChiefMessage("earlier")
        let backend = try await open(daemon)
        var events = backend.events().makeAsyncIterator()
        _ = await events.next()
        daemon.queueChiefMessage("newer")
        // Any reply carries the queued event.
        await backend.setTyping(true)
        var heard = false
        while !heard, let event = await events.next() {
            if case .message(let message, _) = event, message.text == "newer" { heard = true }
        }
        let page = try await backend.newestPage(limit: ChiefDaemonBackend.newestPageSize)
        #expect(page.messages.map(\.text) == ["earlier", "newer"])
        #expect(daemon.commands.filter { $0 == "conversation-snapshot" }.count == 2)
        backend.close()
    }

    /// My own send changes the conversation before its event comes back: the next page is read, not the kept one.
    @Test func mySendReadsThePageAgain() async throws {
        let daemon = FakeDaemon()
        let backend = try await open(daemon)
        var events = backend.events().makeAsyncIterator()
        _ = await events.next()
        _ = try await backend.send(ConversationOutgoingDraft(clientMessageID: "c-1", text: "hello", replyToID: nil, attachmentIDs: []))
        let page = try await backend.newestPage(limit: ChiefDaemonBackend.newestPageSize)
        #expect(page.messages.contains { $0.clientMessageID == "c-1" })
        backend.close()
    }

    /// A photo never holds its message: the page comes back without the bytes, and the message is drawn again with them.
    @Test func aPhotoIsReadBehindItsMessage() async throws {
        let daemon = FakeDaemon()
        let hash = daemon.seedChiefPhoto(tinyPNG, hash: sha256(tinyPNG))
        let kept = ChiefAttachmentBytes()
        let backend = try await open(daemon, keptBytes: kept)
        var events = backend.events().makeAsyncIterator()
        _ = await events.next()
        let page = try await backend.newestPage(limit: ChiefDaemonBackend.newestPageSize)
        let shown = try #require(page.messages.first { !$0.attachments.isEmpty })
        #expect(shown.attachments.first?.id == "att:\(hash)")
        #expect(shown.attachments.first?.localData == nil)
        var drawn: ConversationMessage?
        while drawn == nil, let event = await events.next() {
            if case .message(let message, _) = event, message.id == shown.id { drawn = message }
        }
        #expect(drawn?.attachments.first?.localData == tinyPNG)
        #expect(daemon.reads.count == 1)
        backend.close()

        // The next connection of this run (a reconnect) has the bytes: the page carries them and nothing is read.
        let again = try await open(daemon, keptBytes: kept)
        var next = again.events().makeAsyncIterator()
        _ = await next.next()
        let second = try await again.newestPage(limit: ChiefDaemonBackend.newestPageSize)
        #expect(second.messages.first { !$0.attachments.isEmpty }?.attachments.first?.localData == tinyPNG)
        #expect(daemon.reads.count == 1)
        again.close()
    }

    /// The kept history holds no bytes, so its pages read none.
    @Test func keptHistoryReadsNoAttachmentBytes() async throws {
        let daemon = FakeDaemon()
        _ = daemon.seedChiefPhoto(tinyPNG, hash: sha256(tinyPNG))
        let backend = try await open(daemon)
        var events = backend.events().makeAsyncIterator()
        _ = await events.next()
        let page = try await backend.historyForKeeping(beforeSeq: nil, limit: ChiefDaemonBackend.newestPageSize)
        #expect(page.messages.contains { !$0.attachments.isEmpty })
        // A round trip later nothing was asked for.
        await backend.setTyping(true)
        #expect(daemon.reads.isEmpty)
        backend.close()
    }

    /// With a bytes channel, a photo's reads and an upload's pieces go over it and the conversation's
    /// own channel carries none of them; the message that names the upload goes on the conversation's.
    @Test func attachmentBytesGoOverTheirOwnChannel() async throws {
        let daemon = FakeDaemon()
        _ = daemon.seedChiefPhoto(tinyPNG, hash: sha256(tinyPNG))
        let main = Commands()
        let bytes = Commands()
        let link = MockMacLink { _, request in
            main.note(request)
            return daemon.respond(request)
        }
        let bytesLink = MockMacLink { _, request in
            bytes.note(request)
            return daemon.respond(request)
        }
        let channel = try await link.openChannel(service: ChiefDaemonBackend.service, args: [:])
        let backend = ChiefDaemonBackend(client: DaemonClient(channel: channel), conversationID: "conv_chief",
                                         keptBytes: ChiefAttachmentBytes()) {
            DaemonClient(channel: try await bytesLink.openChannel(service: ChiefDaemonBackend.service, args: [:]))
        }
        var events = backend.events().makeAsyncIterator()
        _ = await events.next()
        let page = try await backend.newestPage(limit: ChiefDaemonBackend.newestPageSize)
        let shown = try #require(page.messages.first { !$0.attachments.isEmpty })
        var drawn = false
        while !drawn, let event = await events.next() {
            if case .message(let message, _) = event, message.id == shown.id, message.attachments.first?.localData != nil { drawn = true }
        }
        let other = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3])
        let uploaded = try await backend.uploadImage(other, mimeType: "image/png")
        _ = try await backend.send(ConversationOutgoingDraft(clientMessageID: "p-1", text: "", replyToID: nil, attachmentIDs: [uploaded.id]))
        #expect(bytes.all.contains("conversation-attachment-read"))
        #expect(bytes.all.filter { $0 == "conversation-attachment-upload" }.count == 3)
        #expect(!main.all.contains { $0.hasPrefix("conversation-attachment") })
        #expect(main.all.contains("conversation-op"))
        #expect(!bytes.all.contains("conversation-op"))
        backend.close()
    }

    /// A bytes channel that does not open leaves bytes on the conversation's own channel.
    @Test func bytesFallBackToTheConversationsChannel() async throws {
        let daemon = FakeDaemon()
        let link = MockMacLink { _, request in daemon.respond(request) }
        let channel = try await link.openChannel(service: ChiefDaemonBackend.service, args: [:])
        let backend = ChiefDaemonBackend(client: DaemonClient(channel: channel), conversationID: "conv_chief",
                                         keptBytes: ChiefAttachmentBytes()) {
            throw LinkError(code: "refused", message: "no second channel")
        }
        var events = backend.events().makeAsyncIterator()
        _ = await events.next()
        let uploaded = try await backend.uploadImage(tinyPNG, mimeType: "image/png")
        #expect(uploaded.localData == tinyPNG)
        #expect(daemon.commands.filter { $0 == "conversation-attachment-upload" }.count == 3)
        backend.close()
    }

    /// The connection's snapshot is the store's first page only while both ask for as many messages.
    @Test @MainActor func theConnectionReadsTheStoresPage() {
        #expect(ChiefDaemonBackend.newestPageSize == ConversationStore.defaultPageSize)
    }

    @Test func bytesAreKeptOnlyUnderTheirOwnHashAndWithinTheLimit() {
        let kept = ChiefAttachmentBytes(byteLimit: 10)
        let (a, b, c) = (Data([1, 2, 3, 4]), Data([5, 6, 7, 8]), Data([9, 10, 11, 12]))
        kept.keep(a, hash: "not-its-hash")
        #expect(kept.data("not-its-hash") == nil)
        kept.keep(a, hash: sha256(a))
        kept.keep(b, hash: sha256(b))
        #expect(kept.data(sha256(a)) == a)
        // Past the limit the bytes used longest ago leave: `b`, since `a` was just read.
        kept.keep(c, hash: sha256(c))
        #expect(kept.data(sha256(b)) == nil)
        #expect(kept.data(sha256(a)) == a)
        #expect(kept.data(sha256(c)) == c)
        #expect(kept.byteCount == 8)
        kept.keep(Data(repeating: 0, count: 11), hash: sha256(Data(repeating: 0, count: 11)))
        #expect(kept.byteCount == 8)
        kept.removeAll()
        #expect(kept.byteCount == 0)
    }
}

/// The commands one channel carried.
private final class Commands: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [String] = []

    func note(_ request: Data) {
        let cmd = (try? JSONSerialization.jsonObject(with: request.dropLast()) as? [String: Any])?["cmd"] as? String
        lock.withLock { if let cmd { seen.append(cmd) } }
    }

    var all: [String] { lock.withLock { seen } }
}
