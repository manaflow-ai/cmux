#if os(iOS)
import CmuxMobileSupport
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// I57 (Aziz, 2026-12-04: "jump to bottom must always work animatedly, sometimes it just snaps to the
/// bottom which is unsightly") and I58 ("a lot of the time the gui ui shakes near the bottom"): Jump to
/// bottom and the follow move the transcript over many frames (`ChatFollowChase`), and never in one.
/// Each check samples the offset once a display frame (the chase writes it every frame) and reads the
/// steps between samples.
@MainActor
@Suite(.serialized) struct ChatFollowMotionTests {
    @MainActor
    struct Transcript {
        let controller: ChatTranscriptController
        let scroll: UIScrollView
        let store: AgentChatStore
        let window: UIWindow
        /// The newest row on the stack (the insets the follow holds aside: the newest row's place).
        var bottomY: CGFloat { scroll.contentSize.height + scroll.contentInset.bottom - scroll.bounds.height }

        /// The offset once a 60 Hz frame for `seconds`.
        func frames(_ seconds: Double) -> [CGFloat] {
            var path: [CGFloat] = []
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 60))
                path.append(scroll.contentOffset.y)
            }
            return path
        }
    }

    /// A transcript many screens tall, on its newest row and past its opening.
    func transcript() throws -> Transcript {
        let store = AgentChatStore(source: SmoothChatTests.Silent())
        store.nextFrame = nil
        store.apply(.batch((0..<120).flatMap { SmoothChatTests.turn($0) }))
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
        for _ in 0 ..< 100 where scroll.contentSize.height < 8000 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            controller.view.layoutIfNeeded()
        }
        try #require(scroll.contentSize.height >= 8000, "content measured \(scroll.contentSize.height)")
        // Past the opening, where rows land at once (`ChatFollowChase.openSeconds`).
        RunLoop.main.run(until: Date().addingTimeInterval(ChatFollowChase.openSeconds + 0.2))
        controller.view.layoutIfNeeded()
        return Transcript(controller: controller, scroll: scroll, store: store, window: window)
    }

    /// The largest step between frames after the first `skip`.
    static func largestStep(_ path: [CGFloat], skip: Int = 0) -> CGFloat {
        zip(path, path.dropFirst()).dropFirst(skip).map { abs($1 - $0) }.max() ?? 0
    }

    @Test func jumpToBottomFromFarUpAnimatesTheLastScreen() throws {
        let transcript = try transcript()
        defer { transcript.window.isHidden = true }
        transcript.controller.scrollTranscript(toTop: true, animated: false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        transcript.controller.view.layoutIfNeeded()
        let start = transcript.scroll.contentOffset.y
        #expect(start < transcript.scroll.bounds.height)

        transcript.controller.scrollTranscript(toTop: false, animated: true)
        // The cut: one screen short of the newest row, drawn before the chase's first frame.
        let cut = transcript.scroll.contentOffset.y
        #expect(abs(transcript.bottomY - cut - transcript.scroll.bounds.height) < 40, "cut \(cut), bottom \(transcript.bottomY)")
        let path = [cut] + transcript.frames(1.0)
        let bottom = transcript.bottomY
        #expect(abs(path.last! - bottom) < 1, "lands on the newest row: \(path.last!) of \(bottom)")
        // Animated: many frames between the cut and the newest row, none of them a snap.
        let moving = zip(path, path.dropFirst()).filter { abs($1 - $0) > 0.5 }.count
        #expect(moving >= 10, "frames that moved: \(moving) in \(path)")
        #expect(Self.largestStep(path) < ChatFollowStepMeter.jumpSnap, "largest step \(Self.largestStep(path)) in \(path)")
        #expect(zip(path, path.dropFirst()).allSatisfy { $1 >= $0 - 0.5 }, "one way: \(path)")
    }

    @Test func jumpToBottomFromAScreenUpAnimates() throws {
        let transcript = try transcript()
        defer { transcript.window.isHidden = true }
        let bottom = transcript.bottomY
        transcript.controller.scrollTranscript(toContentY: bottom - 300, animated: false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let start = transcript.scroll.contentOffset.y
        #expect(bottom - start > 200, "scrolled up: \(start) of \(bottom)")

        transcript.controller.scrollTranscript(toTop: false, animated: true)
        // No cut and no snap in the call itself: the chase draws the move.
        #expect(abs(transcript.scroll.contentOffset.y - start) < 1, "the call moved nothing: \(transcript.scroll.contentOffset.y) from \(start)")
        let path = transcript.frames(1.0)
        #expect(abs(path.last! - transcript.bottomY) < 1)
        let moving = zip([start] + path, path).filter { abs($1 - $0) > 0.5 }.count
        #expect(moving >= 10, "frames that moved: \(moving)")
        #expect(Self.largestStep([start] + path) < 60, "largest step \(Self.largestStep([start] + path))")
    }

    @Test func aNewTurnRisesIntoViewInsteadOfJumping() throws {
        let transcript = try transcript()
        defer { transcript.window.isHidden = true }
        let before = transcript.scroll.contentOffset.y
        #expect(abs(before - transcript.bottomY) < 1, "on the newest row")
        transcript.store.apply(.batch(SmoothChatTests.turn(120)))
        let path = transcript.frames(1.2)
        let bottom = transcript.bottomY
        #expect(bottom - before > 60, "the new turn is taller than a line: \(bottom - before)")
        #expect(abs(path.last! - bottom) < 1, "rests on the new newest row: \(path.last!) of \(bottom)")
        let moving = zip([before] + path, path).filter { abs($1 - $0) > 0.5 }.count
        #expect(moving >= 6, "rose over frames, not in one: \(path)")
        #expect(Self.largestStep([before] + path) < 60, "largest step \(Self.largestStep([before] + path)) in \(path)")
    }

    @Test func reduceMotionLandsAtOnce() throws {
        let transcript = try transcript()
        defer { transcript.window.isHidden = true }
        transcript.controller.reducesMotion = { true }
        transcript.controller.scrollTranscript(toTop: true, animated: false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        transcript.controller.scrollTranscript(toTop: false, animated: true)
        #expect(abs(transcript.scroll.contentOffset.y - transcript.bottomY) < 1, "lands at once")
        let path = transcript.frames(0.3)
        #expect(Self.largestStep(path) < 0.5, "nothing moves after: \(path)")
    }
}
#endif
