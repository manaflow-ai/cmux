#if os(iOS)
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// A relaunched chat lays out its empty state first, and the phone's kept turns arrive a moment
/// later (the order seen over the real link). The reading place kept from the last run waits
/// for those rows: spent on the empty pass, it left the chat on its newest turn.
@MainActor
@Suite(.serialized) struct ChatReadingPlaceRestoreTests {
    /// The 60 turns measure about 6,000 pt (5,981 on a loaded host): this much is well past a
    /// screen above the place read at y 2,000, the only thing the test needs.
    static let tall: CGFloat = 4000

    struct Hosted {
        let controller: ChatTranscriptController
        let scroll: UIScrollView
        let window: UIWindow
        var bottomY: CGFloat { scroll.contentSize.height + scroll.contentInset.bottom - scroll.bounds.height }
    }

    func host(_ store: AgentChatStore, surface: AgentChatSurface, empty: Bool) throws -> Hosted {
        let controller = ChatTranscriptController(
            placement: .owned, surface: surface, store: store,
            empty: AnyView(EmptyView()), dock: AnyView(Color.clear.frame(height: 96)), jump: nil
        )
        controller.isEmpty = empty
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        let scroll = try #require(controller.view.subviews.lazy.compactMap { $0 as? ChatTranscriptCollectionView }.first)
        return Hosted(controller: controller, scroll: scroll, window: window)
    }

    /// Runs frames until `done`: the list rebuilds after a store change in a main-actor task, and
    /// lays out and measures its rows over later frames, so the test yields (as
    /// `ListWorkCountersTests.frame` does) instead of only spinning the run loop. It waits up to
    /// 20 s of wall clock: a loaded test host measures the rows more slowly (seen at load 900).
    /// Then it waits for the content height to hold for 10 frames, so a read-back sees the
    /// rows as measured, not as estimated.
    func settle(_ hosted: Hosted, until done: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(20)
        while !done(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(16))
            hosted.controller.view.layoutIfNeeded()
        }
        var height = hosted.scroll.contentSize.height
        var still = 0
        while still < 10, ContinuousClock.now < deadline {
            await frames(hosted, 1)
            still = hosted.scroll.contentSize.height == height ? still + 1 : 0
            height = hosted.scroll.contentSize.height
        }
        await frames(hosted, 3)
    }

    /// Runs `count` frames: the list settles with nothing to wait for.
    func frames(_ hosted: Hosted, _ count: Int) async {
        for _ in 0 ..< count {
            try? await Task.sleep(for: .milliseconds(16))
            hosted.controller.view.layoutIfNeeded()
        }
    }

    func store(_ events: [AgentSessionEvent]) -> AgentChatStore {
        let store = AgentChatStore(source: SmoothChatTests.Silent())
        store.nextFrame = nil
        if !events.isEmpty { store.apply(.batch(events)) }
        return store
    }

    @Test func theKeptPlaceWaitsForTheKeptTurns() async throws {
        let turns = (0..<60).flatMap { SmoothChatTests.turn($0) }

        // The last run: a reader rests part way up, and that place is kept.
        let readSurface = AgentChatSurface()
        var kept: ChatReadingAnchor?
        readSurface.onReadingAnchor = { kept = $0 }
        let read = try host(store(turns), surface: readSurface, empty: false)
        defer { read.window.isHidden = true }
        await settle(read) { read.scroll.contentSize.height >= Self.tall }
        try #require(read.scroll.contentSize.height >= Self.tall, "content measured \(read.scroll.contentSize.height)")
        read.controller.scrollTranscript(toContentY: 2000, animated: false)
        await frames(read, 300)
        read.controller.scrollViewDidEndDecelerating(read.scroll)
        let anchor = try #require(kept, "a place part way up is kept")

        // The relaunch: the chat lays out with no turns, then the phone's copy of them arrives.
        let chat = store([])
        let surface = AgentChatSurface()
        surface.restoreAnchor = anchor
        let relaunched = try host(chat, surface: surface, empty: true)
        defer { relaunched.window.isHidden = true }
        await frames(relaunched, 300)
        #expect(surface.restoreAnchor == anchor, "the empty pass leaves the place for the turns")
        chat.apply(.batch(turns))
        relaunched.controller.isEmpty = false
        await settle(relaunched) { surface.restoreAnchor == nil && relaunched.scroll.contentSize.height >= Self.tall }
        #expect(surface.restoreAnchor == nil, "the place is used once")
        #expect(!surface.following)
        #expect(relaunched.bottomY - relaunched.scroll.contentOffset.y > 874, "not on the newest turn")

        // Read back: the same row is at the top.
        var reopened: ChatReadingAnchor?
        surface.onReadingAnchor = { reopened = $0 }
        relaunched.controller.scrollViewDidEndDecelerating(relaunched.scroll)
        let place = try #require(reopened, "the reopened chat is part way up")
        #expect(place.row == anchor.row, "opens on the row it was read at: \(place.row), kept \(anchor.row)")
        #expect(abs(place.offset - anchor.offset) < 40, "near the same offset: \(place.offset), kept \(anchor.offset)")
    }

    /// No kept place: the chat still opens on its newest turn once its turns arrive.
    @Test func withoutAKeptPlaceTheChatOpensOnTheNewestTurn() async throws {
        let chat = store([])
        let surface = AgentChatSurface()
        let hosted = try host(chat, surface: surface, empty: true)
        defer { hosted.window.isHidden = true }
        await frames(hosted, 300)
        chat.apply(.batch((0..<60).flatMap { SmoothChatTests.turn($0) }))
        hosted.controller.isEmpty = false
        await settle(hosted) { hosted.scroll.contentSize.height >= Self.tall }
        #expect(surface.following)
        #expect(abs(hosted.bottomY - hosted.scroll.contentOffset.y) < 2, "on the newest turn")
    }
}
#endif
