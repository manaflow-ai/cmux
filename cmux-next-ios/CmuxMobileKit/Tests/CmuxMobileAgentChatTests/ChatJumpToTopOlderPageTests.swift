#if os(iOS)
import CmuxMobileSupport
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// Jump to top with turns before the first one shown still on the Mac. The jump used to go on
/// through each older page as it landed (2026-12-06), which read and laid out every page of the
/// chat on the way and looked forced (Aziz, 2026-12-08). Now the chat's first page is read on its
/// own (`AgentSessionSource.loadFirstPage`), and the jump shows it in one step: no older page is
/// asked for, the turns the reader left stay held after it, and the turns between are read
/// forward only as the reader scrolls down. A jump to the newest row puts the turns held back.
@MainActor
@Suite(.serialized) struct ChatJumpToTopOlderPageTests {
    final class Paging: AgentSessionSource {
        let summary = AgentSessionSummary(id: "s", name: "S", harness: "codex", agentName: "Codex", cwd: "~", workspaceTitle: "w", macName: "m")
        var asks = 0
        var firstPageAsks = 0
        var forwardAsks = 0
        var left = 0
        var readsFirstPage: Bool { true }
        func loadFirstPage() { firstPageAsks += 1 }
        func loadAfterFirstPage() { forwardAsks += 1 }
        func leaveFirstPage() { left += 1 }
        func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { _ in } }
        func send(_ intent: AgentClientIntent) {}
        func loadEarlierHistory() { asks += 1 }
    }

    @MainActor struct Chat {
        let source: Paging
        let store: AgentChatStore
        let controller: ChatTranscriptController
        let scroll: UIScrollView
        let window: UIWindow

        func frames(_ count: Int = 1) async {
            for _ in 0 ..< count {
                try? await Task.sleep(for: .milliseconds(16))
                controller.view.layoutIfNeeded()
            }
        }

        /// Points between the reader and the top of the content.
        var fromTop: CGFloat { scroll.contentOffset.y + scroll.adjustedContentInset.top }

        /// Frames until the content is at least `height` tall (an older page is in the list).
        func until(taller height: CGFloat) async {
            for _ in 0 ..< 400 where scroll.contentSize.height < height { await frames() }
        }
    }

    /// Turns 60 to 119 of a chat whose first 60 are still on the Mac, many screens tall.
    func chat() async throws -> Chat {
        let source = Paging()
        let store = AgentChatStore(source: source)
        store.nextFrame = nil
        store.apply(.earlierHistory(true))
        store.apply(.batch((60..<120).flatMap { SmoothChatTests.turn($0) }))
        let controller = ChatTranscriptController(
            placement: .owned, surface: AgentChatSurface(), store: store,
            empty: AnyView(EmptyView()), dock: AnyView(Color.clear.frame(height: 96)), jump: nil
        )
        controller.reducesMotion = { false }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        let scroll = try #require(controller.view.subviews.lazy.compactMap { $0 as? ChatTranscriptCollectionView }.first)
        let chat = Chat(source: source, store: store, controller: controller, scroll: scroll, window: window)
        await chat.until(taller: 4000)
        try #require(scroll.contentSize.height >= 4000, "content measured \(scroll.contentSize.height)")
        try? await Task.sleep(for: .seconds(ChatFollowChase.openSeconds + 0.3))
        controller.view.layoutIfNeeded()
        return chat
    }

    /// Frames until `done`.
    func until(_ chat: Chat, _ done: () -> Bool) async {
        for _ in 0 ..< 400 where !done() { await chat.frames() }
    }

    @Test func theJumpShowsTheFirstPageInOneStepAndAsksForNoOlderPage() async throws {
        let chat = try await chat()
        defer { chat.window.isHidden = true }
        // Not read ahead yet: the jump asks for the first page, and for no older page.
        chat.controller.scrollTranscript(toTop: true, animated: false)
        await chat.frames(6)
        #expect(chat.source.firstPageAsks >= 1, "the jump asks for the chat's first page")
        #expect(chat.source.asks == 0, "no older page is asked for on the way")
        #expect(chat.store.turns.first?.id == "t60", "the turns held stay until the first page is here")

        chat.store.apply(.firstPage((0..<8).flatMap { SmoothChatTests.turn($0) }))
        await until(chat) { chat.store.onFirstPage && chat.fromTop < 2 && chat.scroll.contentSize.height > 200 }
        await chat.frames(6)
        #expect(chat.store.onFirstPage)
        #expect(chat.store.turns.first?.id == "t0", "the window starts at the chat's first turn")
        #expect(!chat.store.hasEarlierHistory, "nothing is before the chat's first turn")
        #expect(chat.fromTop < 2, "the reader is \(chat.fromTop) pt below the top")
        #expect(chat.source.asks == 0, "no older page was read to get there")
        #expect(chat.store.turnsSeen == 68, "the 60 turns the reader left are held after the first page")

        // The turns between are read forward, and meet the ones held: the chat is whole here.
        chat.store.loadNewer()
        #expect(chat.source.forwardAsks >= 1)
        chat.store.apply(.forwardPage((8..<60).flatMap { SmoothChatTests.turn($0) }, done: true, failed: false))
        #expect(!chat.store.onFirstPage)
        #expect(!chat.store.hasEarlierHistory)
        #expect(chat.store.turnsSeen == 120)
        #expect(chat.store.shownTurns.first?.id == "t0")
        #expect(chat.store.shownTurns.last?.id == "t59", "the turns read forward end where the ones held start")
    }

    /// The jump to the newest row leaves the first page: the turns held are the chat again, an
    /// older page goes in above the reader as before, and the first page is still kept, so the
    /// next jump to the top shows it at once.
    @Test func aJumpToTheNewestRowLeavesTheFirstPageAndTheNextJumpHasIt() async throws {
        let chat = try await chat()
        defer { chat.window.isHidden = true }
        chat.store.apply(.firstPage((0..<8).flatMap { SmoothChatTests.turn($0) }))
        chat.controller.scrollTranscript(toTop: true, animated: false)
        await until(chat) { chat.store.onFirstPage && chat.fromTop < 2 }
        try #require(chat.store.onFirstPage)
        chat.controller.scrollTranscript(toTop: false, animated: false)
        await until(chat) { !chat.store.onFirstPage && chat.store.turns.first?.id != "t0" && chat.fromTop > 1500 }
        await chat.frames(30)
        #expect(!chat.store.onFirstPage)
        #expect(chat.source.left >= 1)
        #expect(chat.store.hasEarlierHistory, "older history is on the Mac again")
        #expect(chat.store.turnsSeen == 60, "the first page's turns left the window: \(chat.store.turnsSeen)")
        #expect(chat.fromTop > 1500, "the reader is on the newest rows, \(chat.fromTop) pt below the top")

        chat.controller.scrollTranscript(toTop: true, animated: false)
        await until(chat) { chat.store.onFirstPage && chat.fromTop < 2 }
        #expect(chat.store.onFirstPage, "the first page was kept")
        #expect(chat.store.turns.first?.id == "t0")
        #expect(chat.source.asks == 0)
    }
}
#endif
