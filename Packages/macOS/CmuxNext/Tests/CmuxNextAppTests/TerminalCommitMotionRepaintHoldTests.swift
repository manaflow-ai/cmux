import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextLayout
@testable import CmuxNextTerminal
import CmuxNextTestSupport
import Foundation
import GhosttyNextKit
import Testing

/// A zoom (Cmd-Shift-Enter) or an unzoom keeps the terminal's picture whole to the motion's end, never the screen its
/// program cleared to repaint at the new grid (Aziz, 2026-12-01: "the terminal disappears briefly towards the end of the
/// full screen transition ... should keep terminal alive until the very end of the transition").
///
/// The terminal has its final size from the motion's first frame. Its grid went to the program only once that size's
/// frame showed (``TerminalSurfaceView`` `frameDidLand()`, 62 ms into a zoom on cmux15), so a program that clears its
/// screen at a new grid and repaints it later showed the zoomed pane empty from then to its repaint, near the motion's
/// end. Now the grid goes with the size asked of Ghostty at the motion's begin, as a key resize's does (RESIZE P0 11): a
/// program that repaints before Ghostty's first frame of the new size is whole in it. On a program-drawn screen (the
/// alternate screen) a frame of the new size only waits for the program's whole picture or the motion's end
/// (``TerminalFramePresenter/holdsForCommitMotion(_:)``); a shell's primary screen shows Ghostty's reflow at once.
///
/// p1 | p2 (``TerminalKeyResizeFrameTests/PaneScreen``). Each motion is stepped frame by frame, each frame a refresh of
/// wall-clock time, so the PTY's answers are parsed and drawn in the motion.
@MainActor @Suite(.serialized, .closesItsWindows, .timeLimit(.minutes(1)),
                  .enabled(if: ["CMUX_TEST_REQUIRE_GUI", "CMUX_CI_DISPLAY_ROUTED"].contains { ProcessInfo.processInfo.environment[$0] == "1" }))
struct TerminalCommitMotionRepaintHoldTests {
    typealias Frames = TerminalKeyResizeFrameTests

    /// The rig's screen with `pane` alone on it, zoomed.
    static func zoomed(_ pane: PaneID) -> [LayoutScreen] {
        [LayoutScreen(id: "s", name: "s", layout: .columns([LayoutColumn(id: "c0", width: 1, root: .leaf(pane))]), zoomed: true)]
    }

    /// The rig's screen as it starts: p1 | p2.
    static let unzoomed = [LayoutScreen(id: "s", name: "s", layout: .columns([
        LayoutColumn(id: "c0", width: 1, root: .split("x", axis: .horizontal, ratio: 0.5, a: .leaf("p1"), b: .leaf("p2"))),
    ]))]

    /// What p2's frames did in one motion.
    struct Motion {
        /// The grid p2's PTY had last been sent when p2's first frame of its new size presented in the motion; nil: none
        /// presented in it.
        var gridAtFirstPresent: TerminalGridSize??
        /// p2's frames of its new size only (`GHOSTTY_HOST_FRAME_READY`) that presented in the motion.
        var sizeOnly: [String] = []
        /// Whether Ghostty had drawn a frame of p2's new size only at some step of the motion.
        var drewSizeOnly = false
    }

    /// Applies `screens` with the commit motion on and steps it to its end, recording p2's presents.
    static func run(_ rig: Frames.PaneScreen, to screens: [LayoutScreen]) async throws -> Motion {
        let screen = try #require(rig.root.screenViews.values.first, "SETUP: the rig's screen has no view")
        let p2 = rig.sessions[1].surfaceView
        let owner = try #require(rig.sessions[1].io as? AnnouncingTerminalIO, "SETUP: p2's IO does not record its reports")
        let presenter = TerminalFramePresenter.forWindow(rig.window)
        var motion = Motion()
        presenter.presentingHook = { [unowned screen] view, state in
            guard view === p2, PaneCommitMotionTests.inFlight(screen), let asked = view.frameOwnership.inFlight,
                  asked != view.bounds.size else { return }
            if motion.gridAtFirstPresent == nil { motion.gridAtFirstPresent = .some(owner.reports.withLock { $0.last?.grid }) }
            if state == GHOSTTY_HOST_FRAME_READY { motion.sizeOnly.append("\(Frames.text(view.bounds.size)) -> \(Frames.text(asked))") }
        }
        defer { presenter.presentingHook = nil }

        rig.model.apply(screens: screens)
        rig.root.syncWithModel()
        _ = await Frames.stepFrame(rig)
        try #require(PaneCommitMotionTests.inFlight(screen), "SETUP: the change showed in one frame (no motion)")
        var frames = 1
        while PaneCommitMotionTests.inFlight(screen), frames < 240 {
            if p2.frameOwnership.inFlight != nil, p2.hostFrame(present: false) == GHOSTTY_HOST_FRAME_READY { motion.drewSizeOnly = true }
            _ = await Frames.stepFrame(rig)
            await Frames.refreshOfTime()
            frames += 1
        }
        try #require(!PaneCommitMotionTests.inFlight(screen), "SETUP: the motion ran \(frames) frames and did not end")
        return motion
    }

