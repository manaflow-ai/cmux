#if os(iOS)
import CmuxMobileSupport
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// Jump to top with turns before the first one shown still on the Mac. The jump landed on the
/// first row loaded; the older page then went in above it, held in place, so the reader who asked
/// for the top was left a page short of it, once per page (2026-12-06, the hitch loop's open
/// items). The jump now goes on: each older page that lands puts the reader on its first row and
/// the page before it is asked for, until the chat's first turn is shown. A jump to the newest
/// row ends it.
@MainActor
@Suite(.serialized) struct ChatJumpToTopOlderPageTests {
    final class Paging: AgentSessionSource {
        let summary = AgentSessionSummary(id: "s", name: "S", harness: "codex", agentName: "Codex", cwd: "~", workspaceTitle: "w", macName: "m")
        var asks = 0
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

    @Test func theJumpGoesOnThroughEachOlderPageToTheChatsFirstTurn() async throws {
        let chat = try await chat()
        defer { chat.window.isHidden = true }
        chat.controller.scrollTranscript(toTop: true, animated: false)
        await chat.frames(6)
        #expect(chat.fromTop < 2, "the jump lands on the first row loaded: \(chat.fromTop) pt from the top")
        #expect(chat.source.asks >= 1, "the jump asks for the page before the first turn shown")

        // The page before it lands: the reader is put on its first row, and the next is asked for.
        var asked = chat.source.asks
        var height = chat.scroll.contentSize.height
        chat.store.apply(.earlierPage((30..<60).flatMap { SmoothChatTests.turn($0) }, hasEarlier: true))
        await chat.until(taller: height + 1500)
        await chat.frames(6)
        try #require(chat.scroll.contentSize.height >= height + 1500, "the older page went in: \(height) -> \(chat.scroll.contentSize.height)")
        #expect(chat.store.turns.first?.id == "t30")
        #expect(chat.fromTop < 2, "after the older page the reader is \(chat.fromTop) pt below the top")
        #expect(chat.source.asks > asked, "the page before that one is asked for")

        // The chat's first page lands: the reader is on the chat's first turn, and nothing more is asked.
        asked = chat.source.asks
        height = chat.scroll.contentSize.height
        chat.store.apply(.earlierPage((0..<30).flatMap { SmoothChatTests.turn($0) }, hasEarlier: false))
        await chat.until(taller: height + 1500)
        await chat.frames(6)
        try #require(chat.scroll.contentSize.height >= height + 1500, "the first page went in: \(height) -> \(chat.scroll.contentSize.height)")
        #expect(chat.store.turns.first?.id == "t0")
        #expect(chat.fromTop < 2, "on the chat's first turn the reader is \(chat.fromTop) pt below the top")
        #expect(chat.source.asks == asked, "nothing is before the chat's first turn")
    }

    /// The jump to the newest row ends it: an older page that lands later goes in above the
    /// reader, who stays on the rows being read (the list's hold), not at the top.
    @Test func aJumpToTheNewestRowEndsIt() async throws {
        let chat = try await chat()
        defer { chat.window.isHidden = true }
        chat.controller.scrollTranscript(toTop: true, animated: false)
        await chat.frames(6)
        chat.controller.scrollTranscript(toTop: false, animated: false)
        await chat.frames(30)
        let height = chat.scroll.contentSize.height
        chat.store.apply(.earlierPage((30..<60).flatMap { SmoothChatTests.turn($0) }, hasEarlier: true))
        await chat.until(taller: height + 1500)
        await chat.frames(6)
        try #require(chat.scroll.contentSize.height >= height + 1500)
        #expect(chat.fromTop > 1500, "the reader stayed \(chat.fromTop) pt below the top, on the rows being read")
    }
}
#endif
