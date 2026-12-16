import AppKit
@testable import CmuxNextRemoteLayerPane
import CmuxNextWakeupsTestSupport
import CmuxRemoteLayerWire
import Darwin
import Dispatch
import os
import Testing

/// The DEV comparisons of resizing in step (`debug.remote_layer resize {shared_fence, adaptive, trace, margin_ms}`):
/// one fence per window commit shared by every pane, fences only for a helper that keeps up, and the fence trace.
@MainActor @Suite(.serialized)
struct RemoteLayerFenceComparisonTests {
    typealias StandInContext = RemoteLayerPaneFencesTests.StandInContext

    /// The window's transactions: each commit handler, run when the test says the transaction committed.
    @MainActor final class Commits {
        var handlers: [@MainActor () -> Void] = []
        func add(_ body: @escaping @MainActor () -> Void) -> Bool {
            handlers.append(body)
            return true
        }
        func commit() {
            handlers.forEach { $0() }
            handlers = []
        }
    }

    static func refs(_ port: mach_port_t) -> mach_port_urefs_t {
        var refs: mach_port_urefs_t = 0
        mach_port_get_refs(mach_task_self_, port, MACH_PORT_RIGHT_SEND, &refs)
        return refs
    }

    @Test func panesOfOneWindowShareTheFenceOfItsNextCommitAndTheKeptRightGoesWithTheCommit() throws {
        let commits = Commits()
        let shared = RemoteLayerSharedFences(afterCommit: commits.add)
        let window = StandInContext(), other = StandInContext()
        let first = shared.port(for: window)
        let second = shared.port(for: window)
        // One fence for the window's next commit: the second pane gets a right to the same port.
        #expect(first != 0 && first == second)
        #expect(window.made.count == 1)
        #expect(shared.copies == 1)
        // Two rights for the panes' helpers, one kept for more copies until the commit.
        #expect(Self.refs(first) == 3)
        // Another window has its own fence.
        let third = shared.port(for: other)
        #expect(third != first && other.made.count == 1)
        #expect(shared.open == 2)
        // The window's transaction committed: the kept right goes, and the next commit gets a new fence.
        commits.commit()
        #expect(shared.open == 0)
        #expect(Self.refs(first) == 2)
        #expect(shared.port(for: window) != 0 && window.made.count == 2)
        // Without QuartzCore's commit handler, nothing is kept: every pane makes its own.
        let unshared = RemoteLayerSharedFences { _ in false }
        let lone = StandInContext()
        let made = unshared.port(for: lone)
        #expect(Self.refs(made) == 1)
        #expect(unshared.open == 0)
        _ = unshared.port(for: lone)
        #expect(lone.made.count == 2)
    }

    @Test func sharedFencesGoToEachHelperAsItsOwnFence() throws {
        let (inbox, outbox) = try RemoteLayerPaneFencesTests.helperEnd()
        let (otherInbox, otherOutbox) = try RemoteLayerPaneFencesTests.helperEnd()
        let commits = Commits()
        let shared = RemoteLayerSharedFences(afterCommit: commits.add)
        let window = StandInContext()
        let deadline = RemoteLayerPaneFencesTests.deadline()
        let one = RemoteLayerPaneFences(sink: outbox, answers: RemoteLayerFenceAnswers(), clock: ManualClock())
        let two = RemoteLayerPaneFences(sink: otherOutbox, answers: RemoteLayerFenceAnswers(), clock: ManualClock())
        #expect(one.fence(from: window, deadline: deadline, shared: shared) == 1)
        #expect(two.fence(from: window, deadline: deadline, shared: shared) == 1)
        #expect(window.made.count == 1)
        commits.commit()
        let taken = inbox.take(through: 1), otherTaken = otherInbox.take(through: 1)
        #expect(taken.count == 1 && otherTaken.count == 1)
        // Each helper got a right to the window's one fence; the window server waits for both.
        let port = try #require(window.made.first)
        #expect(Self.refs(port) == 2)
        taken.forEach { RemoteLayerFenceInbox.release($0.port) }
        otherTaken.forEach { RemoteLayerFenceInbox.release($0.port) }
        #expect(Self.refs(port) == 0)
        one.end()
        two.end()
    }

