import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextLayout
@testable import CmuxNextTerminal
import CmuxNextTestSupport
import Foundation
import GhosttyNextKit
import Testing

/// A zoom (Cmd-Shift-Enter) keeps the zoomed terminal's last whole picture until the motion's end, never the program's
/// half-drawn screen (Aziz, 2026-12-01: "the terminal disappears briefly towards the end of the full screen transition
/// ... should keep terminal alive until the very end of the transition").
///
/// The program gets the zoomed grid while the pane grows. A program that repaints its screen at a new grid clears it
/// first and draws it again later (an agent's TUI renders between the two). Before, the frame presenter showed each
/// frame Ghostty drew of the new size: the cleared screen showed at once, and the zoomed pane was empty until the
/// repaint, near the motion's end (on cmux15: from 62 ms after the zoom's first frame for 63 ms with a 40 ms repaint, and
/// past the motion's end with a 300 ms one). Now a frame of the new size only (`GHOSTTY_HOST_FRAME_READY`) waits while the
/// pane moves (``TerminalFramePresenter/ridesCommitMotion(_:)``); the program's whole picture at its grid
/// (`READY_PROGRAM`) or the motion's end shows it.
///
/// p1 | p2 (``TerminalKeyResizeFrameTests/PaneScreen``), each program answering each new grid with a cleared screen and
/// nothing more: its repaint never comes, so every frame of the new size is of the size only. The zoom of p2 is stepped
/// frame by frame, each frame a refresh of wall-clock time, so the PTY's answer is parsed and drawn in the motion.
@MainActor @Suite(.serialized, .closesItsWindows, .timeLimit(.minutes(1)),
                  .enabled(if: ["CMUX_TEST_REQUIRE_GUI", "CMUX_CI_DISPLAY_ROUTED"].contains { ProcessInfo.processInfo.environment[$0] == "1" }))
struct TerminalCommitMotionRepaintHoldTests {
    typealias Frames = TerminalKeyResizeFrameTests

    /// The rig's screen with `pane` alone on it, zoomed.
    static func zoomed(_ pane: PaneID) -> [LayoutScreen] {
        [LayoutScreen(id: "s", name: "s", layout: .columns([LayoutColumn(id: "c0", width: 1, root: .leaf(pane))]), zoomed: true)]
    }

    /// The program's answer to a new grid: its screen cleared, its repaint still to come.
    nonisolated static let clears = Data("\u{1B}[H\u{1B}[2J".utf8)

    @Test func aZoomedTerminalWhoseProgramClearsItsScreenKeepsItsLastPictureToTheMotionsEnd() async throws {
        let rig = try await Frames.PaneScreen(announcesGrids: true) { _, _ in Self.clears }
        defer { rig.close() }
        rig.root.context.commitMotionOverride = true
        await Frames.settle(rig)
        let screen = try #require(rig.root.screenViews.values.first, "SETUP: the rig's screen has no view")
        let p2 = rig.sessions[1].surfaceView
        let before = p2.bounds.size
        let presenter = TerminalFramePresenter.forWindow(rig.window)
        let holdsBefore = presenter.stats.motionHolds
        var sizeOnly: [String] = []
        presenter.presentingHook = { [unowned screen] view, state in
            guard view === p2, state == GHOSTTY_HOST_FRAME_READY, PaneCommitMotionTests.inFlight(screen) else { return }
            sizeOnly.append("\(Frames.text(view.bounds.size)) -> \(Frames.text(view.frameOwnership.inFlight ?? .zero))")
        }
        defer { presenter.presentingHook = nil }

        rig.model.apply(screens: Self.zoomed("p2"))
        rig.root.syncWithModel()
        _ = await Frames.stepFrame(rig)
        try #require(PaneCommitMotionTests.inFlight(screen), "SETUP: the zoom showed in one frame (no motion)")
        var frames = 1
        while PaneCommitMotionTests.inFlight(screen), frames < 240 {
            _ = await Frames.stepFrame(rig)
            await Frames.refreshOfTime()
            frames += 1
        }
        try #require(!PaneCommitMotionTests.inFlight(screen), "SETUP: the zoom's motion ran \(frames) frames and did not end")
        try #require(presenter.stats.motionHolds > holdsBefore,
                     "SETUP: no frame of p2's new size waited in the motion (the program's answer was not drawn while the pane moved)")
        #expect(sizeOnly.isEmpty,
                "the zoom showed p2's cleared screen (a frame of its new size only) in its motion \(sizeOnly.count) times: \(sizeOnly.prefix(6))")

        // At the motion's end the new size shows, the program's repaint or not: the hold never outlives the motion.
        let shown = await Frames.commits(rig, seconds: 2) { _ in p2.bounds.width > before.width + 1 }
        #expect(shown, "p2 kept its size before the zoom, \(Frames.text(p2.bounds.size)), after the motion ended")
    }
}
