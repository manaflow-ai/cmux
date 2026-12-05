#if os(iOS) && DEBUG
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// A DEBUG simulator build aborted (2026-12-05 03:47Z, `AG::precondition_failure` under
/// `ViewGraph.beginNextUpdate`): the bottom stack's drawn height reached the transcript from
/// `DrawnHeightReporter`'s `animatableData` setter, inside SwiftUI's graph update on a display-link
/// frame, and the DEBUG marker of that height wrapped its change in a `CATransaction` of its own.
/// No transaction was open on that frame, so its commit was the outermost one: Core Animation laid
/// the window out there and then, and a hosting view rendered its SwiftUI graph inside the update
/// that was still running.
///
/// The marker exists so the pin trace reads the stack's height from the same commit as the
/// transcript's drawn offset (`chatPinComposerTop`). A report made with no transaction open, as on
/// that frame, must commit nothing by itself: the stack's drawn top and the transcript's drawn
/// offset both stay as drawn until the frame's own commit, and move together in it.
@MainActor
@Suite(.serialized) struct DrawnStackHeightCommitTests {
    struct Chat {
        let controller: ChatTranscriptController
        let surface: AgentChatSurface
        let scroll: UIScrollView
        let window: UIWindow

        /// The transcript's offset as drawn (the last committed frame).
        var drawnOffset: CGFloat { (scroll.layer.presentation() ?? scroll.layer).bounds.minY }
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
        // The list lays its rows out over later turns of the run loop.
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

    @Test func aReportedHeightIsDrawnInItsFramesCommitNotItsOwn() throws {
        let chat = try chat()
        defer { chat.window.isHidden = true }
        let top = try #require(chat.controller.chatPinComposerTop(in: chat.window))
        let offset = chat.drawnOffset
        // No transaction is open, as on the display-link frame where SwiftUI sets the reporter's
        // `animatableData` (the reads above may have opened one).
        CATransaction.flush()
        chat.surface.stackHeightFrame?(180)
        let topBeforeCommit = try #require(chat.controller.chatPinComposerTop(in: chat.window))
        #expect(abs(topBeforeCommit - top) < 0.01,
                "the stack's drawn top moved before the frame was committed (\(top) -> \(topBeforeCommit)): the height was committed on its own")
        #expect(abs(chat.drawnOffset - offset) < 0.01, "the transcript's drawn offset waits for the frame's commit")
        CATransaction.flush()
        let topAfterCommit = try #require(chat.controller.chatPinComposerTop(in: chat.window))
        #expect(abs((top - topAfterCommit) - 60) < 0.5, "the frame's commit draws the stack 60 pt taller: \(top) -> \(topAfterCommit)")
        #expect(abs((chat.drawnOffset - offset) - 60) < 0.5,
                "the newest turn rides the stack's top in the same commit: offset \(offset) -> \(chat.drawnOffset)")
    }

    /// A view that counts its layout passes.
    final class LayoutProbe: UIView {
        var layouts = 0
        override func layoutSubviews() {
            super.layoutSubviews()
            layouts += 1
        }
    }

    @Test func aReportedHeightLaysNothingOutInsideTheReport() throws {
        let chat = try chat()
        defer { chat.window.isHidden = true }
        let probe = LayoutProbe(frame: CGRect(x: 0, y: 0, width: 10, height: 10))
        chat.controller.view.addSubview(probe)
        chat.controller.view.layoutIfNeeded()
        CATransaction.flush()
        probe.layouts = 0
        probe.setNeedsLayout()
        chat.surface.stackHeightFrame?(240)
        #expect(probe.layouts == 0, "a view in the window was laid out inside the height report")
        CATransaction.flush()
        #expect(probe.layouts >= 1, "the frame's commit lays the probe out")
    }
}
#endif