    @Test func adaptiveFencesOnlyAHelperThatDrewItsNewestSizesByTheirDeadlines() throws {
        let (inbox, _) = try RemoteLayerPaneFencesTests.helperEnd()
        let resizing = RemoteLayerPaneResizing(clock: ManualClock())
        _ = resizing.started()
        resizing.ready(fenceInbox: inbox.name, peer: getpid())
        resizing.adaptive = true
        resizing.fencesInLiveResize = true
        let context = StandInContext()
        let deadline = RemoteLayerPaneFencesTests.deadline()
        // No history: fenced.
        #expect(resizing.fence(from: context, deadline: deadline, liveResize: true, size: (100, 100)) == 1)
        // The helper let it go (it could not draw it in time): the next size goes without a fence.
        resizing.released(1)
        #expect(!resizing.keepsUp)
        #expect(resizing.fence(from: context, deadline: deadline, liveResize: true, size: (110, 100)) == nil)
        #expect(resizing.adaptiveSkips == 1)
        // It drew that size after its would-be deadline: still behind.
        resizing.resized(.init(width: 110, height: 100, committed: deadline + 1))
        #expect(resizing.fence(from: context, deadline: deadline, liveResize: true, size: (120, 100)) == nil)
        // Two sizes drawn by their would-be deadlines: it keeps up again, and gets fences.
        resizing.resized(.init(width: 120, height: 100, committed: deadline - 1))
        #expect(resizing.fence(from: context, deadline: deadline, liveResize: true, size: (130, 100)) == nil)
        resizing.resized(.init(width: 130, height: 100, committed: deadline - 1))
        #expect(resizing.keepsUp)
        #expect(resizing.fence(from: context, deadline: deadline, liveResize: true, size: (140, 100)) == 2)
        #expect(resizing.adaptiveSkips == 3)
        // Off (the default): every size gets one, whatever the helper did.
        resizing.adaptive = false
        resizing.released(2)
        resizing.released(2)
        #expect(resizing.fence(from: context, deadline: deadline, liveResize: true, size: (150, 100)) == 3)
        resizing.end()
    }

    @Test func theTraceSaysWhenEachFenceWentItsDeadlineAndItsAnswer() throws {
        let (inbox, outbox) = try RemoteLayerPaneFencesTests.helperEnd()
        let answers = RemoteLayerFenceAnswers()
        let fences = RemoteLayerPaneFences(sink: outbox, answers: answers, clock: ManualClock())
        let context = StandInContext()
        let deadline = RemoteLayerPaneFencesTests.deadline()
        #expect(fences.fence(from: context, deadline: deadline) == 1)
        #expect(fences.traceRows.isEmpty)  // off by default
        fences.tracing = true
        let stamp = RemoteLayerFenceStamp(asked: 5, vsync: 7, period: 16_666_667, live: true)
        #expect(fences.fence(from: context, deadline: deadline, stamp: stamp) == 2)
        #expect(fences.fence(from: context, deadline: deadline) == 3)
        var rows = fences.traceRows
        #expect(rows.count == 2)
        #expect(rows[0][0] == 2 && rows[0][1] == 5 && rows[0][3] == Int(deadline) && rows[0][4] == 7 && rows[0][5] == 16_666_667)
        #expect(rows[0][7] == 1 && rows[0][10] == -1)  // live, not answered
        #expect(rows[0][2] > 0)  // sent
        // Fence 3 let go, fence 2 carried by a commit.
        answers.answered(3, released: true)
        answers.answered(2)
        fences.resized(.init(width: 1, height: 1, fence: 2, committed: 42))
        rows = fences.traceRows
        #expect(rows[0][8] == 42 && rows[0][9] > 0 && rows[0][10] == 0)
        #expect(rows[1][9] > 0 && rows[1][10] == 1)
        #expect(fences.made == 3)
        inbox.take(through: 3).forEach { RemoteLayerFenceInbox.release($0.port) }
    }

