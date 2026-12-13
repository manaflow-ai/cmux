// The outbox's rules are Rust's (cmux-mobile-link-ffi `send_outbox.rs`, linked on iOS only): these run in
// the kit's iOS simulator tests. Its rules alone: `cargo test -p cmux-mobile-link-ffi send_outbox`.
#if canImport(CmuxMobileLinkFFI)
import CmuxConversationCore
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileChief

/// Aziz, 2026-12-05, iPhone on 5G: "sometimes Chief messages I send on iOS end up not delivered, then get
/// sent a few seconds later or get sent on second attempt." A send that meets the link to the Mac going
/// down waits for it ("Waiting for <Mac>…"), never Not Delivered, and goes out again under its own client
/// id once a link is back; the Mac's op ledger answers a copy it already has with that copy, so it posts
/// once. Before: Not Delivered after the dead link's reply deadline; a new link's store put its text back
/// in the composer, and sending it again posted a second copy under a new key (the Mac's Chief has "hey"
/// twice, 84 s apart, from 2025-10-15).
///
/// These drive the session as the phone's coordinator does: the Mac's Chief on a link, the link drops
/// (an offline Chief while it comes back), then a new link's Chief. They read only what the app shows
/// and what the Mac stored.
@Suite(.serialized) @MainActor struct ChiefSendLinkDropTests {
    /// Link down mid-send, the message lost with it: it waits, then the next link sends it once.
    @Test(.timeLimit(.minutes(1))) func aSendLostWithTheLinkWaitsAndGoesOutOnTheNextLink() async throws {
        let mac = FakeMacChief()
        let session = connectedSession(mac)
        defer { session.store.stop() }
        try await waitUntil("Chief to connect") { session.store.meID != nil }

        mac.next = .dropLink(landed: false)
        #expect(session.send(ConversationComposeMessage(text: "did the build finish?"), asksForAlerts: false))
        try await waitUntil("the dead link's send to end") { mac.attempts == 1 && mac.pendingDrops == 0 }
        try await settle()
        #expect(row(session, "did the build finish?")?.delivery?.isFailed != true, "never Not Delivered while the link comes back")

        // The coordinator: the link is gone, then a new one.
        session.use(ChiefOfflineBackend())
        #expect(row(session, "did the build finish?")?.delivery?.isFailed != true)
        session.use(mac.link())
        resendWhatTheComposerGot(session)
        try await waitUntil("the message to reach the Mac") { mac.stored.count == 1 && row(session, "did the build finish?")?.seq != nil }
        try await settle()
        #expect(mac.stored.map(\.text) == ["did the build finish?"], "the Mac has it once")
        #expect(session.store.messages.filter { $0.text == "did the build finish?" }.count == 1, "one bubble")
    }

    /// The Mac took it and only its answer was lost (the ack): the resend under the same client id is
    /// answered with the Mac's copy, so it posts once.
    @Test(.timeLimit(.minutes(1))) func aSendWhoseAnswerWasLostIsNotPostedTwice() async throws {
        let mac = FakeMacChief()
        let session = connectedSession(mac)
        defer { session.store.stop() }
        try await waitUntil("Chief to connect") { session.store.meID != nil }

        mac.next = .dropLink(landed: true)
        #expect(session.send(ConversationComposeMessage(text: "ship the notes"), asksForAlerts: false))
        try await waitUntil("the dead link's send to end") { mac.attempts == 1 && mac.pendingDrops == 0 }
        try await settle()
        #expect(row(session, "ship the notes")?.delivery?.isFailed != true, "never Not Delivered while the link comes back")

        session.use(ChiefOfflineBackend())
        session.use(mac.link())
        // What a person does with text that came back into the composer: sends it again.
        resendWhatTheComposerGot(session)
        try await waitUntil("the message to show as the Mac's") { row(session, "ship the notes")?.seq != nil }
        try await settle()
        #expect(mac.stored.map(\.text) == ["ship the notes"], "the Mac has it once, not a second copy under a new key")
        #expect(session.store.messages.filter { $0.text == "ship the notes" }.count == 1, "one bubble")
    }

