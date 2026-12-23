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

    /// Turn 80 with its steps `numbers`: a call and a line each, before its answer.
    static func steps(_ numbers: Range<Int>) -> [AgentSessionEvent] {
        let turn = SmoothChatTests.turn(80)
        let work = numbers.flatMap { n -> [AgentSessionEvent] in
            [.update(.toolCall(ACPToolCall(id: "c\(n)", title: "Read bed\(n).txt", kind: .read, status: .completed))),
             .update(.agentMessageChunk(text: "Bed \(n) is read.", messageId: "s\(n)"))]
        }
        return Array(turn.prefix(2)) + work + Array(turn.dropFirst(2))
    }

    /// A long older turn comes without its middle, which its opened fold reads once its loading row is drawn. Metal drew no such
    /// row: the fold looked whole, and the steps never came. They go in under the row, over the lines a reader has below it.
    @Test func anOpenedTurnReadsTheStepsItIsMissingAboveTheReader() async throws {
        let chat = try await chat()
        defer { chat.window.isHidden = true }
        let document = chat.metal.surface.document
        func loadingRow() -> Int? { document.items.firstIndex { $0.title.hasPrefix(MissingStepsRow.words) } }
        func top(_ item: Int) -> Double { document.top(of: document.firstBlock(ofItem: item)) - chat.metal.surface.viewport.offset }

        let first = MissingSteps(after: 1, before: 40), second = MissingSteps(after: 1, before: 20)
        chat.store.apply(.turnRebuilt(turnId: "t80", events: Self.steps(20 ..< 26), missing: first))
        await chat.rest()
        #expect(loadingRow() == nil && chat.source.stepAsks.isEmpty, "a closed fold draws nothing of its work")

        chat.surface.disclosures.set(MacTurnFold.key(turnID: "t80"), true)
        await chat.until { loadingRow() != nil }
        let row = try #require(loadingRow())
        // The row half out at the top, the turn's first steps under it.
        chat.metal.scrollView.contentOffset.y = document.top(of: document.firstBlock(ofItem: row)) + 12
        await chat.until { !chat.source.stepAsks.isEmpty }
        await chat.rest()
        #expect(chat.source.stepAsks == [first], "asked once while it shows")

        // Half of them, then the rest: the line under the row stays where it is.
        let line = document.items[row + 1].id, place = top(row + 1)
        for (events, missing) in [(Self.steps(10 ..< 26), second as MissingSteps?), (Self.steps(0 ..< 26), nil)] {
            let count = document.items.count
            chat.store.apply(.turnRebuilt(turnId: "t80", events: events, missing: missing))
            await chat.until { document.items.count > count }
            await chat.rest()
            let now = try #require(document.items.firstIndex { $0.id == line })
            #expect(abs(top(now) - place) < 0.5, "the line went from \(place) to \(top(now))")
            #expect((loadingRow() != nil) == (missing != nil))
        }
        #expect(chat.source.stepAsks == [first], "the row went up out of sight with the turn's start")
    }

    /// At the very top too, a reader stays on the turn they read as the one before it comes in.
    @Test func aReaderAtTheTopStaysOnTheirTurnAsEarlierOnesComeIn() async throws {
        let chat = try await chat()
        defer { chat.window.isHidden = true }
        let document = chat.metal.surface.document
        chat.metal.scrollView.contentOffset.y = 0
        await chat.until { chat.surface.showJump }
        await chat.rest()
        // The first turn's answer: its prompt gains the space over a turn that is not the first.
        func answer() throws -> Double {
            let at = try #require(document.items.firstIndex { String(decoding: $0.text, as: UTF8.self).hasPrefix("Answer **30**") })
            return document.top(of: document.firstBlock(ofItem: at)) - chat.metal.surface.viewport.offset
        }
        let place = try answer(), count = document.items.count
        chat.store.apply(.earlierPage((0 ..< 30).flatMap { SmoothChatTests.turn($0) }, hasEarlier: false))
        await chat.until { document.items.count > count }
        await chat.rest()
        let now = try answer()
        #expect(abs(now - place) < 0.5, "the answer went from \(place) to \(now)")
    }
}
#endif
