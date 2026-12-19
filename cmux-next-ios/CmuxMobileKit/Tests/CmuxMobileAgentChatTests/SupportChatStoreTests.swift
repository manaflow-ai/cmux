import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// The support chat's store (``SupportChatStore``): idempotent merges by `clientId`, the poll cursor,
/// the offline queue and Retry, against a scripted client.
@MainActor @Suite struct SupportChatStoreTests {
    /// A scripted `/v1/support/*`: what each poll returns, whether sends succeed, and what was asked.
    actor FakeClient: SupportChatClient {
        enum Mode { case online, offline, refuse, disabled }
        var mode: Mode = .online
        var pages: [[SupportMessage]] = []
        private(set) var afters: [String?] = []
        private(set) var sent: [SupportOutgoing] = []
        private var nextID = 100

        func set(_ mode: Mode) { self.mode = mode }
        func enqueue(_ messages: [SupportMessage]) { pages.append(messages) }

        func thread(after: String?) async throws -> SupportThreadPage {
            afters.append(after)
            try check()
            return SupportThreadPage(thread: .init(id: "t1", status: "open"), messages: pages.isEmpty ? [] : pages.removeFirst())
        }

        func send(_ message: SupportOutgoing) async throws -> SupportMessage {
            try check()
            sent.append(message)
            nextID += 1
            return SupportMessage(id: "m\(nextID)", clientId: message.clientId, role: .user, body: message.body,
                                  attachments: message.attachments.enumerated().map {
                                      SupportAttachment(id: "a\(nextID)-\($0.offset)", name: $0.element.name, mime: $0.element.mime, size: $0.element.data.count)
                                  },
                                  createdAt: "2026-12-19T12:00:00Z")
        }

        func attachment(id: String) async throws -> Data { Data(id.utf8) }

        private func check() throws {
            switch mode {
            case .online: return
            case .offline: throw URLError(.notConnectedToInternet)
            case .refuse: throw SupportChatFailure.refused("body_too_long")
            case .disabled: throw SupportChatFailure.disabled
            }
        }
    }

    private func message(_ id: String, clientId: String? = nil, role: SupportMessage.Role = .support, body: String = "hi") -> SupportMessage {
        SupportMessage(id: id, clientId: clientId, role: role, body: body, createdAt: "2026-12-19T12:00:00Z")
    }

    @Test func aMessageSeenTwiceIsOneRow() async {
        let client = FakeClient()
        let store = SupportChatStore(client: client, storage: SupportMemoryOutbox())
        await store.send(body: "Hello")
        #expect(store.outbox.isEmpty)
        #expect(store.messages.count == 1)
        let stored = store.messages[0]
        // The next poll returns the same message: still one row.
        await client.enqueue([stored])
        await store.refresh()
        #expect(store.messages.count == 1)
        #expect(store.rows.count == 1)
        // And a retry the service answers with the same message (idempotent clientId) changes nothing.
        store.merge([stored], advancesCursor: false)
        #expect(store.rows.map(\.id) == ["m-\(stored.clientId!)"])
    }

    @Test func aPollThatReturnsAnOutboxMessageTakesItOutOfTheOutbox() {
        let storage = SupportMemoryOutbox([SupportOutgoing(clientId: "c1", body: "Hello", state: .queued)])
        let store = SupportChatStore(client: FakeClient(), storage: storage)
        #expect(store.rows.count == 1)
        store.merge([message("m1", clientId: "c1", role: .user, body: "Hello")], advancesCursor: true)
        #expect(store.outbox.isEmpty)
        #expect(storage.load().isEmpty)
        #expect(store.rows.count == 1)
        guard case .delivered = store.rows[0] else { Issue.record("expected the delivered copy"); return }
    }

    @Test func theCursorMovesOnlyWithPolls() async {
        let client = FakeClient()
        let store = SupportChatStore(client: client, storage: SupportMemoryOutbox())
        await client.enqueue([message("m1"), message("m2")])
        await store.refresh()
        #expect(store.cursor == "m2")
        // A send's answer has a newer id but does not move the cursor: a reply stored before it would be skipped.
        await store.send(body: "Question")
        #expect(store.cursor == "m2")
        await client.enqueue([message("m3", body: "reply written before the question landed"),
                              store.messages.last!])
        await store.refresh()
        #expect(await client.afters == [nil, "m2"])
        #expect(store.messages.map(\.id) == ["m1", "m2", store.messages[2].id, "m3"])
        #expect(store.messages.count == 4)
        #expect(store.cursor == store.messages[2].id)
    }

    @Test func aFullPageReadsTheNextOneAtOnce() async {
        let client = FakeClient()
        let store = SupportChatStore(client: client, storage: SupportMemoryOutbox())
        await client.enqueue((0..<SupportChatStore.pageSize).map { message("p\($0)") })
        await client.enqueue([message("last")])
        await store.refresh()
        #expect(store.messages.count == SupportChatStore.pageSize + 1)
        #expect(await client.afters == [nil, "p\(SupportChatStore.pageSize - 1)"])
        #expect(store.cursor == "last")
    }