    /// The link stays (a probe that failed, the link on standby) but the answer never came: the message
    /// waits and goes out again on the same link after a short backoff, once.
    @Test(.timeLimit(.minutes(1))) func aLostAnswerOnALinkThatStaysIsSentAgainOnce() async throws {
        let mac = FakeMacChief()
        let session = connectedSession(mac)
        defer { session.store.stop() }
        try await waitUntil("Chief to connect") { session.store.meID != nil }

        mac.next = .loseAnswer
        #expect(session.send(ConversationComposeMessage(text: "status?"), asksForAlerts: false))
        try await waitUntil("the first attempt to end") { mac.attempts == 1 && mac.pendingDrops == 0 }
        try await settle()
        #expect(row(session, "status?")?.delivery?.isFailed != true, "a lost answer is not a refusal")
        try await waitUntil("the resend to reach the Mac") { row(session, "status?")?.seq != nil }
        #expect(mac.attempts == 2, "sent again once")
        #expect(mac.stored.map(\.text) == ["status?"], "posted once")
    }

    /// The Mac refused it: Not Delivered at once, and never sent again by itself.
    @Test(.timeLimit(.minutes(1))) func aRefusalIsNotDeliveredAndNotResent() async throws {
        let mac = FakeMacChief()
        let session = connectedSession(mac)
        defer { session.store.stop() }
        try await waitUntil("Chief to connect") { session.store.meID != nil }

        mac.next = .refuse
        #expect(session.send(ConversationComposeMessage(text: "rm -rf"), asksForAlerts: false))
        try await waitUntil("Not Delivered") { row(session, "rm -rf")?.delivery?.isFailed == true }
        session.use(ChiefOfflineBackend())
        session.use(mac.link())
        try await waitUntil("the new link to connect") { session.store.connection == .connected }
        try await settle()
        #expect(mac.attempts == 1, "a refusal is never sent again by itself")
        #expect(mac.stored.isEmpty)
    }

    // MARK: Helpers

    /// A session on `mac`'s Chief, as the coordinator makes it: Chief offline, the Mac named, its link.
    private func connectedSession(_ mac: FakeMacChief) -> ChiefSession {
        let session = ChiefSession(backend: ChiefOfflineBackend())
        session.macID = "mac-studio"
        session.macName = "Studio"
        session.use(mac.link())
        return session
    }

    /// A person sends what came back into Chief's composer (the old behavior's "second attempt").
    private func resendWhatTheComposerGot(_ session: ChiefSession) {
        guard let text = session.takeUnsentText(), !text.isEmpty else { return }
        _ = session.send(ConversationComposeMessage(text: text), asksForAlerts: false)
    }

    /// Lets the main actor run what the last change started (a failure's row update, a resend).
    private func settle() async throws {
        for _ in 0..<20 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(200))
    }
}

/// The newest of my rows with `text`.
@MainActor private func row(_ session: ChiefSession, _ text: String) -> ConversationMessage? {
    session.store.messages.last { $0.text == text }
}

/// The Mac's Chief behind several links: one conversation and one op ledger (keyed by the client
/// message id, as the Mac's `op_ledger_v2` is), whatever link a send comes on.
final class FakeMacChief: @unchecked Sendable { // crash-allow: lock-guarded
    enum Next { case deliver, dropLink(landed: Bool), loseAnswer, refuse }

    private let lock = NSLock()
    private var _stored: [ConversationMessage] = []
    private var _attempts = 0
    private var _pendingDrops = 0
    private var _next: Next = .deliver
    let identity = ChiefIdentity.standard
    let conversationID = "conv_chief_mac"

    var stored: [ConversationMessage] { lock.withLock { _stored } }
    /// Photo bytes uploaded on any link, by the id the upload answered with, and the bytes each
    /// stored message named (by its client id).
    private var _uploads: [String: Data] = [:]
    private var _media: [String: [Data]] = [:]
    var media: [String: [Data]] { lock.withLock { _media } }

    /// The type each upload named, in order.
    private var _uploadTypes: [String] = []
    var uploadTypes: [String] { lock.withLock { _uploadTypes } }

    func upload(_ data: Data, type: String = "image/jpeg") -> String {
        lock.withLock {
            let id = "att:\(_uploads.count + 1)"
            _uploads[id] = data
            _uploadTypes.append(type)
            return id
        }
    }
    var attempts: Int { lock.withLock { _attempts } }
    /// Sends that are failing now (their failure not thrown yet).
    var pendingDrops: Int { lock.withLock { _pendingDrops } }
    /// What the next send meets; it goes back to `.deliver` after one send.
    var next: Next {
        get { lock.withLock { _next } }
        set { lock.withLock { _next = newValue } }
    }

    /// A new link to this Mac's Chief.
    func link() -> FakeMacLink { FakeMacLink(mac: self) }

