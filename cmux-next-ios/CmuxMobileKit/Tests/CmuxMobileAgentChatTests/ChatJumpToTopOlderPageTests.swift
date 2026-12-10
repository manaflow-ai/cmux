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
        let scroll: ChatTranscriptCollectionView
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

        var following: Bool { controller.surface.following }

        /// Points between the reader and the newest row (what the list draws now).
        var fromBottom: CGFloat {
            scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom - scroll.contentOffset.y
        }

        /// A finger goes down on the transcript, as the scroll view reports one (the bench's own hook).
        func fingerDown() {
            scroll.benchDecelerating = false
            scroll.benchTracking = true
            scroll.delegate?.scrollViewWillBeginDragging?(scroll)
        }

        /// The finger lifts; `decelerating`: the page goes on gliding.
        func fingerUp(decelerating: Bool = false) {
            scroll.benchTracking = false
            scroll.benchDecelerating = decelerating
            scroll.delegate?.scrollViewDidEndDragging?(scroll, willDecelerate: decelerating)
        }

        /// The glide ends.
        func glideEnds() {
            guard scroll.benchDecelerating else { return }
            scroll.benchDecelerating = false
            scroll.delegate?.scrollViewDidEndDecelerating?(scroll)
        }

        /// The reader's own scroll moves the offset by `points` (positive: toward newer rows), a frame at a time.
        func drag(by points: CGFloat, steps: Int = 6) async {
            for _ in 0 ..< steps {
                scroll.contentOffset.y += points / CGFloat(steps)
                await frames()
            }
        }

        /// A running turn after the 60 shown starts streaming.
        func startStreaming() async {
            store.apply(.batch(SmoothChatTests.turn(120, finished: false)))
            await frames(60)
        }

        /// One short paragraph of the streaming answer.
        func stream(_ line: Int) {
            store.receive(.update(.agentMessageChunk(text: "Streamed line \(line).\n\n", messageId: "m120")))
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

    // MARK: The reader's page: a reader waiting for the older page stays where they are

    /// TestFlight 20261209140028.1 (Aziz, 2026-12-09): "when I scroll up to wait for a new page, it
    /// scrolls back to the very bottom of the chat after loading the new page, very suddenly". The
    /// list puts the older page above the reader and moves the offset by its height inside its own
    /// update, before the controller has the new content height. In a chat whose page is about as tall
    /// as all it has loaded, the new offset read as "within 80 pt of the newest row" against the old
    /// height, the chat took up following, and its next pass put the reader on the newest row.
    @Test func aReaderWaitingAtTheTopStaysThereWhenAPageAsTallAsTheLoadedChatLands() async throws {
        let chat = try await chat()
        defer { chat.window.isHidden = true }
        // A finger drags to the top of what is loaded and lifts: the reader rests there, not following.
        chat.fingerDown()
        await chat.drag(by: -(chat.scroll.contentOffset.y + chat.scroll.adjustedContentInset.top), steps: 8)
        chat.fingerUp()
        await chat.frames(20)
        try #require(chat.fromTop < 2, "the reader is \(chat.fromTop) pt from the top")
        try #require(!chat.following)
        let height = chat.scroll.contentSize.height
        // Sixty turns before the sixty loaded: a page as tall as everything loaded.
        chat.store.apply(.earlierPage((0..<60).flatMap { SmoothChatTests.turn($0) }, hasEarlier: false))
        await chat.until(taller: height * 1.8)
        await chat.frames(40)
        try #require(chat.scroll.contentSize.height >= height * 1.8, "the page went in: \(height) -> \(chat.scroll.contentSize.height)")
        #expect(!chat.following, "the chat took up following while the reader waits at the top")
        #expect(chat.fromBottom > 1500, "the reader was put \(chat.fromBottom) pt from the newest row")
    }

    /// The same wait, pulled past the top with the page still gliding (the rubber band).
    @Test func aReaderPulledPastTheTopStaysThereWhenAPageAsTallAsTheLoadedChatLands() async throws {
        let chat = try await chat()
        defer { chat.window.isHidden = true }
        chat.fingerDown()
        await chat.drag(by: -(chat.scroll.contentOffset.y + chat.scroll.adjustedContentInset.top + 40), steps: 8)
        chat.fingerUp(decelerating: true)
        await chat.frames(10)
        try #require(!chat.following)
        let height = chat.scroll.contentSize.height
        chat.store.apply(.earlierPage((0..<60).flatMap { SmoothChatTests.turn($0) }, hasEarlier: false))
        await chat.until(taller: height * 1.8)
        await chat.frames(40)
        try #require(chat.scroll.contentSize.height >= height * 1.8)
        #expect(!chat.following, "the chat took up following while the reader is pulled past the top")
        #expect(chat.fromBottom > 1500, "the reader was put \(chat.fromBottom) pt from the newest row")
    }

    // MARK: Following still works where the distance is read

    /// A finger nudging on the newest row while a turn streams: each nudge reads whether the reader
    /// is within 80 pt of the newest row, as it is drawn then.
    @Test func aFingerOnTheNewestRowFollowsWhileTheStreamedLineIsWithin80PointsAndNotBeyond() async throws {
        let chat = try await chat()
        defer { chat.window.isHidden = true }
        await chat.startStreaming()
        try #require(chat.following)
        try #require(abs(chat.fromBottom) < 2, "the reader is \(chat.fromBottom) pt from the newest row")
        chat.fingerDown()
        var checked = (within: 0, beyond: 0)
        for line in 0..<14 {
            chat.stream(line)
            await chat.frames(2)
            chat.scroll.contentOffset.y += 1
            await chat.frames()
            let distance = chat.fromBottom
            guard abs(distance - 80) > 12 else { continue }
            #expect(chat.following == (distance < 80), "\(distance) pt from the newest row, following \(chat.following)")
            if distance < 80 { checked.within += 1 } else { checked.beyond += 1 }
        }
        chat.fingerUp()
        #expect(checked.within >= 1 && checked.beyond >= 1, "the nudges covered both sides of 80 pt: \(checked)")
    }

    /// A reader who scrolled up and drags back down to the streaming newest row, the finger still on
    /// it: within 80 pt of the row as it is drawn now, the chat follows again, and the follow then
    /// carries them with the answer.
    @Test func aReaderDraggingBackDownToTheStreamingNewestRowFollowsAgain() async throws {
        let chat = try await chat()
        defer { chat.window.isHidden = true }
        await chat.startStreaming()
        chat.fingerDown()
        await chat.drag(by: -2500)
        chat.fingerUp()
        await chat.frames(10)
        try #require(!chat.following)
        try #require(chat.fromBottom > 2000)
        chat.fingerDown()
        var line = 0
        for _ in 0..<60 where chat.fromBottom > 100 {
            chat.stream(line); line += 1
            chat.scroll.contentOffset.y += min(200, chat.fromBottom - 40)
            await chat.frames()
        }
        try #require(chat.fromBottom < 80, "the reader is \(chat.fromBottom) pt from the newest row")
        #expect(chat.following, "within 80 pt of the newest row with a finger down: following")
        chat.fingerUp()
        for i in 0..<5 { chat.stream(line + i); await chat.frames(4) }
        await chat.frames(60)
        #expect(chat.following)
        #expect(abs(chat.fromBottom) < 2, "the follow carries the reader with the answer: \(chat.fromBottom) pt from the newest row")
    }

    /// The same, arriving as a fling (the glide, no finger).
    @Test func aFlingArrivingAtTheStreamingNewestRowFollowsAgain() async throws {
        let chat = try await chat()
        defer { chat.window.isHidden = true }
        await chat.startStreaming()
        chat.fingerDown()
        await chat.drag(by: -2500)
        chat.fingerUp()
        await chat.frames(10)
        try #require(!chat.following)
        chat.fingerDown()
        chat.fingerUp(decelerating: true)
        var line = 0
        for _ in 0..<60 where chat.fromBottom > 100 {
            chat.stream(line); line += 1
            chat.scroll.contentOffset.y += min(300, chat.fromBottom - 40)
            await chat.frames()
        }
        try #require(chat.fromBottom < 80, "the glide is \(chat.fromBottom) pt from the newest row")
        #expect(chat.following, "gliding to within 80 pt of the newest row: following")
        chat.glideEnds()
        for i in 0..<5 { chat.stream(line + i); await chat.frames(4) }
        await chat.frames(60)
        #expect(chat.following)
        #expect(abs(chat.fromBottom) < 2, "the follow carries the reader with the answer: \(chat.fromBottom) pt from the newest row")
    }

    /// Sending: a reader on the newest row stays on it as the turn comes in, and a reader scrolled up is
    /// brought to it (Jump to bottom's motion).
    @Test func sendingLandsAtTheBottomFromTheNewestRowAndFromScrolledUp() async throws {
        let chat = try await chat()
        defer { chat.window.isHidden = true }
        // On the newest row.
        chat.store.apply(.batch(SmoothChatTests.turn(120, finished: false)))
        chat.controller.surface.sentPrompt()
        await chat.frames(60)
        #expect(chat.following)
        #expect(abs(chat.fromBottom) < 2, "from the newest row the new turn is \(chat.fromBottom) pt away")
        // Scrolled up a long way, then a prompt is sent.
        chat.fingerDown()
        await chat.drag(by: -3000)
        chat.fingerUp()
        await chat.frames(10)
        try #require(!chat.following)
        try #require(chat.fromBottom > 2500)
        chat.store.apply(.batch(SmoothChatTests.turn(121, finished: false)))
        chat.controller.surface.sentPrompt()
        await chat.frames(120)
        #expect(chat.following)
        #expect(abs(chat.fromBottom) < 2, "from scrolled up the new turn is \(chat.fromBottom) pt away")
    }

    /// Jump to bottom lands, from the middle, and from the top with an older page in flight.
    @Test func jumpToBottomLandsFromTheMiddleAndFromTheTopWithAPageInFlight() async throws {
        let chat = try await chat()
        defer { chat.window.isHidden = true }
        chat.fingerDown()
        await chat.drag(by: -2800)
        chat.fingerUp()
        await chat.frames(10)
        try #require(chat.fromBottom > 2500)
        chat.controller.scrollTranscript(toTop: false, animated: true)
        await chat.frames(120)
        #expect(chat.following)
        #expect(abs(chat.fromBottom) < 2, "from the middle: \(chat.fromBottom) pt from the newest row")
        // From the top of what is loaded, the page before it landing while the jump runs.
        chat.fingerDown()
        await chat.drag(by: -(chat.scroll.contentOffset.y + chat.scroll.adjustedContentInset.top), steps: 8)
        chat.fingerUp()
        await chat.frames(10)
        try #require(!chat.following)
        chat.controller.scrollTranscript(toTop: false, animated: true)
        chat.store.apply(.earlierPage((0..<60).flatMap { SmoothChatTests.turn($0) }, hasEarlier: false))
        await chat.frames(160)
        #expect(chat.following)
        #expect(abs(chat.fromBottom) < 2, "from the top: \(chat.fromBottom) pt from the newest row")
    }

    /// The list's width changes while the reader scrolls (a rotation, a fold): the read of the distance
    /// prepares the layout at the new width, and it takes nobody to the newest row nor leaves it.
    @Test func aWidthChangeWhileScrollingKeepsTheReaderWhereTheyAre() async throws {
        let chat = try await chat()
        defer { chat.window.isHidden = true }
        // A reader in the middle, finger down, the width changes under their scroll.
        chat.fingerDown()
        await chat.drag(by: -2000)
        let before = chat.fromBottom
        chat.window.frame = CGRect(x: 0, y: 0, width: 874, height: 402)
        chat.controller.view.layoutIfNeeded()
        await chat.drag(by: -400, steps: 8)
        chat.fingerUp()
        await chat.frames(20)
        #expect(!chat.following, "scrolled up (\(before) pt from the newest row) and now following in landscape")
        #expect(chat.fromBottom > 300, "the reader is \(chat.fromBottom) pt from the newest row after the rotation")
        chat.window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        chat.controller.view.layoutIfNeeded()
        await chat.frames(20)
        #expect(!chat.following, "following again after the rotation back")
        #expect(chat.fromBottom > 300, "the reader is \(chat.fromBottom) pt from the newest row after the rotation back")
        // The reader on the newest row stays on it through the same change, and follows the answer after it.
        chat.controller.scrollTranscript(toTop: false, animated: false)
        await chat.frames(20)
        try #require(chat.following)
        chat.window.frame = CGRect(x: 0, y: 0, width: 874, height: 402)
        chat.controller.view.layoutIfNeeded()
        await chat.frames(30)
        #expect(chat.following)
        #expect(abs(chat.fromBottom) < 2, "on the newest row: \(chat.fromBottom) pt away in landscape")
        chat.store.apply(.batch(SmoothChatTests.turn(120, finished: false)))
        await chat.frames(60)
        #expect(chat.following)
        #expect(abs(chat.fromBottom) < 2, "on the newest row with a new turn: \(chat.fromBottom) pt away")
    }
}
#endif
