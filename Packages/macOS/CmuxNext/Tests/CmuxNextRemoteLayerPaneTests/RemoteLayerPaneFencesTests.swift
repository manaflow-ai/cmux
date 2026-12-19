import AppKit
@testable import CmuxNextRemoteLayerPane
import CmuxNextWakeupsTestSupport
import CmuxRemoteLayerWire
import Darwin
import Dispatch
import Testing

/// Resizing in step with a helper (``RemoteLayerPaneFences``): fences are sent one at a time, a helper that misses one
/// stops getting them until it answers, and a missed fence never leaves cmux's window held.
@MainActor @Suite(.serialized)
struct RemoteLayerPaneFencesTests {
    /// cmux's window context, as far as fences go: real ports, and a count of invalidations.
    final class StandInContext: RemoteLayerFenceSource {
        var made: [mach_port_t] = []
        var invalidations = 0
        var identity: ObjectIdentifier { ObjectIdentifier(self) }
        func createFencePort() -> mach_port_t {
            var port: mach_port_t = 0
            mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &port)
            mach_port_insert_right(mach_task_self_, port, port, mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND))
            made.append(port)
            return port
        }
        func invalidateFences() { invalidations += 1 }
    }

    /// A frame from now, as a vsync deadline.
    static func deadline() -> UInt64 { DispatchTime.now().uptimeNanoseconds + 16_000_000 }

    @Test func aFencesDeadlineIsTheNextVsyncCmuxsFrameCanMakeLessTheTimeToComposite() {
        let second: UInt64 = 1_000_000_000
        // 60 Hz, vsyncs at 10 s + n/60: a fence sent 1 ms after one is due an eighth of a frame before the next.
        let early = RemoteLayerPaneFences.vsyncDeadline(now: 10 * second + 1_000_000, last: 10, period: 1.0 / 60.0)
        let earlySeconds: Double = Double(early) / 1e9
        let expectedEarly: Double = 10.0 + (1.0 / 60.0) - (1.0 / 480.0)
        #expect(abs(earlySeconds - expectedEarly) < 1e-6)
        // Sent 0.5 ms before that deadline: cmux's own frame cannot make that vsync, so the one after.
        let late = RemoteLayerPaneFences.vsyncDeadline(now: early - 500_000, last: 10, period: 1.0 / 60.0)
        let lateSeconds: Double = Double(late) / 1e9
        let expectedLate: Double = 10.0 + (2.0 / 60.0) - (1.0 / 480.0)
        #expect(abs(lateSeconds - expectedLate) < 1e-6)
        // A stale last update still lands on its grid; 120 Hz composites in at least 2 ms; no period reads as 60 Hz.
        let stale = RemoteLayerPaneFences.vsyncDeadline(now: 12 * second + 1_000_000, last: 10, period: 1.0 / 60.0)
        let staleSeconds: Double = Double(stale) / 1e9
        let expectedStale: Double = 12.0 + (1.0 / 60.0) - (1.0 / 480.0)
        #expect(abs(staleSeconds - expectedStale) < 1e-6)
        let fast = RemoteLayerPaneFences.vsyncDeadline(now: 10 * second + 1_000_000, last: 10, period: 1.0 / 120.0)
        let fastSeconds: Double = Double(fast) / 1e9
        let expectedFast: Double = 10.0 + (1.0 / 120.0) - 0.002
        #expect(abs(fastSeconds - expectedFast) < 1e-6)
        #expect(RemoteLayerPaneFences.vsyncDeadline(now: 10 * second + 1_000_000, last: 10, period: 0) == early)
    }

    /// The helper's end, in this process: the real inbox behind the real outbox.
    static func helperEnd() throws -> (RemoteLayerFenceInbox, RemoteLayerFenceOutbox) {
        let inbox = try #require(RemoteLayerFenceInbox(sender: getpid()))
        return (inbox, try #require(RemoteLayerFenceOutbox(service: inbox.name, peer: getpid())))
    }

    /// A live resize of the window sends no fence: each of the window's frames would wait for the slowest of its
    /// helpers (eight panes missed 31% of the drag's frames with fences, 16% without, 2026-12-13). A split moved does.
    @Test func aLiveResizeOfTheWindowGoesWithoutFences() throws {
        let (inbox, _) = try Self.helperEnd()
        let resizing = RemoteLayerPaneResizing(clock: ManualClock())
        _ = resizing.started()
        resizing.ready(fenceInbox: inbox.name, peer: getpid())
        let context = StandInContext()
        #expect(resizing.fence(from: context, deadline: Self.deadline(), liveResize: true) == nil)
        #expect(resizing.fence(from: context, deadline: Self.deadline(), liveResize: true) == nil)
        #expect(context.made.isEmpty)  // no fence port, so nothing holds the window's commit
        #expect(resizing.liveResizeSizes == 2)
        #expect(resizing.report["fences_sent"] as? Int == 0)
        #expect(resizing.fence(from: context, deadline: Self.deadline(), liveResize: false) == 1)  // a split moved
        #expect(context.made.count == 1)
        resizing.fencesInLiveResize = true  // the DEV comparison
        #expect(resizing.fence(from: context, deadline: Self.deadline(), liveResize: true) == 2)
        resizing.inStep = false
        #expect(!resizing.sendsFences(liveResize: false))
        #expect(resizing.fence(from: context, deadline: Self.deadline(), liveResize: false) == nil)
        #expect(resizing.liveResizeSizes == 2)
        resizing.end()
        _ = inbox
    }

    @Test func everyNewSizeGetsAFenceAtOnceWithoutWaitingForTheHelper() throws {
        let (inbox, outbox) = try Self.helperEnd()
        let fences = RemoteLayerPaneFences(sink: outbox, answers: RemoteLayerFenceAnswers(), clock: ManualClock())
        let context = StandInContext()
        // Three frames of a resize before the helper draws once: cmux sends each its fence and never blocks.
        #expect(fences.fence(from: context, deadline: Self.deadline()) == 1)
        #expect(fences.fence(from: context, deadline: Self.deadline()) == 2)
        #expect(fences.fence(from: context, deadline: Self.deadline()) == 3)
        // The helper draws the newest size and carries every fence, so all three of cmux's frames show with it.
        let taken = inbox.take(through: 3)
        #expect(taken.map(\.number) == [3, 2, 1])
        taken.forEach { RemoteLayerFenceInbox.release($0.port) }
        #expect(context.invalidations == 0)
    }

    @Test func aHelperThatMissesAFenceStopsGettingThemUntilItAnswersAndTheResizeEnds() async throws {
        let (inbox, outbox) = try Self.helperEnd()
        let clock = ManualClock()
        let answers = RemoteLayerFenceAnswers()
        let fences = RemoteLayerPaneFences(sink: outbox, answers: answers, clock: clock)
        let context = StandInContext()
        #expect(fences.fence(from: context, deadline: Self.deadline()) == 1)
        // No answer within the limit: every frame cmux holds is shown, and later sizes go without a fence.
        try await clock.waitForSleeper()
        clock.advance(by: RemoteLayerPaneFences.limit)
        try await RemoteLayerPaneSessionTests.until { context.invalidations == 1 }
        #expect(fences.missed == 1)
        #expect(fences.fence(from: context, deadline: Self.deadline()) == nil)
        // The helper answers late, while the resize goes on: still no fence, so it never holds cmux's window again
        // during this resize.
        answers.answered(1)
        #expect(fences.fence(from: context, deadline: Self.deadline()) == nil)
        #expect(context.made.count == 1)
        // The resize ended (the size held still): fences again.
        try await clock.waitForSleeper()
        clock.advance(by: RemoteLayerPaneFences.settle)
        try await RemoteLayerPaneSessionTests.until { fences.settled }
        #expect(fences.fence(from: context, deadline: Self.deadline()) == 2)
        #expect(fences.missed == nil)
        _ = inbox
    }

    @Test func aNewerFenceLetGoBeforeAnOlderOneIsHeldStillLeavesTheOlderOneCovered() async throws {
        let (inbox, outbox) = try Self.helperEnd()
        let clock = ManualClock()
        let answers = RemoteLayerFenceAnswers()
        let fences = RemoteLayerPaneFences(sink: outbox, answers: answers, clock: clock)
        let context = StandInContext()
        #expect(fences.fence(from: context, deadline: Self.deadline()) == 1)
        #expect(fences.fence(from: context, deadline: Self.deadline()) == 2)
        // The helper's fence thread let fence 2 go while its main thread still holds fence 1 (then stops).
        answers.answered(2, released: true)
        #expect(answers.isAnswered(2))
        #expect(!answers.isAnswered(1))
        try await clock.waitForSleeper()
        clock.advance(by: RemoteLayerPaneFences.limit)
        try await RemoteLayerPaneSessionTests.until { context.invalidations == 1 }
        #expect(fences.missed == 1)
        // A commit that carried fence 1 answers it; fence 2 was answered already: every fence through 2 is.
        answers.answered(1)
        #expect(answers.isAnswered(1) && answers.isAnswered(2) && !answers.isAnswered(3))
        inbox.take(through: 2).forEach { RemoteLayerFenceInbox.release($0.port) }
    }

    @Test func aFenceAnsweredInTimeHandsTheDeadlineToTheOldestStillOut() async throws {
        let (inbox, outbox) = try Self.helperEnd()
        let clock = ManualClock()
        let answers = RemoteLayerFenceAnswers()
        let fences = RemoteLayerPaneFences(sink: outbox, answers: answers, clock: clock)
        let context = StandInContext()
        for number in 1...3 { #expect(fences.fence(from: context, deadline: Self.deadline()) == UInt64(number)) }
        // Fence 1 committed, fence 3 let go; fence 2 is still out when fence 1's deadline comes.
        answers.answered(1)
        answers.answered(3, released: true)
        try await clock.waitForSleeper()
        clock.advance(by: RemoteLayerPaneFences.limit)
        // Fence 2 gets its own deadline, and misses it.
        try await clock.waitForSleeper()
        clock.advance(by: RemoteLayerPaneFences.limit)
        try await RemoteLayerPaneSessionTests.until { context.invalidations == 1 }
        #expect(fences.missed == 2)
        inbox.take(through: 3).forEach { RemoteLayerFenceInbox.release($0.port) }
    }

    @Test func aHelperStillBehindWhenTheResizeEndsGetsNoFence() async throws {
        let (inbox, outbox) = try Self.helperEnd()
        let clock = ManualClock()
        let answers = RemoteLayerFenceAnswers()
        let fences = RemoteLayerPaneFences(sink: outbox, answers: answers, clock: clock)
        let context = StandInContext()
        #expect(fences.fence(from: context, deadline: Self.deadline()) == 1)
        try await clock.waitForSleeper()
        clock.advance(by: RemoteLayerPaneFences.limit)
        try await RemoteLayerPaneSessionTests.until { fences.missed == 1 }
        try await clock.waitForSleeper()
        clock.advance(by: RemoteLayerPaneFences.settle)
        try await RemoteLayerPaneSessionTests.until { fences.settled }
        // Settled, but fence 1 is still unanswered (the helper hangs): no fence.
        #expect(fences.fence(from: context, deadline: Self.deadline()) == nil)
        #expect(fences.settled == false)
        _ = inbox
    }

    @Test func aPaneThatMovesToAnotherWindowReleasesTheOldWindowsFrame() throws {
        let (inbox, outbox) = try Self.helperEnd()
        let fences = RemoteLayerPaneFences(sink: outbox, answers: RemoteLayerFenceAnswers(), clock: ManualClock())
        let first = StandInContext(), second = StandInContext()
        #expect(fences.fence(from: first, deadline: Self.deadline()) == 1)
        // Fence 1 is still out when the pane's next size comes from another window: the first window stops holding.
        #expect(fences.fence(from: second, deadline: Self.deadline()) == 2)
        #expect(first.invalidations == 1)
        #expect(second.invalidations == 0)
        _ = inbox
    }

    @Test func aFenceAnsweredInTimeHandsTheDeadlineToTheNewestFence() async throws {
        let (inbox, outbox) = try Self.helperEnd()
        let clock = ManualClock()
        let answers = RemoteLayerFenceAnswers()
        let fences = RemoteLayerPaneFences(sink: outbox, answers: answers, clock: clock)
        let context = StandInContext()
        #expect(fences.fence(from: context, deadline: Self.deadline()) == 1)
        #expect(fences.fence(from: context, deadline: Self.deadline()) == 2)
        answers.answered(1)
        // Fence 1's deadline: answered, so fence 2 gets its own, and nothing is released.
        try await clock.waitForSleeper()
        clock.advance(by: RemoteLayerPaneFences.limit)
        try await clock.waitForSleeper()
        #expect(context.invalidations == 0)
        #expect(fences.missed == nil)
        // Fence 2 is still unanswered at its deadline: a miss.
        clock.advance(by: RemoteLayerPaneFences.limit)
        try await RemoteLayerPaneSessionTests.until { context.invalidations == 1 }
        #expect(fences.missed == 2)
        _ = inbox
    }

    @Test func theLastFenceOfAResizeIsReleasedWhenTheHelperDoesNotAnswerIt() async throws {
        let (inbox, outbox) = try Self.helperEnd()
        let clock = ManualClock()
        let answers = RemoteLayerFenceAnswers()
        let fences = RemoteLayerPaneFences(sink: outbox, answers: answers, clock: clock)
        let context = StandInContext()
        #expect(fences.fence(from: context, deadline: Self.deadline()) == 1)
        try await clock.waitForSleeper()
        clock.advance(by: RemoteLayerPaneFences.limit)
        try await RemoteLayerPaneSessionTests.until { context.invalidations == 1 }
        #expect(fences.missed == 1)
        _ = inbox
    }

    @Test func aHelperThatAnswersEveryFenceIsNeverCutOff() async throws {
        let (inbox, outbox) = try Self.helperEnd()
        let clock = ManualClock()
        let answers = RemoteLayerFenceAnswers()
        let fences = RemoteLayerPaneFences(sink: outbox, answers: answers, clock: clock)
        let context = StandInContext()
        #expect(fences.fence(from: context, deadline: Self.deadline()) == 1)
        answers.answered(1)
        try await clock.waitForSleeper()
        clock.advance(by: RemoteLayerPaneFences.limit)
        // Nothing left out: no new deadline, nothing released.
        try await Task.sleep(for: .milliseconds(20)) // test: proves no deadline fires once every fence is answered
        #expect(context.invalidations == 0)
        #expect(fences.missed == nil)
        #expect(fences.fence(from: context, deadline: Self.deadline()) == 2)
        _ = inbox
    }

    @Test func aGoneHelperGetsNoFenceAndHoldsNothing() throws {
        var inbox = RemoteLayerFenceInbox(sender: getpid())
        let name = try #require(inbox?.name)
        let outbox = try #require(RemoteLayerFenceOutbox(service: name, peer: getpid()))
        inbox = nil
        let fences = RemoteLayerPaneFences(sink: outbox, answers: RemoteLayerFenceAnswers(), clock: ManualClock())
        let context = StandInContext()
        #expect(fences.fence(from: context, deadline: Self.deadline()) == nil)
        var refs: mach_port_urefs_t = 0
        let made = try #require(context.made.first)
        mach_port_get_refs(mach_task_self_, made, MACH_PORT_RIGHT_SEND, &refs)
        #expect(refs == 0)  // the fence was released at once, so the window's commit is not held for it
        fences.end()
        #expect(context.invalidations == 0)
    }

    @Test func aSessionSendsFencedSizesToAHelperThatNamesAFenceServiceAndPlacesItsPicture() async throws {
        let launcher = RemoteLayerPaneSessionTests.StandInLauncher()
        // A manual clock: a fence's 50 ms answer deadline cannot lapse while a busy test host runs the stand-in helper.
        let session = RemoteLayerPaneSession(source: RemoteLayerPaneSessionTests.source, launcher: launcher, clock: ManualClock())
        let window = RemoteLayerPaneSessionTests.host(session)
        try await RemoteLayerPaneSessionTests.until { launcher.helpers.count == 1 }
        let helper = try #require(launcher.helpers.first)
        try await RemoteLayerPaneSessionTests.until { helper.messages.contains { $0.type == "hello" } }
        let inbox = try #require(RemoteLayerFenceInbox(sender: getpid()))
        helper.send(.ready(.init(pid: 42, name: "Stand In", fenceInbox: inbox.name)))
        helper.send(.context(.init(id: 77)))
        try await RemoteLayerPaneSessionTests.until { session.phase == .running }
        let context = StandInContext()
        let base = try #require(session.view.hello()).geometry
        func geometries() -> [RemoteLayerMessage.Geometry] {
            helper.messages.compactMap { if case .geometry(let geometry) = $0 { geometry } else { nil } }
        }
        // A new size goes with a fence; a move alone does not.
        var bigger = base
        bigger.width += 40
        // A deadline far off: the stand-in helper takes its time.
        let later = DispatchTime.now().uptimeNanoseconds + 30_000_000_000
        session.sendGeometry(bigger, sizeChanged: true, deadline: later, fenceSource: context)
        try await RemoteLayerPaneSessionTests.until { geometries().count == 1 }
        #expect(geometries().last?.fence == 1)
        #expect(inbox.take(through: 1).map(\.number) == [1])
        helper.send(.resized(.init(width: bigger.width, height: bigger.height, fence: 1, committed: DispatchTime.now().uptimeNanoseconds)))
        try await RemoteLayerPaneSessionTests.until { (session.report["fences_carried"] as? Int) == 1 }
        #expect(session.report["fences_answered"] as? Int == 1)
        #expect((session.report["helper_lag_ms"] as? [String: Any])?["count"] as? Int == 1)
        // The next size the helper could not draw in time: it lets the fence go, which answers it too.
        var wider = bigger
        wider.width += 40
        session.sendGeometry(wider, sizeChanged: true, deadline: later, fenceSource: context)
        try await RemoteLayerPaneSessionTests.until { geometries().count == 2 }
        #expect(geometries().last?.fence == 2)
        inbox.take(through: 2).forEach { RemoteLayerFenceInbox.release($0.port) }
        helper.send(.fenceReleased(.init(fence: 2)))
        try await RemoteLayerPaneSessionTests.until { (session.report["fences_answered"] as? Int) == 2 }
        #expect(session.report["fences_released"] as? Int == 1)
        bigger = wider
        var moved = bigger
        moved.screenX += 10
        session.sendGeometry(moved, sizeChanged: false, fenceSource: context)
        try await RemoteLayerPaneSessionTests.until { geometries().count == 3 }
        #expect(geometries().last?.fence == nil)
        // Resizing in step turned off for a comparison: a new size goes without a fence.
        session.resizing.inStep = false
        var taller = moved
        taller.height += 25
        session.sendGeometry(taller, sizeChanged: true, fenceSource: context)
        try await RemoteLayerPaneSessionTests.until { geometries().count == 4 }
        #expect(geometries().last?.fence == nil)
        #expect(context.made.count == 2)
        #expect(session.report["fences"] as? Bool == true)
        // The helper ends: nothing stays held for it.
        session.close()
        #expect(context.invalidations == 0)  // both fences were answered
        window.close()
    }

    @Test func aHelperThatLetsAFenceGoIsNotCutOff() async throws {
        let (inbox, outbox) = try Self.helperEnd()
        let clock = ManualClock()
        let answers = RemoteLayerFenceAnswers()
        let fences = RemoteLayerPaneFences(sink: outbox, answers: answers, clock: clock)
        let context = StandInContext()
        #expect(fences.fence(from: context, deadline: Self.deadline()) == 1)
        // The helper's fence thread let it go (it could not draw it in time): an answer, not a miss.
        inbox.take(through: 1).forEach { RemoteLayerFenceInbox.release($0.port) }
        answers.answered(1, released: true)
        try await clock.waitForSleeper()
        clock.advance(by: RemoteLayerPaneFences.limit)
        try await Task.sleep(for: .milliseconds(20)) // test: proves the backstop does not fire for an answered fence
        #expect(context.invalidations == 0)
        #expect(fences.missed == nil)
        #expect(fences.fence(from: context, deadline: Self.deadline()) == 2)
        #expect(answers.released == 1)
        inbox.take(through: 2).forEach { RemoteLayerFenceInbox.release($0.port) }
        fences.end()
    }

    /// A receive right checked in under `name` with the bootstrap server, as any process can (libsystem's
    /// `bootstrap_check_in`, which Swift does not import); nil when it refuses.
    static func checkIn(_ name: String) -> mach_port_t? {
        typealias CheckIn = @convention(c) (mach_port_t, UnsafePointer<CChar>, UnsafeMutablePointer<mach_port_t>) -> kern_return_t
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "bootstrap_check_in") else { return nil }
        var bootstrap: mach_port_t = 0
        guard task_get_special_port(mach_task_self_, TASK_BOOTSTRAP_PORT, &bootstrap) == KERN_SUCCESS else { return nil }
        defer { mach_port_deallocate(mach_task_self_, bootstrap) }
        var receive: mach_port_t = 0
        let result = name.withCString { unsafeBitCast(symbol, to: CheckIn.self)(bootstrap, $0, &receive) }
        return result == KERN_SUCCESS && receive != 0 ? receive : nil
    }

    /// A helper names a fence inbox that is not its own: a real name under the fence prefix, but for another pid than
    /// the one on the other end of its socket (here the test process, which the stand-in helper's end belongs to). cmux
    /// sends that name nothing, and the pane still resizes, without fences.
    @Test func aHelperThatNamesAnotherProcesssFenceInboxGetsNoFences() async throws {
        let launcher = RemoteLayerPaneSessionTests.StandInLauncher()
        let session = RemoteLayerPaneSession(source: RemoteLayerPaneSessionTests.source, launcher: launcher)
        let window = RemoteLayerPaneSessionTests.host(session)
        try await RemoteLayerPaneSessionTests.until { launcher.helpers.count == 1 }
        let helper = try #require(launcher.helpers.first)
        try await RemoteLayerPaneSessionTests.until { helper.messages.contains { $0.type == "hello" } }
        // Checked in for another process (the parent's pid stands for it), as an SDK helper of another pane would be.
        let name = "com.cmuxterm.remote-layer.fence.\(getppid()).\(UInt64.random(in: 1...UInt64.max))"
        let receive = try #require(Self.checkIn(name))
        defer { mach_port_mod_refs(mach_task_self_, receive, MACH_PORT_RIGHT_RECEIVE, -1) }
        helper.send(.ready(.init(pid: getppid(), name: "Stand In", fenceInbox: name)))
        helper.send(.context(.init(id: 77)))
        try await RemoteLayerPaneSessionTests.until { session.phase == .running }
        #expect(session.report["fences"] as? Bool == false)
        let context = StandInContext()
        var bigger = try #require(session.view.hello()).geometry
        bigger.width += 40
        session.sendGeometry(bigger, sizeChanged: true, deadline: DispatchTime.now().uptimeNanoseconds + 30_000_000_000, fenceSource: context)
        try await RemoteLayerPaneSessionTests.until {
            helper.messages.contains { if case .geometry(let geometry) = $0 { geometry.width == bigger.width } else { false } }
        }
        let sent = helper.messages.compactMap { if case .geometry(let geometry) = $0 { geometry } else { nil } }
        #expect(sent.last?.fence == nil)
        #expect(context.made.isEmpty)
        // Nothing reached the other process's port.
        var status = mach_port_status_t()
        var count = mach_msg_type_number_t(MemoryLayout<mach_port_status_t>.size / MemoryLayout<integer_t>.size)
        let read = withUnsafeMutablePointer(to: &status) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                mach_port_get_attributes(mach_task_self_, receive, MACH_PORT_RECEIVE_STATUS, $0, &count)
            }
        }
        #expect(read == KERN_SUCCESS)
        #expect(status.mps_msgcount == 0)
        session.close()
        window.close()
    }

    @Test func aCanvasKeepsThePicturesTopLeftAtThePanesWhateverSizeTheHelperDrew() async throws {
        let launcher = RemoteLayerPaneSessionTests.StandInLauncher()
        let (session, helper, window) = try await RemoteLayerPaneSessionTests.running(launcher)
        let view = session.view
        let width = view.bounds.width, height = view.bounds.height
        // The helper's window is a 2560 x 1440 canvas with its view at the top left: the canvas's top goes to the pane's.
        helper.send(.resized(.init(width: width, height: height - 50, canvasWidth: 2560, canvasHeight: 1440)))
        try await RemoteLayerPaneSessionTests.until { view.picturePosition == CGPoint(x: 0, y: height - 1440) }
        // Any size drawn later, larger or smaller than the pane, leaves it there: only the pane's own height moves it.
        helper.send(.resized(.init(width: width, height: height + 90, canvasWidth: 2560, canvasHeight: 1440)))
        helper.send(.resized(.init(width: width, height: height - 10, fence: 4, canvasWidth: 2560, canvasHeight: 1440)))
        // The comparison switch shows which size came last: the drawn view's bottom at the pane's bottom.
        view.pinsPictureTop = false
        try await RemoteLayerPaneSessionTests.until { view.picturePosition == CGPoint(x: 0, y: height - 10 - 1440) }
        view.pinsPictureTop = true
        #expect(view.picturePosition == CGPoint(x: 0, y: height - 1440))
        // The helper ends: no canvas until the next one reports its own.
        view.show(contextID: 0)
        view.show(contextID: 77)
        #expect(view.picturePosition == .zero)
        window.close()
    }

    @Test func aPictureOfTheOldSizeKeepsTheHelpersContentWhereItWas() async throws {
        let launcher = RemoteLayerPaneSessionTests.StandInLauncher()
        let (session, helper, window) = try await RemoteLayerPaneSessionTests.running(launcher)
        let view = session.view
        let height = view.bounds.height
        // The pane grew 50 points taller and the helper's picture is still the old size: its top stays at the pane's
        // top (the gap is at the bottom), instead of the content dropping 50 points and jumping back.
        helper.send(.resized(.init(width: view.bounds.width, height: height - 50, fence: nil)))
        try await RemoteLayerPaneSessionTests.until { view.picturePosition == CGPoint(x: 0, y: 50) }
        // The picture caught up.
        helper.send(.resized(.init(width: view.bounds.width, height: height, fence: nil)))
        try await RemoteLayerPaneSessionTests.until { view.picturePosition == .zero }
        // A fenced resize places the picture for its new size at once, and a late answer to an older size is not placed.
        view.expectPicture(width: view.bounds.width, height: height - 20, fence: 3)
        #expect(view.picturePosition == CGPoint(x: 0, y: 20))
        view.pictureResized(width: view.bounds.width, height: height - 80, fence: 2, canvasHeight: nil)
        view.pictureResized(width: view.bounds.width, height: height - 80, fence: nil, canvasHeight: nil)
        #expect(view.picturePosition == CGPoint(x: 0, y: 20))
        view.pictureResized(width: view.bounds.width, height: height - 20, fence: 3, canvasHeight: nil)
        #expect(view.picturePosition == CGPoint(x: 0, y: 20))
        // A fence the helper let go (or a size sent without one): its picture of that size comes without a fence, and
        // is placed.
        view.expectPicture(width: view.bounds.width, height: height - 30, fence: 4)
        #expect(view.picturePosition == CGPoint(x: 0, y: 30))
        helper.send(.fenceReleased(.init(fence: 4)))
        helper.send(.resized(.init(width: view.bounds.width, height: height - 40, fence: nil)))
        try await RemoteLayerPaneSessionTests.until { view.picturePosition == CGPoint(x: 0, y: 40) }
        // The comparison switch puts it back at the pane's bottom, as before.
        view.pinsPictureTop = false
        #expect(view.picturePosition == .zero)
        window.close()
    }

    @Test func aHelperWithoutAFenceServiceGetsPlainSizes() async throws {
        let launcher = RemoteLayerPaneSessionTests.StandInLauncher()
        let (session, helper, window) = try await RemoteLayerPaneSessionTests.running(launcher)
        let context = StandInContext()
        let view = session.view
        // cmux places a helper's canvas by its top left: the hello says so, and a helper without a canvas ignores it.
        #expect(view.hello()?.canvas == true)
        // A picture awaited for an earlier fenced size (from a helper run that had fences) ...
        let height = view.bounds.height
        view.expectPicture(width: view.bounds.width, height: height - 20, fence: 3)
        var bigger = try #require(view.hello()).geometry
        bigger.height += 30
        session.sendGeometry(bigger, sizeChanged: true, fenceSource: context)
        try await RemoteLayerPaneSessionTests.until { helper.messages.contains { if case .geometry = $0 { true } else { false } } }
        #expect(context.made.isEmpty)
        #expect(session.report["fences"] as? Bool == false)
        // ... is not awaited after a size sent without a fence: the plain picture that follows is placed.
        helper.send(.resized(.init(width: view.bounds.width, height: height - 40, fence: nil)))
        try await RemoteLayerPaneSessionTests.until { view.picturePosition == CGPoint(x: 0, y: 40) }
        window.close()
    }
}