    /// The ledger: a client id seen before gets the copy the Mac has.
    func take(_ draft: ConversationOutgoingDraft) -> ConversationMessage {
        lock.withLock {
            if let existing = _stored.first(where: { $0.clientMessageID == draft.clientMessageID }) { return existing }
            let seq = 100 + _stored.count + 1
            let message = ConversationMessage(
                id: "msg_mac_\(seq)", seq: seq, clientMessageID: draft.clientMessageID, senderID: identity.meID,
                sentAt: Date(), text: draft.text, delivery: .delivered
            )
            _stored.append(message)
            _media[draft.clientMessageID] = draft.attachmentIDs.compactMap { _uploads[$0] }
            return message
        }
    }

    /// Every send meets a dropping link until this is cleared (a Mac that stays away).
    var away: Bool {
        get { lock.withLock { _away } }
        set { lock.withLock { _away = newValue } }
    }
    private var _away = false

    func begin() -> Next {
        lock.withLock {
            _attempts += 1
            let next = _away ? .dropLink(landed: false) : _next
            _next = .deliver
            if case .deliver = next {} else { _pendingDrops += 1 }
            return next
        }
    }

    func ended() { lock.withLock { _pendingDrops -= 1 } }

    func page(limit: Int) -> ConversationHistoryPage {
        let all = stored
        return ConversationHistoryPage(messages: Array(all.suffix(limit)), hasMore: all.count > limit)
    }
}

/// One link to ``FakeMacChief``: it says hello, and a send that drops the link says so first.
final class FakeMacLink: ConversationBackend, @unchecked Sendable { // crash-allow: lock-guarded
    let mac: FakeMacChief
    private let lock = NSLock()
    private var continuation: AsyncStream<ConversationBackendEvent>.Continuation?

    init(mac: FakeMacChief) { self.mac = mac }

    func events() -> AsyncStream<ConversationBackendEvent> {
        let (stream, continuation) = AsyncStream<ConversationBackendEvent>.makeStream(bufferingPolicy: .unbounded)
        lock.withLock { self.continuation = continuation }
        continuation.yield(.connected(info: mac.identity.info(id: mac.conversationID), meID: mac.identity.meID, lagged: false))
        let head = mac.stored.compactMap(\.seq).max() ?? 0
        continuation.yield(.readState(ConversationReadState(lastReadSeq: head, unreadCount: 0, headSeq: head)))
        return stream
    }

    func history(beforeSeq: Int?, limit: Int) async throws -> ConversationHistoryPage { mac.page(limit: limit) }

    func send(_ draft: ConversationOutgoingDraft) async throws -> ConversationMessage {
        let next = mac.begin()
        defer { if case .deliver = next {} else { mac.ended() } }
        switch next {
        case .deliver:
            return mac.take(draft)
        case let .dropLink(landed):
            if landed { _ = mac.take(draft) }
            lock.withLock { continuation }?.yield(.disconnected(reason: "The link to the Mac dropped"))
            try await Task.sleep(for: .milliseconds(50))
            throw LinkError(code: "reply_timeout", message: "the Mac did not answer in time")
        case .loseAnswer:
            _ = mac.take(draft)
            throw LinkError(code: "reply_timeout", message: "the Mac did not answer in time")
        case .refuse:
            throw ConversationBackendError(code: -32000, message: "forbidden: not this phone's")
        }
    }

    private var unsupported: ConversationBackendError { .init(code: -32601, message: "not in this test") }
    func react(messageID: String, reaction: ConversationReaction?) async throws -> ConversationMessage { throw unsupported }
    func edit(messageID: String, text: String) async throws -> ConversationMessage { throw unsupported }
    func unsend(messageID: String) async throws -> ConversationMessage { throw unsupported }
    func setTyping(_ isTyping: Bool) async {}
    func markRead(upToSeq: Int) async {}
    func uploadImage(_ data: Data, mimeType: String) async throws -> ConversationAttachment {
        ConversationAttachment(id: mac.upload(data, type: mimeType), kind: .image, width: 0, height: 0, url: nil)
    }
    func close() { lock.withLock { continuation }?.finish() }
    func linkPreview(for url: URL) async throws -> ConversationLinkPreview? { nil }
    func votePoll(messageID: String, optionID: String, selected: Bool) async throws -> ConversationMessage { throw unsupported }
    func addPollOption(messageID: String, text: String) async throws -> ConversationMessage { throw unsupported }
    func scheduledMessages() async throws -> [ConversationMessage] { [] }
    func scheduleSend(_ draft: ConversationOutgoingDraft, at date: Date) async throws -> ConversationMessage { throw unsupported }
    func reschedule(scheduledID: String, to date: Date) async throws -> ConversationMessage { throw unsupported }
    func cancelScheduled(scheduledID: String) async throws { throw unsupported }
    func sendScheduledNow(scheduledID: String) async throws -> ConversationMessage { throw unsupported }
}
#endif
