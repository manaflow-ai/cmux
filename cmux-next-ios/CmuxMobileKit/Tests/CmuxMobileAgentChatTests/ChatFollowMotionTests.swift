#if os(iOS)
import CmuxMobileSupport
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// I57 (Aziz, 2026-12-04: "jump to bottom must always work animatedly, sometimes it just snaps to the
/// bottom which is unsightly") and I58 ("a lot of the time the gui ui shakes near the bottom"): Jump to
/// bottom and the follow move the transcript over many frames (`ChatFollowChase`), and never in one.
/// Each check records the offset once a display frame (a display link of its own; the chase writes the
/// offset each frame) and reads the steps between frames. The checks are async: the list applies a
/// store change in a main-actor task, which a test holding the main actor never lets run.
@MainActor
@Suite(.serialized) struct ChatFollowMotionTests {
    /// One drawn frame: when it was drawn, the transcript's offset, and the newest row's place then.
    struct Frame {
        var time: CFTimeInterval
        var offset: CGFloat
        var bottom: CGFloat
        /// Room under the newest row in this frame (blank the reader sees past it).
        var room: CGFloat { offset - bottom }
    }

    /// The transcript once a display frame.
    @MainActor
    final class FrameRecorder: NSObject {
        private(set) var frames: [Frame] = []
        private let scroll: UIScrollView
        private var link: CADisplayLink?

        init(_ scroll: UIScrollView) { self.scroll = scroll }

        func record(for seconds: Double) async -> [Frame] {
            frames = []
            let link = CADisplayLink(target: self, selector: #selector(tick))
            link.add(to: .main, forMode: .common)
            self.link = link
            try? await Task.sleep(for: .seconds(seconds))
            link.invalidate()
            self.link = nil
            return frames
        }

        @objc private func tick(_ link: CADisplayLink) {
            // What this frame commits: the layout pass that runs before the commit, run now.
            scroll.window?.layoutIfNeeded()
            let bottom = scroll.contentSize.height + scroll.contentInset.bottom - scroll.bounds.height
            frames.append(Frame(time: link.timestamp, offset: scroll.contentOffset.y, bottom: bottom))
        }
    }

    @MainActor
    struct Transcript {
        let controller: ChatTranscriptController
        let scroll: UIScrollView
        let store: AgentChatStore
        let window: UIWindow
        /// The newest row on the stack (the insets the follow holds aside: the newest row's place).
        var bottomY: CGFloat { scroll.contentSize.height + scroll.contentInset.bottom - scroll.bounds.height }

        /// The offset once a display frame for `seconds`.
        func frames(_ seconds: Double) async -> [CGFloat] {
            await drawn(seconds).map(\.offset)
        }

        /// Each display frame for `seconds`.
        func drawn(_ seconds: Double) async -> [Frame] {
            await FrameRecorder(scroll).record(for: seconds)
        }

        /// A frame's worth of waiting, laid out.
        func frame() async {
            try? await Task.sleep(for: .milliseconds(16))
            controller.view.layoutIfNeeded()
        }
    }

    /// A transcript many screens tall, on its newest row and past its opening.
    func transcript() async throws -> Transcript {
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
        let transcript = Transcript(controller: controller, scroll: scroll, store: store, window: window)
        for _ in 0 ..< 300 where scroll.contentSize.height < 8000 { await transcript.frame() }
        try #require(scroll.contentSize.height >= 8000, "content measured \(scroll.contentSize.height)")
        // Past the opening, where rows land at once (`ChatFollowChase.openSeconds`), and settled.
        try? await Task.sleep(for: .seconds(ChatFollowChase.openSeconds + 0.3))
        controller.view.layoutIfNeeded()
        return transcript
    }

    /// The largest step between frames after the first `skip`.
    static func largestStep(_ path: [CGFloat], skip: Int = 0) -> CGFloat {
        zip(path, path.dropFirst()).dropFirst(skip).map { abs($1 - $0) }.max() ?? 0
    }

    /// The largest step a 60 Hz frame took. A frame drawn late (a loaded simulator host misses
    /// frames: the iPhone 16e run of 2026-12-04 drew steps of 161 and 75 pt between ones near half
    /// that) carries the chase's steps for the frames it missed (`ChatFollowChase.maxFrameSeconds`),
    /// so it counts per 60 Hz frame it spans. `start`: the offset before the first frame (that step
    /// counts whole).
    static func largestStepPerFrame(_ frames: [Frame], from start: CGFloat? = nil) -> CGFloat {
        var largest = zip(start.map { [$0] } ?? [], frames.prefix(1)).map { abs($1.offset - $0) }.max() ?? 0
        for (a, b) in zip(frames, frames.dropFirst()) {
            let spans = max(1, ((b.time - a.time) * 60).rounded())
            largest = max(largest, abs(b.offset - a.offset) / CGFloat(spans))
        }
        return largest
    }

    @Test func jumpToBottomFromFarUpAnimatesTheLastScreen() async throws {
        let transcript = try await transcript()
        defer { transcript.window.isHidden = true }
        transcript.controller.scrollTranscript(toTop: true, animated: false)
        for _ in 0..<6 { await transcript.frame() }
        let start = transcript.scroll.contentOffset.y
        #expect(start < transcript.scroll.bounds.height)

        transcript.controller.scrollTranscript(toTop: false, animated: true)
        // The cut: one screen short of the newest row, drawn before the chase's first frame.
        let cut = transcript.scroll.contentOffset.y
        #expect(abs(transcript.bottomY - cut - transcript.scroll.bounds.height) < 40, "cut \(cut), bottom \(transcript.bottomY)")
        let drawn = await transcript.drawn(1.2)
        let path = [cut] + drawn.map(\.offset)
        let bottom = transcript.bottomY
        #expect(abs(path.last! - bottom) < 1, "lands on the newest row: \(path.last!) of \(bottom)")
        // Animated: many frames between the cut and the newest row, none of them a snap.
        let moving = zip(path, path.dropFirst()).filter { abs($1 - $0) > 0.5 }.count
        #expect(moving >= 10, "frames that moved: \(moving) in \(path)")
        let largest = Self.largestStepPerFrame(drawn, from: cut)
        #expect(largest < ChatFollowStepMeter.jumpSnap, "largest step a 60 Hz frame \(largest) in \(path)")
        #expect(zip(path, path.dropFirst()).allSatisfy { $1 >= $0 - 0.5 }, "one way: \(path)")
    }