    /// cmux's window context with an invalidation any thread can call, counted.
    final class ThreadedContext: RemoteLayerFenceSource {
        let inner = StandInContext()
        let invalidated = OSAllocatedUnfairLock(initialState: 0)
        var identity: ObjectIdentifier { inner.identity }
        func createFencePort() -> mach_port_t { inner.createFencePort() }
        func invalidateFences() { inner.invalidateFences() }
        var anyThreadInvalidation: (@Sendable () -> Void)? {
            let invalidated = invalidated
            return { invalidated.withLock { $0 += 1 } }
        }
    }

    @Test func aFenceStillOutTheHoldAfterCmuxsCommitIsLetGoOffTheMainThread() async throws {
        let (inbox, outbox) = try RemoteLayerPaneFencesTests.helperEnd()
        let clock = ManualClock()
        let commits = Commits()
        let answers = RemoteLayerFenceAnswers()
        let fences = RemoteLayerPaneFences(sink: outbox, answers: answers, clock: clock, afterCommit: commits.add)
        fences.hold = .milliseconds(4)
        let context = ThreadedContext()
        #expect(fences.fence(from: context, deadline: RemoteLayerPaneFencesTests.deadline()) == 1)
        #expect(fences.fence(from: context, deadline: RemoteLayerPaneFencesTests.deadline()) == 2)
        // Nothing waits on the hold before cmux's commit is out (the backstop's deadline is the one sleeper), and
        // one hold covers the commit, whatever number of its fences.
        try await clock.waitForSleeper()
        let backstop = clock.sleeperCount
        #expect(commits.handlers.count == 1)
        commits.commit()
        // Fence 1 answered in time, fence 2 not: the hold lets the commit go.
        answers.answered(1)
        try await RemoteLayerPaneSessionTests.until { clock.sleeperCount == backstop + 1 }
        clock.advance(by: .milliseconds(4))
        try await RemoteLayerPaneSessionTests.until { answers.invalidated == 1 }
        #expect(context.invalidated.withLock { $0 } == 1)
        #expect(context.inner.invalidations == 0)  // not on the main actor's path
        // A hold of zero lets an unanswered fence's commit go right after the commit, with no timer.
        fences.hold = .zero
        try await RemoteLayerPaneSessionTests.until { clock.sleeperCount == backstop }
        #expect(fences.fence(from: context, deadline: RemoteLayerPaneFencesTests.deadline()) == 3)
        commits.commit()
        #expect(answers.invalidated == 2)
        #expect(clock.sleeperCount == backstop)
        // Without a hold (the default) nothing waits after the commit.
        fences.hold = nil
        #expect(fences.fence(from: context, deadline: RemoteLayerPaneFencesTests.deadline()) == 4)
        commits.commit()
        #expect(clock.sleeperCount == backstop)
        #expect(answers.invalidated == 2)
        inbox.take(through: 4).forEach { RemoteLayerFenceInbox.release($0.port) }
    }

