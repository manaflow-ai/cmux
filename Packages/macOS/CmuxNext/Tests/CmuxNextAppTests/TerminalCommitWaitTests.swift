import AppKit
@testable import CmuxNextApp
@testable import CmuxNextLayout
@testable import CmuxNextTerminal
import CmuxNextTestSupport
import Foundation
import Testing

/// The one wait that a split, a close, a zoom or an unzoom has for a terminal: the frame tick at which Ghostty's own
/// frame of the terminal's new size is drawn, and at most one tick after the first
/// (``TerminalHostView/commitReportTicks``). It is for cmux's own renderer, never for the terminal's program, and it is
/// a question asked once at each frame tick: nothing on the main thread waits.
///
/// p1 | p2 (``TerminalKeyResizeFrameTests/PaneScreen``), as ``TerminalCommitMotionFrameTests`` steps it. The renderer's
/// answer is the test's (``TerminalFrameOwnership/aheadDrawnForTests``).
@MainActor @Suite(.serialized, .closesItsWindows, .timeLimit(.minutes(1)),
                  .enabled(if: ["CMUX_TEST_REQUIRE_GUI", "CMUX_CI_DISPLAY_ROUTED"].contains { ProcessInfo.processInfo.environment[$0] == "1" },
                           "needs a display (cmux-ci run --display)"))
struct TerminalCommitWaitTests {
    typealias Motions = TerminalCommitMotionFrameTests

    /// A terminal whose renderer never draws the frame of its new size cannot hold a change: the change shows at its
    /// second frame tick, never later, with the terminal's report, and the ticks that waited did no more than ask (no
    /// main-thread wait: each took under half a 60 Hz frame of main-thread time).
    @Test(arguments: [TerminalCommitMotionFrameTests.Act.zoom, .close])
    func aRendererThatNeverDrawsHoldsAChangeOneTickAndNoLonger(act: Motions.Act) async throws {
        try #require(TerminalHostView.commitReportTicks == 2, "the wait's bound is \(TerminalHostView.commitReportTicks) frame ticks, not 2")
        let rig = try await Motions.rig()
        defer { rig.close() }
        let terminal = rig.sessions[act.terminal].surfaceView
        let host = try #require(terminal.superview as? TerminalHostView, "SETUP: the terminal's surface has no host")
        terminal.frameOwnership.aheadDrawnForTests = false
        let waits = host.commitWait.waits
        let motion = try await Motions.run(rig, to: act.screens, terminal: act.terminal)
        #expect(motion.waited == 1, "the \(act) showed \(motion.waited) frame ticks after its first, not 1")
        #expect(host.commitWait.waits - waits == 1, "the \(act) counted \(host.commitWait.waits - waits) waiting ticks, not 1")
        #expect(host.commitWait.report == nil, "the terminal still owes a report after its change showed")
        let slowest = motion.tickMs.dropLast().max() ?? 0
        #expect(slowest < 8, "a frame tick that waited for the terminal's frame took \(slowest) ms of main-thread time: \(motion.tickMs)")
    }

    /// A terminal whose frame is drawn by the first frame tick does not wait: the change shows at that tick.
    @Test(arguments: [TerminalCommitMotionFrameTests.Act.zoom, .close])
    func aRendererThatHasDrawnDoesNotHoldAChange(act: Motions.Act) async throws {
        let rig = try await Motions.rig()
        defer { rig.close() }
        let terminal = rig.sessions[act.terminal].surfaceView
        let host = try #require(terminal.superview as? TerminalHostView, "SETUP: the terminal's surface has no host")
        terminal.frameOwnership.aheadDrawnForTests = true
        let waits = host.commitWait.waits
        let motion = try await Motions.run(rig, to: act.screens, terminal: act.terminal)
        #expect(motion.waited == 0, "the \(act) showed \(motion.waited) frame ticks after its first with its terminal's frame drawn")
        #expect(host.commitWait.waits == waits, "the \(act) counted \(host.commitWait.waits - waits) waiting ticks with its terminal's frame drawn")
    }
}