    @Test func offlineMessagesWaitAndGoInOrderOnReconnect() async {
        let client = FakeClient()
        await client.set(.offline)
        let storage = SupportMemoryOutbox()
        let store = SupportChatStore(client: client, storage: storage)
        await store.refresh()
        #expect(store.isOffline)
        #expect(store.phase == .ready)
        await store.send(body: "first")
        await store.send(body: "second")
        #expect(store.outbox.map(\.state) == [.queued, .queued])
        #expect(storage.load().map(\.body) == ["first", "second"])
        #expect(await client.sent.isEmpty)
        // Back online: the next poll answers, the queue goes oldest first.
        await client.set(.online)
        await store.refresh()
        #expect(!store.isOffline)
        #expect(await client.sent.map(\.body) == ["first", "second"])
        #expect(store.outbox.isEmpty)
        #expect(storage.load().isEmpty)
        #expect(store.messages.map(\.body) == ["first", "second"])
    }

    @Test func aSendThatLosesTheConnectionIsQueued() async {
        let client = FakeClient()
        let store = SupportChatStore(client: client, storage: SupportMemoryOutbox())
        await store.refresh()
        await client.set(.offline)
        await store.send(body: "hello")
        #expect(store.isOffline)
        #expect(store.outbox.first?.state == .queued)
    }

    @Test func aRefusedMessageFailsAndRetryDeliversIt() async {
        let client = FakeClient()
        await client.set(.refuse)
        let store = SupportChatStore(client: client, storage: SupportMemoryOutbox())
        await store.send(body: "hello")
        #expect(store.outbox.first?.state == .failed("body_too_long"))
        // A poll does not send a failed message again: only Retry does.
        await client.set(.online)
        await store.refresh()
        #expect(store.outbox.first?.state == .failed("body_too_long"))
        #expect(await client.sent.isEmpty)
        let clientId = store.outbox[0].clientId
        await store.retry(clientId)
        #expect(store.outbox.isEmpty)
        #expect(store.messages.first?.clientId == clientId)
        #expect(await client.sent.map(\.clientId) == [clientId])
    }

    @Test func aMessageTheAppDiedSendingIsQueuedAtLaunch() {
        let storage = SupportMemoryOutbox([SupportOutgoing(clientId: "c1", body: "Hello", state: .sending),
                                           SupportOutgoing(clientId: "c2", body: "Bad", state: .failed("no"))])
        let store = SupportChatStore(client: FakeClient(), storage: storage)
        #expect(store.outbox.map(\.state) == [.queued, .failed("no")])
    }

    @Test func discardRemovesAnUndeliveredMessage() {
        let storage = SupportMemoryOutbox([SupportOutgoing(clientId: "c1", body: "Hello", state: .failed("no"))])
        let store = SupportChatStore(client: FakeClient(), storage: storage)
        store.discard("c1")
        #expect(store.isEmpty)
        #expect(storage.load().isEmpty)
    }

    @Test func supportDisabledStopsPolling() async {
        let client = FakeClient()
        await client.set(.disabled)
        let store = SupportChatStore(client: client, storage: SupportMemoryOutbox())
        await store.refresh()
        #expect(store.phase == .disabled)
        await store.refresh()
        #expect(await client.afters.count == 1)
    }

    @Test func emptyTextSendsNothing() async {
        let client = FakeClient()
        let store = SupportChatStore(client: client, storage: SupportMemoryOutbox())
        await store.send(body: "  \n ")
        #expect(store.isEmpty)
        #expect(await client.sent.isEmpty)
    }

    @Test func ownAttachmentBytesAreKeptUnderTheServicesIDs() async {
        let client = FakeClient()
        let store = SupportChatStore(client: client, storage: SupportMemoryOutbox())
        let bytes = Data([0x89, 0x50, 0x4E, 0x47])
        await store.send(body: "screenshot", attachments: [SupportOutgoingAttachment(name: "a.png", mime: "image/png", data: bytes)])
        let id = store.messages[0].attachments[0].id
        #expect(store.attachmentData[id] == bytes)
    }

    @Test func connectionErrorsReadAsOffline() {
        #expect(SupportChatFailure.classify(URLError(.notConnectedToInternet)) == .offline)
        #expect(SupportChatFailure.classify(URLError(.timedOut)) == .offline)
        #expect(SupportChatFailure.classify(SupportChatFailure.disabled) == .disabled)
        if case .refused = SupportChatFailure.classify(URLError(.badServerResponse)) {} else { Issue.record("a bad response is not offline") }
    }

    @Test func theWireMessageDecodes() throws {
        let json = #"{"id":"m1","clientId":null,"role":"support","body":"Hi","attachments":[{"id":"a1","name":"x.pdf","mime":"application/pdf","size":12}],"createdAt":"2026-12-19T12:00:00Z"}"#
        let message = try JSONDecoder().decode(SupportMessage.self, from: Data(json.utf8))
        #expect(message.role == .support && message.clientId == nil && message.attachments.first?.size == 12)
        let body = SupportOutgoing(clientId: "c1", body: "b", attachments: [SupportOutgoingAttachment(name: "p.png", mime: "image/png", data: Data([1, 2]))]).requestBody
        #expect(body["clientId"] as? String == "c1")
        #expect((body["attachments"] as? [[String: String]])?.first?["dataBase64"] == "AQI=")
    }
}
