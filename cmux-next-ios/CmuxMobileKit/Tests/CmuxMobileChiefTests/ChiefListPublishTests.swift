import CmuxConversationCore
import Foundation
import Observation
import Testing
@testable import CmuxMobileChief

/// The conversations list sits under an open Chief conversation, and SwiftUI draws it again for
/// every change of what it reads from the session. The Chief bench's main-thread samples showed
/// that list taking about half the busy time of a burst (a redraw for every arriving message)
/// and more than half of a streaming reply's (a redraw for every frame of text). These pin what
/// the list is told, and when.
@Suite @MainActor struct ChiefListPublishTests {
    private func message(_ index: Int) -> ConversationMessage {
        ConversationMessage(id: "m\(index)", seq: index, clientMessageID: "chief-\(index)",
                            senderID: ChiefIdentity.standard.chiefID, sentAt: Date(), text: "message \(index)?")
    }

    @Test func aBurstInTheOpenConversationReachesTheListOnceItIsOver() async throws {
        let backend = LiveReplyBackend()
        let session = ChiefSession(backend: backend)
        defer { session.store.stop() }
        // Long enough that nothing publishes by time during the test.
        session.listPublishDelay = .seconds(600)
        session.listPublishInterval = .seconds(600)
        session.isVisible = true
        try await waitUntil("initial history") { session.store.hasLoadedNewest }
        let changes = ListChanges()
        changes.watch {
            _ = session.lastMessage
            _ = session.unreadCount
            // Home's row and its Needs You filter: both read what the open conversation has seen.
            _ = session.needsYou
        }
        for index in 1...40 {
            backend.continuation.yield(.message(message(index), eventSeq: index))
            if index % 8 == 0 {
                // Several arrivals, each its own change of the store.
                try await waitUntil("message \(index) in the transcript") { session.store.messages.last?.id == "m\(index)" }
            }
        }
        #expect(session.store.messages.last?.id == "m40")
        await changes.settle()
        #expect(session.lastMessage == nil, "the list is not told while the burst arrives in the open conversation")
        #expect(changes.count == 0)
        // The person leaves the conversation: the list shows the newest message at once.
        session.isVisible = false
        #expect(session.lastMessage?.id == "m40")
        #expect(session.unreadCount == session.store.unreadCount)
        // Every one of them was seen in the open conversation: Chief's question does not wait.
        #expect(!session.isWaitingOnYou)
    }

    @Test func theOpenConversationTellsTheListAMomentLater() async throws {
        let backend = LiveReplyBackend()
        let session = ChiefSession(backend: backend)
        defer { session.store.stop() }
        session.listPublishDelay = .milliseconds(5)
        session.listPublishInterval = .milliseconds(5)
        session.isVisible = true
        try await waitUntil("initial history") { session.store.hasLoadedNewest }
        backend.continuation.yield(.message(message(1), eventSeq: 1))
        try await waitUntil("the list's newest message") { session.lastMessage?.id == "m1" }
        backend.continuation.yield(.message(message(2), eventSeq: 2))
        try await waitUntil("the list's next newest message") { session.lastMessage?.id == "m2" }
    }

    @Test func aConversationOffScreenTellsTheListAtOnce() async throws {
        let backend = LiveReplyBackend()
        let session = ChiefSession(backend: backend)
        defer { session.store.stop() }
        session.listPublishDelay = .seconds(600)
        session.listPublishInterval = .seconds(600)
        try await waitUntil("initial history") { session.store.hasLoadedNewest }
        backend.continuation.yield(.message(message(1), eventSeq: 1))
        try await waitUntil("the list's newest message") { session.lastMessage?.id == "m1" }
        #expect(session.unreadCount == session.store.unreadCount)
    }

    @Test func aStreamingReplyRedrawsTheListWhenTheRunStartsAndEndsOnly() async {
        let session = ChiefSession(backend: LiveReplyBackend())
        defer { session.store.stop() }
        let changes = ListChanges()
        changes.watch { _ = session.isWorking }
        let key = "conversation-1\u{0}agent_mux\u{0}run-7"
        session.acceptLive(ChiefLive(key: key, step: "talk:0", text: "a"))
        await changes.settle()
        #expect(changes.count == 1)
        #expect(session.isWorking)
        for length in 2...200 {
            session.acceptLive(ChiefLive(key: key, step: "talk:0", text: String(repeating: "a", count: length)))
        }
        await changes.settle()
        #expect(changes.count == 1, "the text of a streaming reply is not what the list reads")
        #expect(session.isWorking)
        session.acceptLive(nil)
        await changes.settle()
        #expect(changes.count == 2)
        #expect(!session.isWorking)
    }
}

/// Counts changes to what it watches, as a SwiftUI view reading it would be drawn again
/// (re-armed after each).
@MainActor private final class ListChanges {
    var count = 0

    func watch(_ read: @escaping @MainActor () -> Void) {
        withObservationTracking { read() } onChange: { [weak self] in
            Task { @MainActor in
                self?.count += 1
                self?.watch(read)
            }
        }
    }

    /// Lets the changes already made be counted.
    func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }
}
