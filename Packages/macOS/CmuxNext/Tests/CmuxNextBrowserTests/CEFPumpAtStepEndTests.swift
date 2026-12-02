import CmuxNextWakeups
import Foundation
import Testing
@testable import CmuxNextBrowser

/// Page-sync arm A (`CMUX_NEXT_CEF_PUMP_AT_STEP_END=1`): in a window live resize an in-tree page's frame at its new
/// size waited for the message pump's next pass behind cmux's steps (approach 3's sample of an in-tree drag: all 17
/// samples of the page compositor's BeginMainFrame, DoComposite and frame metadata ran from `CEFMessagePump.fire`
/// between steps, none inside one; the page's slot frame came 46 ms after its pane at p50 and 169 ms at p95). The pump
/// now also runs, once, at the end of each window step's layout, when each page has its new size and before the step's
/// commit: the work CEF already asked for, never re-entrantly, never in a loop, never waiting for anything.
@MainActor
@Suite struct CEFPumpAtStepEndTests {
    typealias Box = CEFPumpAtStepTests.Box

    @Test func aStepsEndRunsTheWorkCEFAskedForOnce() {
        let box = Box()
        let rig = CEFPumpAtStepTests.rig(box)
        rig.pump.request(milliseconds: 0)  // a page resize posted its compositor's work; the timer did not fire
        #expect(rig.pump.runIfDueAtStepEnd() == " ran=1", "the step ended, the work CEF asked for left to the timer")
        #expect(box.runs == 1)
        #expect(rig.pump.runIfDueAtStepEnd() == nil, "nothing is due after the pass")
        #expect(box.runs == 1)
        #expect(rig.pump.stats.stepEndRuns == 1)
        #expect(rig.pump.stats.stepEndNotDue == 1)
    }

    @Test func workAskedForLaterWaitsForItsDeadline() {
        let box = Box()
        let rig = CEFPumpAtStepTests.rig(box)
        rig.pump.request(milliseconds: 10)
        #expect(rig.pump.runIfDueAtStepEnd() == nil, "CEF asked for work in 10 ms, not now")
        #expect(box.runs == 0)
        rig.clock.seconds += 0.011
        #expect(rig.pump.runIfDueAtStepEnd() == " ran=1")
        #expect(box.runs == 1)
    }

    /// The page's compositor work comes from Chromium's threads (its begin-frame from the GPU process, the renderer's
    /// acks): an immediate request still on its way to the main run loop is due.
    @Test func anImmediateRequestOnItsWayFromAChromiumThreadIsDue() {
        let box = Box()
        let rig = CEFPumpAtStepTests.rig(box)
        rig.gate.immediatePosted()
        #expect(rig.pump.runIfDueAtStepEnd() == " ran=1 in_flight=1")
        #expect(box.runs == 1)
        rig.gate.immediateDelivered()
        #expect(rig.pump.runIfDueAtStepEnd() == nil)
    }

    /// A step that ends inside a pass (a CEF callback that resized the window) runs nothing: CefDoMessageLoopWork is
    /// not re-entrant.
    @Test func aStepsEndInsideAPassRunsNothing() {
        let box = Box()
        let rig = CEFPumpAtStepTests.rig(box) { box.inner.append(box.pump?.runIfDueAtStepEnd()) }
        let skipped = rig.pump.stats.stepEndSkippedInPass  // the rig's start pass reached a step's end too
        rig.pump.request(milliseconds: 0)
        rig.timer.fire()
        #expect(box.runs == 1)
        #expect(box.inner == [nil], "a step's end inside the pass ran a pass of its own")
        #expect(rig.pump.stats.stepEndSkippedInPass == skipped + 1)
    }

    /// One pass, never a loop: work the pass makes CEF ask for again (the page's next frame) goes to the timer, and the
    /// step's end returns.
    @Test func aStepsEndRunsOnePassAndLeavesNewWorkToTheTimer() throws {
        let box = Box()
        let rig = CEFPumpAtStepTests.rig(box) { box.pump?.request(milliseconds: 0) }
        rig.pump.request(milliseconds: 0)
        #expect(rig.pump.runIfDueAtStepEnd() == " ran=1")
        #expect(box.runs == 1, "the step's end ran \(box.runs) passes")
        #expect(try #require(rig.timer.armed) == 0, "the work asked for in the pass is left to the timer, at once")
        rig.timer.fire()
        #expect(box.runs == 2)
    }

    @Test func aStoppedPumpRunsNothing() {
        let box = Box()
        let rig = CEFPumpAtStepTests.rig(box)
        rig.pump.request(milliseconds: 0)
        rig.pump.stop()
        #expect(rig.pump.runIfDueAtStepEnd() == nil)
        #expect(box.runs == 0)
    }

    /// The step's end is not a step's start: with the steps-only knob a timer pass held for the next step still waits
    /// for that step (the end runs it only when it is due by itself).
    @Test func aStepsEndDoesNotStartAStep() {
        let box = Box()
        let rig = CEFPumpAtStepTests.rig(box, onlyAtSteps: true)
        rig.pump.request(milliseconds: 0)
        #expect(rig.pump.runIfDueAtStepEnd() == " ran=1")
        rig.pump.request(milliseconds: 0)
        rig.timer.fire()
        #expect(box.runs == 2, "the timer's pass waited for a step that the step's end never began")
    }
}
