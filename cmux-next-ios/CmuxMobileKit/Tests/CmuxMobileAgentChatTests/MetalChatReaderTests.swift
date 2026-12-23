#if os(iOS) && DEBUG
import CmuxMetalTranscript
import CmuxMobileModel
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// A chat drawn by Metal over the UIKit list, which stays hidden at the newest turn. What the screen did by that list's
/// scroll it did for a reader at the newest turn, wherever they were: a long chat began at the first turn it had opened
/// with, no Jump to bottom showed, a sent prompt stayed out of view, and the chat counted as read.
@MainActor
@Suite(.serialized) struct MetalChatReaderTests {
    @MainActor struct Chat {
        let source: ChatJumpToTopOlderPageTests.Paging
        let store: AgentChatStore
        let surface: AgentChatSurface
        let controller: ChatTranscriptController
        let metal: MetalTranscriptUIView
        let window: UIWindow

        /// A second at rest: what asks for turns on its own has asked by its end.
        func rest() async {
            var frames = 0
            await until { frames += 1; return frames > 60 }
        }

        /// Frames until `done`, for at most about six seconds.
        func until(_ done: () -> Bool) async {
            for _ in 0 ..< 400 where !done() {
                // fixed-wait: one display frame.
                try? await Task.sleep(for: .milliseconds(16))
                controller.view.layoutIfNeeded()
            }
        }

        /// The turn whose text is first in view.
        var topItem: String? {
            let document = metal.surface.document, block = metal.surface.viewport.anchorBlock
            return document.items.indices.last { document.firstBlock(ofItem: $0) <= block }.map { document.items[$0].id }
        }
    }

    /// Turns 30 to 119 of a chat whose first 30 are still on the Mac. It opens with 60 to 119, and the page before them comes:
    /// a chat asks for it as it opens, before it is at its newest turn, whichever view draws it.
    func chat() async throws -> Chat {
        let source = ChatJumpToTopOlderPageTests.Paging()
        let store = AgentChatStore(source: source)
        store.nextFrame = nil
        store.apply(.earlierHistory(true))
        store.apply(.batch((60 ..< 120).flatMap { SmoothChatTests.turn($0) }))
        let surface = AgentChatSurface()
        let controller = ChatTranscriptController(
            placement: .owned, surface: surface, store: store,
            empty: AnyView(EmptyView()), dock: AnyView(Color.clear.frame(height: 96)), jump: nil
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        MetalChatTranscript.$isOnInThisTest.withValue(true) {
            window.rootViewController = controller
            window.makeKeyAndVisible()
            controller.view.layoutIfNeeded()
        }
        let metal = try #require(controller.view.subviews.lazy.compactMap { $0 as? MetalTranscriptUIView }.first)
        let chat = Chat(source: source, store: store, surface: surface, controller: controller, metal: metal, window: window)
        await chat.until { metal.surface.viewport.height > 0 && metal.surface.viewport.isAtBottom && surface.metalAtNewest == true }
        let count = metal.surface.document.items.count
        store.apply(.earlierPage((30 ..< 60).flatMap { SmoothChatTests.turn($0) }, hasEarlier: true))
        await chat.until { metal.surface.document.items.count > count && metal.surface.viewport.isAtBottom }
        try #require(!store.isLoadingEarlier && metal.surface.document.items.count > count)
        let screens = metal.surface.viewport.maxOffset / max(1, metal.surface.viewport.height)
        try #require(screens > AgentChatStore.readAheadScreens + 1, "the chat is \(screens) screens tall")
        return chat
    }

    @Test func aReaderWhoScrollsUpGetsTheEarlierTurnsAndJumpToBottom() async throws {
        let chat = try await chat()
        defer { chat.window.isHidden = true }
        let asked = chat.source.asks
        await chat.rest()
        #expect(chat.source.asks == asked, "asked for earlier turns at the newest one")
        #expect(!chat.surface.showJump)

        chat.metal.scrollView.contentOffset.y = 300
        await chat.until { chat.source.asks > asked && chat.surface.showJump }
        #expect(chat.source.asks == asked + 1)
        #expect(chat.surface.showJump)
        #expect(!chat.surface.atNewest, "a reader who scrolled up reads the newest turn")

        // The page goes in above them, and they stay on their turn.
        let reading = try #require(chat.topItem), count = chat.metal.surface.document.items.count
        chat.store.apply(.earlierPage((0 ..< 30).flatMap { SmoothChatTests.turn($0) }, hasEarlier: false))
        await chat.until { chat.metal.surface.document.items.count > count }
        #expect(chat.metal.surface.document.items.count > count)
        #expect(chat.topItem == reading)

        chat.surface.scrollToBottom()
        await chat.until { chat.metal.surface.viewport.followsBottom && !chat.surface.showJump }
        #expect(chat.metal.surface.viewport.isAtBottom && chat.metal.surface.viewport.followsBottom)
        #expect(!chat.surface.showJump)
        #expect(chat.surface.atNewest)
    }

    @Test func aSentPromptBringsAReaderWhoScrolledUpToIt() async throws {
        let chat = try await chat()
        defer { chat.window.isHidden = true }
        chat.metal.scrollView.contentOffset.y = 300
        await chat.until { !chat.surface.atNewest }
        try #require(!chat.surface.atNewest)
        chat.surface.sentPrompt(ChatSentPrompt(promptID: "p120", text: "Next question", hasAttachments: false, textOrigin: nil, opensTurn: true, at: 0))
        chat.store.apply(.batch(SmoothChatTests.turn(120, finished: false)))
        await chat.until { chat.metal.surface.viewport.followsBottom && chat.metal.surface.viewport.isAtBottom }
        #expect(chat.metal.surface.viewport.followsBottom && chat.metal.surface.viewport.isAtBottom)
        #expect(chat.surface.atNewest)
    }

    /// Jump to top goes to the first turn held and asks the Mac for nothing (Aziz, 2026-12-15).
    @Test func jumpToTopRestsAtTheFirstTurnHeld() async throws {
        let chat = try await chat()
        defer { chat.window.isHidden = true }
        let asked = chat.source.asks
        chat.controller.scrollTranscript(toTop: true, animated: false)
        await chat.until { chat.metal.scrollView.contentOffset.y < 1 && chat.surface.showJump }
        #expect(chat.metal.surface.viewport.offset < 1 && chat.metal.scrollView.contentOffset.y < 1)
        #expect(chat.surface.showJump)
        await chat.rest()
        #expect(chat.source.asks == asked, "the jump asked the Mac for earlier turns")
    }
}
#endif
