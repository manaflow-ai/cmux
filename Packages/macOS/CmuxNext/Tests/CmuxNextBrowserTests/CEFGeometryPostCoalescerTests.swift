@testable import CmuxNextBrowser
import Testing

/// Leo (2026-11-29): "we don't adjust fast like Claude Code does when the pane is resized". A divider drag posted a
/// detached chat page's host 2-3 times a display frame (32-38 fork tracker updates a drag against 2-4 for a terminal
/// pane). Detached for the drag, the page takes at most one post a frame, and an owed one goes before it attaches.
@MainActor @Suite struct CEFGeometryPostCoalescerTests {
    final class Recorder {
        var posts = 0
        var frameRequests = 0
    }

    func make(_ recorder: Recorder) -> CEFGeometryPostCoalescer {
        CEFGeometryPostCoalescer(post: { recorder.posts += 1 }, requestFrames: { recorder.frameRequests += 1 })
    }

    @Test func aDetachedDragFramePostsOnceHowEverManyRequestsItMakes() {
        let recorder = Recorder()
        let coalescer = make(recorder)
        var postsPerFrame: [Int] = []
        for frame in 0..<15 {
            let before = recorder.posts
            // A display frame starts with its tick (the owed post of the frame before goes then, as this
            // frame's one post, #67619), then the drag's requests of this frame.
            if frame > 0 { _ = coalescer.frameDidTick() }
            for _ in 0..<3 { coalescer.request(coalesce: true) }
            postsPerFrame.append(recorder.posts - before)
        }
        #expect(postsPerFrame.allSatisfy { $0 <= 1 }, "posts per frame: \(postsPerFrame)")
        #expect(recorder.posts <= 16, "a 15-frame drag at 3 requests a frame posted \(recorder.posts) times")
    }

    @Test func theFirstRequestOfAFramePostsAtOnce() {
        let recorder = Recorder()
        let coalescer = make(recorder)
        coalescer.request(coalesce: true)
        #expect(recorder.posts == 1)
        #expect(recorder.frameRequests == 1)
    }

    @Test func anOwedPostGoesAtTheNextFrameAndTheTicksStopWhenNothingIsOwed() {
        let recorder = Recorder()
        let coalescer = make(recorder)
        coalescer.request(coalesce: true)
        coalescer.request(coalesce: true)
        #expect(recorder.posts == 1)
        #expect(coalescer.owed)
        #expect(coalescer.frameDidTick())
        #expect(recorder.posts == 2)
        #expect(!coalescer.frameDidTick(), "nothing owed: the frame client goes idle")
        coalescer.request(coalesce: true)
        #expect(recorder.posts == 3, "after an idle frame the next request posts at once")
    }

    @Test func anOwedPostGoesBeforeTheAttach() {
        let recorder = Recorder()
        let coalescer = make(recorder)
        coalescer.request(coalesce: true)
        coalescer.request(coalesce: true)
        coalescer.flush()
        #expect(recorder.posts == 2)
        #expect(!coalescer.owed)
        coalescer.flush()
        #expect(recorder.posts == 2, "a flush with nothing owed posts nothing")
    }

    @Test func anAttachedPagePostsEveryRequestAndCoversAnOwedOne() {
        let recorder = Recorder()
        let coalescer = make(recorder)
        coalescer.request(coalesce: true)
        coalescer.request(coalesce: true)
        coalescer.request(coalesce: false)
        #expect(recorder.posts == 2)
        #expect(!coalescer.owed)
        coalescer.request(coalesce: false)
        #expect(recorder.posts == 3)
    }

    @Test func aWindowThatNeverTickedWhileDetachedDoesNotHoldTheNextDragsFirstPost() {
        let recorder = Recorder()
        let coalescer = make(recorder)
        coalescer.request(coalesce: true)
        coalescer.request(coalesce: true)
        // No frameDidTick: the window never ticked. The attach (or the dropped frames) flushes.
        coalescer.flush()
        #expect(recorder.posts == 2)
        coalescer.request(coalesce: true)
        #expect(recorder.posts == 3, "the next drag's first post goes at once, not owed")
        #expect(!coalescer.owed)
    }

    @Test func anAttachedPostClosesTheFrameWindow() {
        let recorder = Recorder()
        let coalescer = make(recorder)
        coalescer.request(coalesce: true)
        coalescer.request(coalesce: false)
        coalescer.request(coalesce: true)
        #expect(recorder.posts == 3, "after an attached post a detached request posts at once")
    }
}
