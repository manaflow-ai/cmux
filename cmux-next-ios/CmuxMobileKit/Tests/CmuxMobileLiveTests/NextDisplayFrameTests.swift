import Testing
@testable import CmuxMobileLive

/// The frame the live lists and the Feed gather their changes for (`WorkspaceSync.publish`,
/// `FeedStore.derivedScheduler`): its work runs once, after the caller, and never waits on a
/// display link that does not tick.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1))) struct NextDisplayFrameTests {
    #if os(iOS)
    /// In the background (or on a locked screen) a display link never ticks, and the link to the
    /// Mac stays up there: the work runs at the next main-actor turn, with no link left waiting
    /// for a tick that would come only once the app is active again.
    @Test func inTheBackgroundTheWorkRunsWithoutALink() async throws {
        let isInBackground = NextDisplayFrame.isInBackground
        NextDisplayFrame.isInBackground = { true }
        defer { NextDisplayFrame.isInBackground = isInBackground }
        let waiting = NextDisplayFrame.waitingCount
        let (ran, continuation) = AsyncStream<Void>.makeStream()
        NextDisplayFrame.schedule {
            continuation.yield(())
            continuation.finish()
        }
        #expect(NextDisplayFrame.waitingCount == waiting, "a frame scheduled in the background waits for a display link")
        var runs = ran.makeAsyncIterator()
        #expect(await runs.next() != nil, "the background frame never ran")
    }

    /// In the foreground the work waits for its frame's link; going to the background runs every
    /// waiting frame at once, since their links stop ticking there.
    @Test func goingToTheBackgroundRunsTheWaitingFrames() {
        let isInBackground = NextDisplayFrame.isInBackground
        NextDisplayFrame.isInBackground = { false }
        defer { NextDisplayFrame.isInBackground = isInBackground }
        let waiting = NextDisplayFrame.waitingCount
        var ran = false
        NextDisplayFrame.schedule { ran = true }
        #expect(!ran, "the work ran before its frame")
        #expect(NextDisplayFrame.waitingCount == waiting + 1)
        NextDisplayFrame.runWaiting()
        #expect(ran)
        #expect(NextDisplayFrame.waitingCount == 0)
    }
    #else
    /// A host without a display (macOS `swift test`): the work runs at the next main-actor turn,
    /// after the caller, which goes on gathering until then.
    @Test func withoutADisplayTheWorkRunsAfterTheCaller() async {
        var ranBeforeReturn = true
        let (ran, continuation) = AsyncStream<Void>.makeStream()
        NextDisplayFrame.schedule {
            continuation.yield(())
            continuation.finish()
        }
        ranBeforeReturn = false
        var runs = ran.makeAsyncIterator()
        #expect(await runs.next() != nil, "the frame never ran")
        #expect(!ranBeforeReturn)
    }
    #endif
}
