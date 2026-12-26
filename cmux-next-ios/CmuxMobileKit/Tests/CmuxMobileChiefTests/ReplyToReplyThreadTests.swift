#if canImport(UIKit)
import Testing
import UIKit
@testable import CmuxConversationCore
@testable import CmuxConversationUI

/// A message sent from an open reply thread shows in that thread, whichever of its messages it
/// answers. Threads are flat but a message records the one it answers, so a reply to a reply names
/// the reply: the thread kept only messages that named its root, and dropped it (Lawrence,
/// 2026-12-20, a recording on an iPhone Duo).
@MainActor
@Suite(.serialized)
struct ReplyToReplyThreadTests {
    /// Chief's message, Chief's reply to it, and a message outside the thread.
    private static let history = [
        message("root", 1, "Sing-along: playback verification queued."),
        message("reply", 2, "Group invitations fixed at the source.", replyTo: "root"),
        message("other", 3, "Unrelated."),
    ]

    private static func message(_ id: String, _ seq: Int, _ text: String, replyTo: String? = nil) -> ConversationMessage {
        ConversationMessage(id: id, seq: seq, clientMessageID: nil, senderID: "agent",
                            sentAt: Date(timeIntervalSinceNow: Double(seq - 10) * 60), text: text, replyToID: replyTo)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["root", "reply"])
    func aSentReplyJoinsTheOpenThread(answering id: String) async throws {
        let controller = try await openController()
        defer { controller.store.stop() }
        controller.enterReplyMode(for: try #require(controller.store.message(id: id)))
        #expect(threadIDs(controller) == ["root", "reply"])

        for text in ["First", "Second"] {
            controller.composer.textView.text = text
            controller.composerDidTapSend(controller.composer)
            #expect(threadTexts(controller).last == text, "answering \(id)")
            // It still names the message it answers: that is what Chief reads.
            #expect(controller.store.messages.last?.replyToID == id)
        }
        #expect(threadTexts(controller).count == 4)
        #expect(!threadIDs(controller).contains("other"))
        let overlay = try #require(controller.replyOverlay)
        #expect(overlay.content.contentOffset.y >= overlay.content.contentSize.height - overlay.content.bounds.height - 1, "the thread follows my reply")
    }

    /// A reply to my own nested reply, opened again later, opens the whole thread.
    @Test(.timeLimit(.minutes(1))) func aNestedReplyOpensTheWholeThread() async throws {
        let controller = try await openController(history: Self.history + [Self.message("nested", 4, "And then?", replyTo: "reply")])
        defer { controller.store.stop() }
        controller.enterReplyMode(for: try #require(controller.store.message(id: "nested")))
        #expect(threadIDs(controller) == ["root", "reply", "nested"])
        #expect(controller.replyTarget?.id == "nested")
        // The quote and reply count open a thread by the message they name.
        controller.openThread(rootID: "reply")
        #expect(threadIDs(controller) == ["root", "reply", "nested"])
    }

    private func threadCells(_ controller: ConversationViewController) -> [MessageCell] {
        controller.replyOverlay?.content.subviews.compactMap { $0 as? MessageCell } ?? []
    }

    private func threadIDs(_ controller: ConversationViewController) -> [String] {
        threadCells(controller).compactMap { $0.model?.message.id }
    }

    private func threadTexts(_ controller: ConversationViewController) -> [String] {
        threadCells(controller).compactMap { $0.model?.message.text }
    }

    private func openController(history: [ConversationMessage] = history) async throws -> ConversationViewController {
        let controller = ConversationViewController(store: ConversationStore(backend: ThreadBackend(messages: history)))
        controller.loadViewIfNeeded()
        let (loaded, continuation) = AsyncStream<Void>.makeStream()
        controller.store.addObserver { change in
            if change == .reset { continuation.yield(()); continuation.finish() }
        }
        controller.store.apply(.connected(info: .init(id: "demo", title: "Chief", kind: .direct, participants: []), meID: "me", lagged: false))
        var pages = loaded.makeAsyncIterator()
        _ = await pages.next()
        try #require(controller.store.hasLoadedNewest)
        controller.view.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        controller.view.layoutIfNeeded()
        return controller
    }
}

/// A backend whose sends never answer: the sent row stays the phone's own.
private final class ThreadBackend: ConversationBackend, Sendable {
    let messages: [ConversationMessage]
    init(messages: [ConversationMessage]) { self.messages = messages }
    func events() -> AsyncStream<ConversationBackendEvent> { AsyncStream { $0.finish() } }
    func history(beforeSeq: Int?, limit: Int) async throws -> ConversationHistoryPage {
        .init(messages: messages, hasMore: false)
    }
    private var unsupported: ConversationBackendError { .init(code: -1, message: "Not in thread tests") }
    func send(_ draft: ConversationOutgoingDraft) async throws -> ConversationMessage {
        let (never, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        for await _ in never {}
        throw CancellationError()
    }
    func react(messageID: String, reaction: ConversationReaction?) async throws -> ConversationMessage { throw unsupported }
    func edit(messageID: String, text: String) async throws -> ConversationMessage { throw unsupported }
    func unsend(messageID: String) async throws -> ConversationMessage { throw unsupported }
    func setTyping(_ isTyping: Bool) async {}
    func markRead(upToSeq: Int) async {}
    func uploadImage(_ data: Data, mimeType: String) async throws -> ConversationAttachment { throw unsupported }
    func close() {}
}
#endif
