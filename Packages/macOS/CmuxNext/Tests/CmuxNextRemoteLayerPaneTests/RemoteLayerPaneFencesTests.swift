import AppKit
@testable import CmuxNextRemoteLayerPane
import CmuxNextWakeupsTestSupport
import CmuxRemoteLayerWire
import Darwin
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

    /// The helper's end, in this process: the real inbox behind the real outbox.
    static func helperEnd() throws -> (RemoteLayerFenceInbox, RemoteLayerFenceOutbox) {
        let inbox = try #require(RemoteLayerFenceInbox(sender: getpid()))
        return (inbox, try #require(RemoteLayerFenceOutbox(service: inbox.name)))
    }

    @Test func everyNewSizeGetsAFenceAtOnceWithoutWaitingForTheHelper() throws {
        let (inbox, outbox) = try Self.helperEnd()
        let fences = RemoteLayerPaneFences(sink: outbox, answers: RemoteLayerFenceAnswers(), clock: ManualClock())
        let context = StandInContext()
        // Three frames of a live resize before the helper draws once: cmux sends each its fence and never blocks.
        #expect(fences.fence(from: context) == 1)
        #expect(fences.fence(from: context) == 2)
        #expect(fences.fence(from: context) == 3)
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
        #expect(fences.fence(from: context) == 1)
        // No answer within the limit: every frame cmux holds is shown, and later sizes go without a fence.
        try await clock.waitForSleeper()
        clock.advance(by: RemoteLayerPaneFences.limit)
        try await RemoteLayerPaneSessionTests.until { context.invalidations == 1 }
        #expect(fences.missed == 1)
        #expect(fences.fence(from: context) == nil)
        // The helper answers late, while the resize goes on: still no fence, so it never holds cmux's window again
        // during this resize.
        answers.answered(1)
        #expect(fences.fence(from: context) == nil)
        #expect(context.made.count == 1)
        // The resize ended (the size held still): fences again.
        try await clock.waitForSleeper()
        clock.advance(by: RemoteLayerPaneFences.settle)
        try await RemoteLayerPaneSessionTests.until { fences.settled }
        #expect(fences.fence(from: context) == 2)
        #expect(fences.missed == nil)
        _ = inbox
    }

    @Test func aHelperStillBehindWhenTheResizeEndsGetsNoFence() async throws {
        let (inbox, outbox) = try Self.helperEnd()
        let clock = ManualClock()
        let answers = RemoteLayerFenceAnswers()
        let fences = RemoteLayerPaneFences(sink: outbox, answers: answers, clock: clock)
        let context = StandInContext()
        #expect(fences.fence(from: context) == 1)
        try await clock.waitForSleeper()
        clock.advance(by: RemoteLayerPaneFences.limit)
        try await RemoteLayerPaneSessionTests.until { fences.missed == 1 }
        try await clock.waitForSleeper()
        clock.advance(by: RemoteLayerPaneFences.settle)
        try await RemoteLayerPaneSessionTests.until { fences.settled }
        // Settled, but fence 1 is still unanswered (the helper hangs): no fence.
        #expect(fences.fence(from: context) == nil)
        #expect(fences.settled == false)
        _ = inbox
    }

    @Test func aPaneThatMovesToAnotherWindowReleasesTheOldWindowsFrame() throws {
        let (inbox, outbox) = try Self.helperEnd()
        let fences = RemoteLayerPaneFences(sink: outbox, answers: RemoteLayerFenceAnswers(), clock: ManualClock())
        let first = StandInContext(), second = StandInContext()
        #expect(fences.fence(from: first) == 1)
        // Fence 1 is still out when the pane's next size comes from another window: the first window stops holding.
        #expect(fences.fence(from: second) == 2)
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
        #expect(fences.fence(from: context) == 1)
        #expect(fences.fence(from: context) == 2)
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
        #expect(fences.fence(from: context) == 1)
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
        #expect(fences.fence(from: context) == 1)
        answers.answered(1)
        try await clock.waitForSleeper()
        clock.advance(by: RemoteLayerPaneFences.limit)
        // Nothing left out: no new deadline, nothing released.
        try await Task.sleep(for: .milliseconds(20)) // test: proves no deadline fires once every fence is answered
        #expect(context.invalidations == 0)
        #expect(fences.missed == nil)
        #expect(fences.fence(from: context) == 2)
        _ = inbox
    }

    @Test func aGoneHelperGetsNoFenceAndHoldsNothing() throws {
        var inbox = RemoteLayerFenceInbox(sender: getpid())
        let name = try #require(inbox?.name)
        let outbox = try #require(RemoteLayerFenceOutbox(service: name))
        inbox = nil
        let fences = RemoteLayerPaneFences(sink: outbox, answers: RemoteLayerFenceAnswers(), clock: ManualClock())
        let context = StandInContext()
        #expect(fences.fence(from: context) == nil)
        var refs: mach_port_urefs_t = 0
        let made = try #require(context.made.first)
        mach_port_get_refs(mach_task_self_, made, MACH_PORT_RIGHT_SEND, &refs)
        #expect(refs == 0)  // the fence was released at once, so the window's commit is not held for it
        fences.end()
        #expect(context.invalidations == 0)
    }

    @Test func aSessionSendsFencedSizesToAHelperThatNamesAFenceServiceAndPlacesItsPicture() async throws {
        let launcher = RemoteLayerPaneSessionTests.StandInLauncher()
        let session = RemoteLayerPaneSession(source: RemoteLayerPaneSessionTests.source, launcher: launcher)
        let window = RemoteLayerPaneSessionTests.host(session)
        try await RemoteLayerPaneSessionTests.until { launcher.helpers.count == 1 }
        let helper = try #require(launcher.helpers.first)
        try await RemoteLayerPaneSessionTests.until { helper.messages.contains { $0.type == "hello" } }
        let inbox = try #require(RemoteLayerFenceInbox(sender: getpid()))
        helper.send(.ready(.init(pid: 42, name: "Stand In", fenceService: inbox.name)))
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
        session.sendGeometry(bigger, sizeChanged: true, fenceSource: context)
        try await RemoteLayerPaneSessionTests.until { geometries().count == 1 }
        #expect(geometries().last?.fence == 1)
        #expect(inbox.take(through: 1).map(\.number) == [1])
        helper.send(.resized(.init(width: bigger.width, height: bigger.height, fence: 1)))
        try await RemoteLayerPaneSessionTests.until { (session.report["fences_answered"] as? Int) == 1 }
        var moved = bigger
        moved.screenX += 10
        session.sendGeometry(moved, sizeChanged: false, fenceSource: context)
        try await RemoteLayerPaneSessionTests.until { geometries().count == 2 }
        #expect(geometries().last?.fence == nil)
        // Resizing in step turned off for a comparison: a new size goes without a fence.
        session.resizing.inStep = false
        var taller = moved
        taller.height += 25
        session.sendGeometry(taller, sizeChanged: true, fenceSource: context)
        try await RemoteLayerPaneSessionTests.until { geometries().count == 3 }
        #expect(geometries().last?.fence == nil)
        #expect(context.made.count == 1)
        #expect(session.report["fences"] as? Bool == true)
        // The helper ends: nothing stays held for it.
        session.close()
        #expect(context.invalidations == 0)  // fence 1 was answered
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
        view.pictureResized(width: view.bounds.width, height: height - 80, fence: 2)
        view.pictureResized(width: view.bounds.width, height: height - 80, fence: nil)
        #expect(view.picturePosition == CGPoint(x: 0, y: 20))
        view.pictureResized(width: view.bounds.width, height: height - 20, fence: 3)
        #expect(view.picturePosition == CGPoint(x: 0, y: 20))
        // The comparison switch puts it back at the pane's bottom, as before.
        view.pinsPictureTop = false
        #expect(view.picturePosition == .zero)
        window.close()
    }

    @Test func aHelperWithoutAFenceServiceGetsPlainSizes() async throws {
        let launcher = RemoteLayerPaneSessionTests.StandInLauncher()
        let (session, helper, window) = try await RemoteLayerPaneSessionTests.running(launcher)
        let context = StandInContext()
        var bigger = try #require(session.view.hello()).geometry
        bigger.height += 30
        session.sendGeometry(bigger, sizeChanged: true, fenceSource: context)
        try await RemoteLayerPaneSessionTests.until { helper.messages.contains { if case .geometry = $0 { true } else { false } } }
        #expect(context.made.isEmpty)
        #expect(session.report["fences"] as? Bool == false)
        window.close()
    }
}
