#if os(iOS)
import CmuxConversationCore
import CmuxConversationUI
import Foundation
import Testing
import UIKit
@testable import CmuxMobileChief

/// Aziz, 2026-12-09, on the reply that streamed in a bubble over the end of the conversation with
/// a "Writing the reply" line under it: "Remove the capability that shows the agent writing its
/// reply, it's redundant information that is presented in an invasive way. Let's keep the UI
/// simple for now." A Chief at work shows as the conversation's own typing dots and nothing else;
/// the reply shows when its message arrives.
@MainActor
@Suite struct ChiefNoLiveBubbleTests {
    private static let chief = ChiefIdentity.standard.chiefID
    private static let run = "conversation-1\u{0}agent_mux\u{0}run-7"

    private func session() async throws -> (ChiefSession, LiveReplyBackend) {
        let backend = LiveReplyBackend()
        let session = ChiefSession(backend: backend)
        session.isVisible = true
        try await waitUntil("initial history") { session.store.hasLoadedNewest }
        return (session, backend)
    }

    @Test func aRunShowsAsTheTypingDotsUntilItsReplyArrives() async throws {
        let (session, backend) = try await session()
        defer { session.store.stop() }
        #expect(session.store.typingParticipantIDs.isEmpty)

        // Thinking, then text streaming: the dots, whatever the run's text says.
        session.acceptLive(ChiefLive(key: Self.run, text: ""))
        #expect(session.store.typingParticipantIDs == [Self.chief])
        session.acceptLive(ChiefLive(key: Self.run, step: "talk:0", text: "The build"))
        session.acceptLive(ChiefLive(key: Self.run, step: "talk:0", text: "The build finished"))
        #expect(session.store.typingParticipantIDs == [Self.chief])

        // The reply's message replaces them, and they stay away while the run winds down.
        backend.continuation.yield(.message(ConversationMessage(
            id: "reply", seq: 1, clientMessageID: "chief-reply:agent_mux:run-7:0",
            senderID: Self.chief, sentAt: Date(), text: "The build finished."
        ), eventSeq: 1))
        try await waitUntil("the reply") { session.lastMessage?.id == "reply" }
        try await waitUntil("the dots left") { session.store.typingParticipantIDs.isEmpty }
        session.acceptLive(ChiefLive(key: Self.run, step: "talk:0", text: "The build finished."))
        #expect(session.store.typingParticipantIDs.isEmpty)
        session.acceptLive(nil)
        #expect(session.store.typingParticipantIDs.isEmpty)
    }

    @Test func aRunThatGoesOnAfterAMessageShowsTheDotsAgain() async throws {
        let (session, backend) = try await session()
        defer { session.store.stop() }
        session.acceptLive(ChiefLive(key: Self.run, text: ""))
        // A message of Chief's that is not this run's reply (a note mid-run) replaces the dots ...
        backend.continuation.yield(.message(ConversationMessage(
            id: "note", seq: 1, clientMessageID: "note-1", senderID: Self.chief, sentAt: Date(), text: "Looking."
        ), eventSeq: 1))
        try await waitUntil("the note") { session.lastMessage?.id == "note" }
        // ... and they come back, because the run is still going.
        try await waitUntil("the dots again") { session.store.typingParticipantIDs == [Self.chief] }
    }

    /// The dots held for a run are not Chief's own typing signal: the conversations list reads
    /// "typing or a run is live", and with the held dots read as typing a run's end reached it
    /// only when the dots had faded, 0.7 s late (the store keeps dots it is told to drop for a
    /// moment, so a message right behind them replaces them in one update).
    @Test func aRunThatEndsStopsWorkingAtOnceWhileItsDotsFade() async throws {
        let (session, _) = try await session()
        defer { session.store.stop() }
        session.acceptLive(ChiefLive(key: Self.run, step: "talk:0", text: "The build"))
        try await waitUntil("the store's change reached the session") { session.store.typingParticipantIDs == [Self.chief] }
        for _ in 0..<20 { await Task.yield() }
        #expect(!session.isTyping, "held dots are not Chief's typing signal")
        #expect(session.isWorking)

        session.acceptLive(nil)
        #expect(session.store.typingParticipantIDs == [Self.chief], "the dots fade a moment later")
        #expect(!session.isWorking, "the run is over for the list at once")
        for _ in 0..<20 { await Task.yield() }
        #expect(!session.isTyping)
        #expect(!session.isWorking)
        try await waitUntil("the dots left") { session.store.typingParticipantIDs.isEmpty }
        #expect(!session.isTyping)
    }

    @Test func theScreenAddsNothingOverTheTranscriptForARun() async throws {
        let (session, _) = try await session()
        defer { session.store.stop() }
        let conversation = ConversationViewController(store: session.store, options: .chief)
        let container = ChiefConversationContainer(conversation: conversation, session: session)
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        container.view.layoutIfNeeded()
        let children = container.children.count
        let subviews = container.view.subviews.count

        session.acceptLive(ChiefLive(key: Self.run, step: "talk:0", text: "The build finished and every check passed."))
        container.view.setNeedsLayout()
        container.view.layoutIfNeeded()
        // The conversation and the question bar, as before the run: no overlay joins them.
        #expect(container.children.count == children)
        #expect(children == 2)
        #expect(container.view.subviews.count == subviews)
        // The run shows as the transcript's own typing row.
        #expect(session.store.typingParticipantIDs == [Self.chief])
    }
}
#endif
