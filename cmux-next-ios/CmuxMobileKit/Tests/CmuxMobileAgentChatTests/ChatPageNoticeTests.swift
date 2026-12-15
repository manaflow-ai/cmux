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
    @MainActor final class Flag { var on = false }

    private func makeStore(delay: Duration = .zero, linkGrace: Duration? = nil) -> AgentChatStore {
        let store = AgentChatStore(source: PromptResendTests.Recorder(), quietStatus: QuietStatusGate(delay: delay),
                                   linkGrace: QuietStatusGate(delay: linkGrace ?? delay))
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

    /// Aziz, 2026-12-04: the toast shows "only after a grace period of about 3–4 s, so short blips
    /// show nothing". A chat with Retry waits the link's grace (``LinkNoticeGrace/delay``), as the
    /// Workspaces toast and a terminal's line do, not the 10 s quiet bound it waited before.
    @Test func theConnectionLineWaitsTheLinksGrace() {
        let store = AgentChatStore(source: PromptResendTests.Recorder())
        #expect(store.linkGrace.delay == LinkNoticeGrace.delay)
        #expect(store.quietStatus.delay == QuietStatusGate.threshold, "with nothing to tap: the shared bound")
        #expect(LinkNoticeGrace.delay >= .seconds(3) && LinkNoticeGrace.delay <= .seconds(4), "about 3-4 s")
    }

    /// The connection line carries Retry (the chat's Mac redials) and then waits the link's grace;
    /// with nothing to tap (a cloud chat) it waits the shared bound (docs/handbook/
    /// connection-state-with-no-action-or-bound.md in cmuxterm-hq). "Updating…" has no button.
    @Test func retryGivesTheLineTheLinksGrace() throws {
        let store = makeStore(delay: QuietStatusGate.threshold, linkGrace: .zero)
        store.apply(.status(.disconnected))
        #expect(store.pageNotice == nil, "no Retry: the shared bound")
        let retried = Flag()
        store.reconnect = { retried.on = true }
        let notice = try #require(store.pageNotice)
        #expect(notice.state.text == "Connecting to m…")
        #expect(notice.state.actionID == "agentChat.retry")
        #expect(notice.state.offersRetry && notice.state.actionTitle == nil, "the button reads Retry")
        notice.action?()
        #expect(retried.on)

        let catchingUp = makeStore()
        catchingUp.reconnect = {}
        catchingUp.apply(.historyLoading(true))
        let updating = try #require(catchingUp.pageNotice)
        #expect(updating.state.text == "Updating…")
        #expect(updating.state.actionID == nil, "a catch-up has nothing to tap")
    }

    /// A read of the chat that fails says so, and the line goes when the source takes it back (a
    /// read caught up, or the link dropped): it never outlives the failure. A refused send said
    /// meanwhile is not taken back with it.
    @Test func aFailingReadIsSaidUntilTheSourceTakesItBack() throws {
        let store = makeStore()
        store.apply(.loadFailed("Couldn't connect to Demo Mac"))
        let notice = try #require(store.pageNotice)
        #expect(notice.state.text == "Couldn't connect to Demo Mac")
        #expect(notice.state.elementID == "agentChat.loadFailure")
        #expect(store.clientError == nil, "a failing read is not a refused send")
        store.apply(.loadFailed(nil))
        #expect(store.pageNotice == nil, "caught up: nothing is said")

        store.apply(.loadFailed("Couldn't connect to Demo Mac"))
        store.clientError = "Couldn't reach Demo Mac. Your message is still in the composer."
        store.apply(.loadFailed(nil))
        #expect(store.pageNotice?.state.text == "Couldn't reach Demo Mac. Your message is still in the composer.")

        store.clientError = nil
        store.apply(.loadFailed("Couldn't connect to Demo Mac"))
        store.pageNotice?.dismiss?()
        #expect(store.pageNotice == nil, "a dismissal hides this failure")
    }

    /// A refused send says so at once (the person is waiting on it); a dismissal clears it.
    @Test func aRefusedSendShowsAtOnceAndADismissalClearsIt() throws {
        let store = makeStore(delay: QuietStatusGate.threshold)
        store.apply(.status(.disconnected))
        #expect(store.pageNotice == nil, "the connection's line waits for its bound")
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
