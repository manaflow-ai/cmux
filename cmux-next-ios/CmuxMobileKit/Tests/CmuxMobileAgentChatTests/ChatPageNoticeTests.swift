#if os(iOS)
import CmuxMobileDesign
import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// Aziz, 2026-12-04: "no reconnecting or mini-notifications should appear here in the composer
/// bar, move everything to the top overlaying toast". The chat's failed send and its connection
/// line are its top toast's notice (``AgentChatStore/pageNotice``), not rows of its bottom stack.
@MainActor
@Suite struct ChatPageNoticeTests {
    private func makeStore(delay: Duration = .zero) -> AgentChatStore {
        let store = AgentChatStore(source: PromptResendTests.Recorder(), quietStatus: QuietStatusGate(delay: delay))
        store.apply(.userMessage(text: "Read this", promptId: "p", turnId: "t", attachments: [], at: Date()))
        store.apply(.turnResult(turnId: "t", status: .completed, errorText: nil, at: Date()))
        return store
    }

    @Test func aLiveChatSaysNothing() {
        #expect(makeStore().pageNotice == nil)
    }

    @Test func theConnectionLineIsTheToastAndGoesWhenBack() async throws {
        let store = makeStore(delay: .milliseconds(20))
        store.apply(.status(.disconnected))
        for _ in 0..<200 where store.pageNotice == nil { try await Task.sleep(for: .milliseconds(5)) }
        let notice = try #require(store.pageNotice)
        #expect(notice.state.text == "Connecting to m…")
        #expect(notice.state.showsSpinner)
        #expect(notice.state.elementID == "agentChat.connectionLine")
        store.apply(.status(.idle))
        #expect(store.pageNotice == nil)
    }

    /// A refused send says so at once (the person is waiting on it); a dismissal clears it.
    @Test func aRefusedSendShowsAtOnceAndADismissalClearsIt() throws {
        let store = makeStore(delay: QuietStatusGate.threshold)
        store.apply(.status(.disconnected))
        #expect(store.pageNotice == nil, "the connection's line waits for the quiet bound")
        store.clientError = "Couldn't reach Demo Mac. Your message is still in the composer."
        let notice = try #require(store.pageNotice)
        #expect(notice.state.text == "Couldn't reach Demo Mac. Your message is still in the composer.")
        #expect(notice.state.elementID == "agentChat.clientError")
        notice.dismiss?()
        #expect(store.clientError == nil)
        #expect(store.pageNotice == nil)
    }
}
#endif