    @Test func jumpToBottomFromAScreenUpAnimates() async throws {
        let transcript = try await transcript()
        defer { transcript.window.isHidden = true }
        let bottom = transcript.bottomY
        transcript.controller.scrollTranscript(toContentY: bottom - 300, animated: false)
        for _ in 0..<6 { await transcript.frame() }
        let start = transcript.scroll.contentOffset.y
        #expect(bottom - start > 200, "scrolled up: \(start) of \(bottom)")

        transcript.controller.scrollTranscript(toTop: false, animated: true)
        // No cut and no snap in the call itself: the chase draws the move.
        #expect(abs(transcript.scroll.contentOffset.y - start) < 1, "the call moved nothing: \(transcript.scroll.contentOffset.y) from \(start)")
        let drawn = await transcript.drawn(1.2)
        let path = [start] + drawn.map(\.offset)
        #expect(abs(path.last! - transcript.bottomY) < 1)
        let moving = zip(path, path.dropFirst()).filter { abs($1 - $0) > 0.5 }.count
        #expect(moving >= 10, "frames that moved: \(moving) in \(path)")
        // A jump's frame may move up to `jumpSnap` (the spring's peak over a screen is about 84 pt at 60 Hz).
        let largest = Self.largestStepPerFrame(drawn, from: start)
        #expect(largest < ChatFollowStepMeter.jumpSnap, "largest step a 60 Hz frame \(largest) in \(path)")
        #expect(zip(path, path.dropFirst()).allSatisfy { $1 >= $0 - 0.5 }, "one way: \(path)")
    }

    @Test func aReloadThatMeasuresRowsAboveLandsAtOnce() async throws {
        // The first store change after the opening measures the rows the list had estimated: the
        // content shrinks by thousands of points above the screen (17 Pro run, 2026-12-04: 11,870
        // pt). Held as room under the last row, that showed blank and then came back in one frame.
        let transcript = try await transcript()
        defer { transcript.window.isHidden = true }
        let before = transcript.scroll.contentSize.height
        transcript.store.apply(.batch(SmoothChatTests.turn(120)))
        let drawn = await transcript.drawn(1.0)
        let room = transcript.scroll.contentOffset.y - transcript.bottomY
        #expect(abs(room) < 1, "rests on the newest row with no room held: \(room) (content \(before) -> \(transcript.scroll.contentSize.height))")
        // No drawn frame has more room under the last row than a share of the screen
        // (`ChatFollowChase.maxHoldShare`), each against that frame's own newest row.
        let limit = transcript.scroll.bounds.height * ChatFollowChase.maxHoldShare + 1
        #expect(drawn.allSatisfy { $0.room <= limit }, "held room past \(limit): \(drawn.map(\.room))")
    }

    @Test func aNewTurnRisesIntoViewInsteadOfJumping() async throws {
        let transcript = try await transcript()
        defer { transcript.window.isHidden = true }
        // Past the first store change, which measures the rows the list had estimated
        // (`aReloadThatMeasuresRowsAboveLandsAtOnce`): the turn judged here only adds a turn.
        transcript.store.apply(.batch(SmoothChatTests.turn(120)))
        _ = await transcript.frames(1.5)
        let before = transcript.scroll.contentOffset.y
        #expect(abs(before - transcript.bottomY) < 1, "on the newest row")
        transcript.store.apply(.batch(SmoothChatTests.turn(121)))
        let drawn = await transcript.drawn(1.5)
        let path = [before] + drawn.map(\.offset)
        let bottom = transcript.bottomY
        #expect(bottom - before > 60, "the new turn is taller than a line: \(bottom - before)")
        #expect(abs(path.last! - bottom) < 1, "rests on the new newest row: \(path.last!) of \(bottom)")
        let moving = zip(path, path.dropFirst()).filter { abs($1 - $0) > 0.5 }.count
        #expect(moving >= 6, "rose over frames, not in one: \(path)")
        let largest = Self.largestStepPerFrame(drawn, from: before)
        #expect(largest < ChatFollowStepMeter.snap, "largest step a 60 Hz frame \(largest) in \(path)")
        #expect(zip(path, path.dropFirst()).allSatisfy { $1 >= $0 - 0.5 }, "never back down: \(path)")
    }

    @Test func reduceMotionLandsAtOnce() async throws {
        let transcript = try await transcript()
        defer { transcript.window.isHidden = true }
        transcript.controller.reducesMotion = { true }
        transcript.controller.scrollTranscript(toTop: true, animated: false)
        for _ in 0..<6 { await transcript.frame() }
        transcript.controller.scrollTranscript(toTop: false, animated: true)
        #expect(abs(transcript.scroll.contentOffset.y - transcript.bottomY) < 1, "lands at once")
        let path = await transcript.frames(0.3)
        #expect(Self.largestStep(path) < 0.5, "nothing moves after: \(path)")
    }
}
#endif