    @Test func cmuxsOwnDeadlineIsTheVsyncItsCommitMakesLessTheMargin() {
        let ms: UInt64 = 1_000_000, period: UInt64 = 16_666_667, vsync: UInt64 = 1_000 * 1_000 * ms
        // A commit early in the frame makes the next vsync.
        #expect(RemoteLayerPaneFences.vsyncAfterCommit(vsync + 5 * ms, vsync: vsync, period: period, margin: 0.003) == vsync + period - 3 * ms)
        // One within the margin of it is let go at once, never held to the vsync after.
        #expect(RemoteLayerPaneFences.vsyncAfterCommit(vsync + 14 * ms, vsync: vsync, period: period, margin: 0.003) == vsync + 14 * ms)
        // The vsync it was given can be frames old.
        #expect(RemoteLayerPaneFences.vsyncAfterCommit(vsync + 40 * ms, vsync: vsync, period: period, margin: 0.003) == vsync + 3 * period - 3 * ms)
        #expect(RemoteLayerPaneFences.vsyncAfterCommit(vsync + 5 * ms, vsync: vsync, period: 0, margin: 0.003) == vsync + 5 * ms)
    }

    @Test func withAHostMarginCmuxLetsItsCommitGoAtTheVsyncItMakesWhenAFenceStillHoldsIt() async throws {
        let (inbox, outbox) = try RemoteLayerPaneFencesTests.helperEnd()
        let clock = ManualClock()
        let commits = Commits()
        let answers = RemoteLayerFenceAnswers()
        let fences = RemoteLayerPaneFences(sink: outbox, answers: answers, clock: clock, afterCommit: commits.add)
        let context = ThreadedContext()
        let period: UInt64 = 16_666_667
        let stamp = RemoteLayerFenceStamp(asked: 0, vsync: DispatchTime.now().uptimeNanoseconds, period: period, live: true)
        let deadline = RemoteLayerPaneFencesTests.deadline
        #expect(fences.fence(from: context, deadline: deadline(), stamp: stamp, hostMargin: 0.003) == 1)
        try await clock.waitForSleeper()
        let backstop = clock.sleeperCount
        commits.commit()
        // One wait, to the vsync the commit makes less the margin: within a frame (the backstop's is 50 ms away).
        try await RemoteLayerPaneSessionTests.until { clock.sleeperCount == backstop + 1 }
        let wait = clock.now.duration(to: clock.sleeperDeadlines.min()!)
        #expect(wait > .zero && wait <= .nanoseconds(Int64(period)))
        clock.advance(by: wait)
        try await RemoteLayerPaneSessionTests.until { answers.invalidated == 1 }
        #expect(context.invalidated.withLock { $0 } == 1)
        answers.answered(1, released: true)
        // A fence the helper answered by then holds nothing: cmux does not let go of anything.
        #expect(fences.fence(from: context, deadline: deadline(), stamp: stamp, hostMargin: 0.003) == 2)
        commits.commit()
        answers.answered(2)
        try await RemoteLayerPaneSessionTests.until { clock.sleeperCount == backstop + 1 }
        clock.advance(by: .nanoseconds(Int64(period)))
        try await RemoteLayerPaneSessionTests.until { clock.sleeperCount <= backstop }
        #expect(answers.invalidated == 1)
        // Without the screen's vsyncs there is no such deadline (and no hold): nothing waits after the commit.
        #expect(fences.fence(from: context, deadline: deadline(), stamp: .init(), hostMargin: 0.003) == 3)
        let waiting = clock.sleeperCount
        commits.commit()
        #expect(clock.sleeperCount == waiting)
        inbox.take(through: 3).forEach { RemoteLayerFenceInbox.release($0.port) }
    }

    /// Core Animation keeps the block until the transaction commits: it must be passed as escaping (a non-escaping one
    /// trapped the first live resize that used it, 2026-12-15).
    @Test func aBlockForAfterTheCommitRunsOnceTheRealTransactionCommits() async throws {
        var ran = 0
        CATransaction.begin()
        #expect(RemoteLayerSharedFences.afterCommit { ran += 1 })
        #expect(ran == 0)
        CATransaction.commit()
        // An implicit transaction around the test's commits it with the rest.
        CATransaction.flush()
        try await RemoteLayerPaneSessionTests.until { ran == 1 }
        #expect(ran == 1)
    }

