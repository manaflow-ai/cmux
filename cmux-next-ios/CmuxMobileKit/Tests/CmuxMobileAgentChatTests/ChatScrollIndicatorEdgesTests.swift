#if os(iOS)
import CmuxMobileSupport
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// T28 (Aziz, 2026-12-04): "Scrollbar (aka scroll thumb) doesn't go all the way to the bottom of
/// composer area". The agent chat's indicator stopped `contentGap` (8 pt) above the stack, the
/// room the content keeps above it, and UIKit could add the safe area on top. It runs from the
/// header's bottom edge to the stack's top edge (`ScrollIndicatorEdges`), and follows the stack in
/// the same pass as the content when the stack grows.
@MainActor
@Suite(.serialized) struct ChatScrollIndicatorEdgesTests {
    struct Chat {
        let controller: ChatTranscriptController
        let surface: AgentChatSurface
        let scroll: UIScrollView
        let window: UIWindow
    }

    /// A pushed chat (owned stack) on its newest turn, taller than the screen.
    func chat() throws -> Chat {
        let store = AgentChatStore(source: SmoothChatTests.Silent())
        store.nextFrame = nil
        store.apply(.batch((0..<30).flatMap { SmoothChatTests.turn($0) }))
        let surface = AgentChatSurface()
        let controller = ChatTranscriptController(
            placement: .owned, surface: surface, store: store,
            empty: AnyView(EmptyView()), dock: AnyView(Color.clear.frame(height: 96)), jump: nil
        )
        controller.reducesMotion = { true }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        let scroll = try #require(controller.view.subviews.lazy.compactMap { $0 as? ChatTranscriptCollectionView }.first)
        for _ in 0 ..< 100 where scroll.contentSize.height < 2000 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            controller.view.layoutIfNeeded()
        }
        try #require(scroll.contentSize.height >= 2000, "content measured \(scroll.contentSize.height)")
        try #require(surface.stackHeightFrame != nil, "the transcript takes the stack's drawn height")
        surface.stackHeightFrame?(120)
        controller.view.layoutIfNeeded()
        CATransaction.flush()
        return Chat(controller: controller, surface: surface, scroll: scroll, window: window)
    }

    /// The indicator's track ends, in the window.
    func track(_ chat: Chat) -> (top: CGFloat, bottom: CGFloat) {
        let frame = chat.scroll.convert(chat.scroll.bounds, to: chat.window)
        let insets = chat.scroll.verticalScrollIndicatorInsets
        return (frame.minY + insets.top, frame.maxY - insets.bottom)
    }

    @Test func theTrackRunsFromTheHeaderToTheStacksTop() throws {
        let chat = try chat()
        defer { chat.window.isHidden = true }
        let edges = try #require(chat.controller.indicatorEdges(in: chat.window))
        let track = track(chat)
        #expect(!chat.scroll.automaticallyAdjustsScrollIndicatorInsets, "UIKit adds no safe area to the track")
        #expect(abs(track.bottom - edges.composerTop) < 0.5,
                "the track ends at the stack's top edge (\(edges.composerTop)), not at \(track.bottom)")
        #expect(abs(track.top - edges.chromeBottom) < 0.5,
                "the track starts at the header's bottom edge (\(edges.chromeBottom)), not at \(track.top)")
        // The content keeps its gap above the stack: only the indicator reaches the stack.
        #expect(chat.scroll.contentInset.bottom - chat.scroll.verticalScrollIndicatorInsets.bottom >= ChatTranscriptController.contentGap - 0.5,
                "the content's inset keeps its gap (\(chat.scroll.contentInset.bottom) against the indicator's \(chat.scroll.verticalScrollIndicatorInsets.bottom))")
    }

    @Test func theTrackFollowsTheStackInTheSamePass() throws {
        let chat = try chat()
        defer { chat.window.isHidden = true }
        // The composer grows by three lines: the stack's height comes in a frame at a time.
        chat.surface.stackHeightFrame?(186)
        let edges = try #require(chat.controller.indicatorEdges(in: chat.window))
        CATransaction.flush()
        let drawn = try #require(chat.controller.indicatorEdges(in: chat.window))
        #expect(abs(track(chat).bottom - drawn.composerTop) < 0.5,
                "the track ends at the grown stack's top edge (\(drawn.composerTop); before its commit \(edges.composerTop)), not at \(track(chat).bottom)")
        chat.surface.stackHeightFrame?(120)
        CATransaction.flush()
        let back = try #require(chat.controller.indicatorEdges(in: chat.window))
        #expect(abs(track(chat).bottom - back.composerTop) < 0.5, "and back at one line (\(back.composerTop) against \(track(chat).bottom))")
    }
}

/// `ScrollIndicatorEdges` and its meter.
struct ScrollIndicatorEdgesMathTests {
    @Test func theInsetsAreTheDistancesToTheEdges() {
        let insets = ScrollIndicatorEdges.insets(scrollMinY: 0, scrollMaxY: 874, chromeBottom: 106, composerTop: 790)
        #expect(insets.top == 106)
        #expect(insets.bottom == 84)
        // Chrome above the scroll view or a composer below it adds nothing.
        let outside = ScrollIndicatorEdges.insets(scrollMinY: 120, scrollMaxY: 700, chromeBottom: 100, composerTop: 720)
        #expect(outside.top == 0)
        #expect(outside.bottom == 0)
    }

    @Test func theMeterJudgesFramesAtEachEndOnly() {
        var meter = ScrollIndicatorEdgeMeter()
        // At the bottom: the thumb rides a rising composer 3 pt above it.
        for step in 0..<10 {
            let top = 790 - CGFloat(step) * 30
            meter.add(time: Double(step) / 60, thumbMinY: 500 - CGFloat(step) * 30, thumbMaxY: top - 3,
                      chromeBottom: 106, composerTop: top, atTop: false, atBottom: true)
        }
        // Mid-way: not judged.
        meter.add(time: 1, thumbMinY: 300, thumbMaxY: 500, chromeBottom: 106, composerTop: 790, atTop: false, atBottom: false)
        #expect(meter.bottomFrames == 10)
        #expect(meter.bottomLow == 3)
        #expect(meter.bottomHigh == 3)
        #expect(meter.topFrames == 0)
        #expect(meter.log.isEmpty)
        // A frame where the thumb stayed while the composer moved: logged, and the range widens.
        meter.add(time: 2, thumbMinY: 500, thumbMaxY: 787, chromeBottom: 106, composerTop: 700, atTop: false, atBottom: true)
        #expect(meter.bottomLow == -87)
        #expect(meter.log == ["2.0:b-87.0"])
        meter.add(time: 3, thumbMinY: 109, thumbMaxY: 400, chromeBottom: 106, composerTop: 790, atTop: true, atBottom: false)
        #expect(meter.topFrames == 1)
        #expect(meter.topLow == 3)
        #expect(meter.summary.hasPrefix("ibf=11 ibl=-87.0 ibh=3.0 itf=1 itl=3.0 itx=3.0 iglog=2.0:b-87.0"))
    }
}
#endif
