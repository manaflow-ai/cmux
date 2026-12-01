@testable import CmuxNextDesign
import Testing

/// `ResizeStepTimes` measures a phase inside another on one shared value: `ShellWindow.setFrame` measures the step,
/// and the layout root's `layout()`, which runs inside that `setFrame`, measures its screens' fit. As a `mutating`
/// method holding the shared value for the whole body, the inner measure was a second modification inside the first: a
/// Swift exclusivity trap ("Fatal access conflict detected") on the first live resize of a DEV build (other Mac,
/// 9f6ea72a, the first corner drag of resize_hitch).
@MainActor
@Suite(.serialized) struct ResizeStepTimesTests {
    static var shared = ResizeStepTimes()

    /// The fix: a phase takes its start with no access held, and records in one short write after its work, so the
    /// root's record inside `setFrame`'s never overlaps it. The red is this suite at the commit before (the nested
    /// closure-taking `measure`, which trapped).
    @Test func aMeasureInsideAnotherOnTheSameValueRecordsBoth() {
        Self.shared.reset()
        // The shape of setFrame (outer) and the root's layout inside it (inner), on one shared value.
        let outer = ResizeStepTimes.start()
        let inner = ResizeStepTimes.start()
        _ = (0..<100).reduce(0, +)
        Self.shared.record("inner", since: inner)
        Self.shared.record("outer", since: outer)
        let report = Self.shared.report()
        #expect(report["outer"]?["steps"] as? Int == 1)
        #expect(report["inner"]?["steps"] as? Int == 1)
        #expect((report["outer"]?["max_ms"] as? Double ?? 0) >= (report["inner"]?["max_ms"] as? Double ?? 0),
                "the outer step contains the inner one")
    }

    /// The parts of a step (each pane's layout, the sidebar, the overlay sync) are measured only in a live resize: out
    /// of one nothing is recorded and the phase's name is never built.
    @Test func aPartIsRecordedOnlyInALiveResize() {
        ResizeStepTimes.live.reset()
        var named = 0
        ResizeStepTimes.recordLive({ named += 1; return "pane_content.none" }(), since: ResizeStepTimes.startIfLive(false))
        ResizeStepTimes.recordLive({ named += 1; return "pane_content.none" }(), since: ResizeStepTimes.startIfLive(nil))
        #expect(named == 0)
        #expect(ResizeStepTimes.live.report().isEmpty)
        ResizeStepTimes.recordLive("pane_content.none", since: ResizeStepTimes.startIfLive(true))
        #expect(ResizeStepTimes.live.report()["pane_content.none"]?["steps"] as? Int == 1)
        ResizeStepTimes.live.reset()
    }

    /// Lever 4e: the CEF host runs the message pump work CEF asked for at the start of each resize step, before its
    /// layout (`CEFMessagePump.runIfDueAtStep`). The hook runs at every step, timed or not, once the step is open (its
    /// time is the step's); not for a call that is no step. A step begun and a pane laid out inside the pass (a CEF
    /// callback that reached cmux's views mid-step) are counted on the pass's line (`nested=`), never hooked again.
    @Test func aStepHookRunsAtEveryStepAndCountsWhatRunsInsideAPass() {
        ResizeStepTimes.live.reset()
        ResizeStepLog.reset()
        defer {
            ResizeStepTimes.live.stepWillLayOut = nil
            ResizeStepTimes.recordingOverride = nil
            ResizeStepLog.reset()
            ResizeStepTimes.live.reset()
        }
        var hooked: [ResizeStepTimes.StepKind] = []
        var openAtHook: [Bool] = []
        ResizeStepTimes.live.stepWillLayOut = { kind in
            hooked.append(kind)
            openAtHook.append(ResizeStepLog.step != nil)
        }
        ResizeStepTimes.recordingOverride = false
        #expect(ResizeStepTimes.beginStep(.window) == nil, "untimed: no start")
        #expect(hooked == [.window], "an untimed step is hooked too (a Release build nobody streams)")
        ResizeStepTimes.recordingOverride = true
        #expect(ResizeStepTimes.beginStep(.divider) != nil)
        #expect(hooked == [.window, .divider])
        #expect(openAtHook == [false, true], "a timed step is open when its hook runs")
        _ = ResizeStepTimes.beginStep(.divider, if: false)
        #expect(hooked.count == 2, "no step, no hook")

        let before = ResizeStepTimes.live.nestedInPass
        ResizeStepTimes.pass("cef_pump") {
            _ = ResizeStepTimes.beginStep(.window)
            ResizeStepTimes.recordLive("pane_layout", since: ResizeStepTimes.start())
            return " ran=1"
        }
        #expect(hooked.count == 2, "a step inside a pass is not hooked")
        #expect(ResizeStepTimes.live.nestedInPass - before == 2, "the step and the pane's layout inside the pass")
        #expect(ResizeStepTimes.live.report()["cef_pump"]?["steps"] as? Int == 1, "the pass is a phase of the step")
        ResizeStepTimes.pass("cef_pump") { nil }
        #expect(ResizeStepTimes.live.report()["cef_pump"]?["steps"] as? Int == 1,
                "a pass with nothing to do writes no line")
    }

    /// Page-sync arm A: a window step's end-of-layout hook (``ResizeStepTimes/stepDidLayOut``, where the CEF host runs
    /// the pump's due work) runs once per step, after the frame change and the layout inside it gave each page its
    /// size, timed or not; never outside a live resize, never for a step inside a pass.
    @Test func aWindowStepRunsItsEndHookOnceAfterItsLayout() {
        ResizeStepTimes.live.reset()
        ResizeStepLog.reset()
        defer {
            ResizeStepTimes.live.stepDidLayOut = nil
            ResizeStepTimes.recordingOverride = nil
            ResizeStepLog.reset()
            ResizeStepTimes.live.reset()
        }
        var events: [String] = []
        ResizeStepTimes.live.stepDidLayOut = { kind in events.append("end.\(kind.rawValue)") }
        for timed in [false, true] {
            ResizeStepTimes.recordingOverride = timed
            ResizeStepTimes.windowStep(live: true, input: nil, detail: "") { events.append("layout") }
        }
        #expect(events == ["layout", "end.window", "layout", "end.window"],
                "each window step's end hook runs once, after its layout, timed or not: \(events)")
        #expect(ResizeStepTimes.live.report()["set_frame"]?["steps"] as? Int == 1, "the timed step's frame change")

        events = []
        ResizeStepTimes.windowStep(live: false, input: nil, detail: "") { events.append("layout") }
        #expect(events == ["layout"], "a frame change out of a live resize is no step")

        ResizeStepTimes.pass("cef_pump") {
            ResizeStepTimes.windowStep(live: true, input: nil, detail: "") { events.append("layout") }
            return nil
        }
        #expect(events == ["layout", "layout"], "a step inside a pass ran the end hook: \(events)")
    }

    /// A divider drag's step is its frame tick and what its turn lays out until the commit: a pane laid out in it is
    /// timed with no live resize, under `divider.`, and the step ends after the commit. With steps not timed (a Release
    /// build nobody streams) no step begins and its condition is never read.
    @Test func aDividerStepTimesItsPartsUntilItsCommit() {
        ResizeStepTimes.live.reset()
        ResizeStepLog.reset()
        defer { ResizeStepTimes.recordingOverride = nil; ResizeStepLog.reset(); ResizeStepTimes.live.reset() }
        ResizeStepTimes.recordingOverride = false
        var read = 0
        #expect(ResizeStepTimes.beginStep(.divider, if: { read += 1; return true }()) == nil)
        #expect(read == 0)
        #expect(ResizeStepTimes.startIfLive(false) == nil)

        ResizeStepTimes.recordingOverride = true
        let tick = ResizeStepTimes.beginStep(.divider)
        #expect(tick != nil)
        // A pane's layout inside the tick, the tick, then the commit observer's two marks.
        ResizeStepTimes.recordLive("pane_layout", since: ResizeStepTimes.startIfLive(false))
        ResizeStepTimes.recordLive("tick", since: tick)
        ResizeStepLog.precommit()
        ResizeStepLog.committed(.beforeWaiting)
        #expect(ResizeStepLog.step == nil)
        #expect(ResizeStepTimes.startIfLive(false) == nil, "after its commit nothing more is part of the step")
        let report = ResizeStepTimes.live.report()
        for phase in ["divider.pane_layout", "divider.tick", "divider.step_precommit", "divider.step_commit"] {
            #expect(report[phase]?["steps"] as? Int == 1, "\(phase)")
        }
        #expect(report["pane_layout"] == nil, "a divider step's parts are not the window's")
    }
}