    /// With fences in a live resize: cmux's real commit (Core Animation's post-commit handler) gets one wait, to the vsync
    /// that commit makes less the margin, then lets the commit go if a fence still holds it; a split moved has only the
    /// helper's deadline.
    @Test func aLiveResizesFencesHoldCmuxsRealCommitNoLaterThanTheVsyncItMakes() async throws {
        let (inbox, _) = try RemoteLayerPaneFencesTests.helperEnd()
        let clock = ManualClock()
        let resizing = RemoteLayerPaneResizing(clock: clock)
        _ = resizing.started()
        resizing.ready(fenceInbox: inbox.name, peer: getpid())
        resizing.fencesInLiveResize = true
        #expect(resizing.hostMargin == RemoteLayerPaneResizing.liveResizeHostMargin)
        let context = ThreadedContext()
        let period: UInt64 = 16_666_667
        let stamp = RemoteLayerFenceStamp(asked: 0, vsync: DispatchTime.now().uptimeNanoseconds, period: period, live: true)
        CATransaction.begin()
        #expect(resizing.fence(from: context, deadline: RemoteLayerPaneFencesTests.deadline(), liveResize: true, stamp: stamp) == 1)
        #expect(resizing.fence(from: context, deadline: RemoteLayerPaneFencesTests.deadline(), liveResize: true, stamp: stamp) == 2)
        CATransaction.commit()
        CATransaction.flush()
        // The backstop's deadline (50 ms) and the commit's own (within a frame).
        try await RemoteLayerPaneSessionTests.until { clock.sleeperCount == 2 }
        let wait = clock.now.duration(to: clock.sleeperDeadlines.min()!)
        #expect(wait > .zero && wait <= .nanoseconds(Int64(period)))
        clock.advance(by: wait)
        try await RemoteLayerPaneSessionTests.until { context.invalidated.withLock { $0 } == 1 }
        #expect(resizing.report["host_invalidations"] as? Int == 1)
        // A split moved: no wait of cmux's own beyond the backstop's.
        CATransaction.begin()
        #expect(resizing.fence(from: context, deadline: RemoteLayerPaneFencesTests.deadline(), liveResize: false, stamp: stamp) == 3)
        CATransaction.commit()
        CATransaction.flush()
        #expect(clock.sleeperCount == 1)
        clock.advance(by: .nanoseconds(Int64(period)))
        #expect(context.invalidated.withLock { $0 } == 1)
        resizing.end()
        inbox.take(through: 3).forEach { RemoteLayerFenceInbox.release($0.port) }
    }

    @Test func extraFramesGiveTheHelperThatManyMoreFramesToDraw() throws {
        let (inbox, _) = try RemoteLayerPaneFencesTests.helperEnd()
        let resizing = RemoteLayerPaneResizing(clock: ManualClock())
        _ = resizing.started()
        resizing.ready(fenceInbox: inbox.name, peer: getpid())
        resizing.tracing = true
        resizing.extraFrames = 2
        let deadline = RemoteLayerPaneFencesTests.deadline()
        let stamp = RemoteLayerFenceStamp(asked: 0, vsync: 1, period: 16_666_667, live: false)
        #expect(resizing.fence(from: StandInContext(), deadline: deadline, stamp: stamp) == 1)
        let rows = try #require(resizing.report["fence_trace"] as? [[Int]])
        #expect(rows.first?[3] == Int(deadline + 2 * 16_666_667))
        inbox.take(through: 1).forEach { RemoteLayerFenceInbox.release($0.port) }
        resizing.end()
    }

    @Test func aMarginMovesTheDeadlineThatFarBeforeTheVsync() {
        let second: UInt64 = 1_000_000_000
        let deadline = RemoteLayerPaneFences.vsyncDeadline(now: 10 * second + 1_000_000, last: 10, period: 1.0 / 60, margin: 0.004)
        #expect(abs(Double(deadline) / 1e9 - (10 + 1.0 / 60 - 0.004)) < 1e-6)
    }
}