    /// p1 | p2 with the commit motion on, each terminal's PTY announcing its grids; `redraws`: the program's answer.
    static func rig(redraws: (@Sendable (_ cols: Int, _ rows: Int) -> Data)? = nil) async throws -> Frames.PaneScreen {
        let rig = try await Frames.PaneScreen(announcesGrids: true, redraws: redraws)
        rig.root.context.commitMotionOverride = true
        await Frames.settle(rig)
        return rig
    }

    /// The new grid reaches the program before the new size shows, in a zoom and in an unzoom: on the base it went
    /// only once that size's frame had presented, so a program's repaint at it always came after the frame.
    @Test(arguments: [true, false])
    func theProgramGetsItsNewGridBeforeItsNewSizeShows(zoom: Bool) async throws {
        let rig = try await Self.rig()
        defer { rig.close() }
        let p2 = rig.sessions[1].surfaceView
        if !zoom {
            _ = try await Self.run(rig, to: Self.zoomed("p2"))
            await Frames.settle(rig)
        }
        let before = try #require(p2.fittedGrid, "SETUP: p2 fits no grid")
        let motion = try await Self.run(rig, to: zoom ? Self.zoomed("p2") : Self.unzoomed)
        await Frames.settle(rig)
        let after = try #require(p2.fittedGrid, "SETUP: p2 fits no grid after the motion")
        try #require(after != before, "SETUP: p2's grid stayed \(Frames.text(before)) through the \(zoom ? "zoom" : "unzoom")")
        let sent = try #require(motion.gridAtFirstPresent, "SETUP: no frame of p2's new size presented in the motion")
        #expect(sent == after,
                "p2's first frame of its new size presented while its PTY had \(Frames.text(sent)), not its new grid \(Frames.text(after)) (\(Frames.text(before)) before the \(zoom ? "zoom" : "unzoom")): the program repainted only after the frame showed")
        // A shell's screen is Ghostty's reflow, right in the first frame (T-KEYS 3): it does not wait for the motion's end.
        #expect(!motion.sizeOnly.isEmpty, "p2's primary screen waited for the motion's end: no frame of its new size only presented in it")
    }

    /// A full-screen program (the alternate screen) that clears its screen at a new grid and has not repainted keeps its
    /// last whole picture to the motion's end, and the new size shows then, repaint or not.
    @Test func aZoomedFullScreenProgramKeepsItsLastPictureToTheMotionsEnd() async throws {
        let program = TerminalResizeProgramHoldTests.RingProgram(redraws: false)
        // Its answer to each new grid: the screen cleared, its repaint still to come.
        let rig = try await Self.rig { _, _ in Data("\u{1B}[H\u{1B}[2J".utf8) }
        defer { rig.close() }
        for (io, session) in zip(rig.ios, rig.sessions) {
            let grid = try #require(session.surfaceView.fittedGrid, "SETUP: a terminal fits no grid")
            io.send(.output(program.first(cols: grid.columns, rows: grid.rows)))
        }
        let p2 = rig.sessions[1].surfaceView
        let alternate = await Frames.commits(rig, seconds: 2) { _ in p2.lane?.showsAlternateScreen == true }
        try #require(alternate, "SETUP: p2's program did not enter the alternate screen")
        await Frames.settle(rig)
        let before = p2.bounds.size

        let motion = try await Self.run(rig, to: Self.zoomed("p2"))
        try #require(motion.drewSizeOnly, "SETUP: Ghostty drew no frame of p2's new size only in the motion")
        #expect(motion.sizeOnly.isEmpty,
                "the zoom showed p2's cleared screen (a frame of its new size only) in its motion \(motion.sizeOnly.count) times: \(motion.sizeOnly.prefix(6))")
        // The hold never outlives the motion.
        let shown = await Frames.commits(rig, seconds: 2) { _ in p2.bounds.width > before.width + 1 }
        #expect(shown, "p2 kept its size before the zoom, \(Frames.text(p2.bounds.size)), after the motion ended")
    }
}
