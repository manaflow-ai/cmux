import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextLayout
@testable import CmuxNextTerminal
import CmuxNextTestSupport
import Foundation
import GhosttyNextKit
import IOSurface
import Testing

/// A new terminal's first picture has its layer's size, also when its pane's next layout is asked ahead in the turn
/// that gives the terminal its first size.
///
/// Seen on a loaded Mac as two splits that ran into one main turn: the first split's new pane was on screen at the
/// first split's height, its new terminal had not shown a frame, and the second split's turn asked every resized
/// terminal for its next size ahead (``TerminalHostView/drawAheadOfFollow(nextHostSize:keyPress:)``). A terminal that
/// shows a frame keeps the frame of that size for its window's commit. One that shows nothing keeps nothing: Ghostty
/// shows its first frame itself, at the size it has then. So the new terminal's first picture was drawn for the height
/// after the second split and showed in the layer of the first, until the second split showed.
///
/// The row is that seam alone, in a window that draws: a new terminal joins a pane, and in the same turn its next size
/// is asked ahead as a split's turn asks it. No layout follows, so a first picture of the size asked ahead would stay.
/// The two splits themselves, with a split's wait off and on, are counted on a built app (the per-frame trace of
/// `debug.motion`), not here: the wait's length is read once per process.
///
/// The terminal's first frame is drawn and shown on Ghostty's own threads, so on a loaded Mac it can show before the
/// turn here asks the next size (2 runs of 4 on a test Mac, 2026-12-08, stopped at a set-up line that required the
/// other order). The row judges whichever order ran, by the same rule: a terminal that already shows a frame keeps it
/// for its commit, so its picture has its layer's size then too. A failure's message says which order ran.
@MainActor @Suite(.serialized, .closesItsWindows, .timeLimit(.minutes(1)),
                  .enabled(if: ["CMUX_TEST_REQUIRE_GUI", "CMUX_CI_DISPLAY_ROUTED"].contains { ProcessInfo.processInfo.environment[$0] == "1" },
                           "needs a display (cmux-ci run --display)"))
struct TerminalFirstPictureFitsItsLayerTests {
    typealias Frames = TerminalKeyResizeFrameTests

    /// From the turn that gives a new terminal its first size and asks its next size ahead, no commit shows the
    /// terminal's picture at another pixel size than its layer's: 40 commits from its first picture on.
    @Test func aNewTerminalsFirstPictureHasItsLayersSizeWhenItsNextSizeIsAskedAhead() async throws {
        let rig = try await Frames.PaneScreen(axis: .vertical)
        defer { rig.close() }
        await Frames.settle(rig)

        // A new terminal in p2's pane, as a split's new pane gets one: nothing of it shows in this turn, unless its
        // first frame came while the turn ran (`shownFirst`).
        let io = ScriptedTerminalIO()
        defer { io.finish() }
        let session = TerminalSession(io: io)
        let terminal = session.surfaceView
        try #require(terminal.surface != nil, "SETUP: libghostty created no surface")
        let content = try #require(rig.provider.views["p2"], "SETUP: p2 has no content")
        _ = content.show(session.view)
        content.layoutSubtreeIfNeeded() // sync-layout: the attach's own layout pass
        let host = session.view
        try #require(terminal.bounds.width >= 40 && terminal.bounds.height >= 40, "SETUP: the new terminal has no size (\(terminal.bounds.size))")
        let shownFirst = terminal.presentedFrame != nil || terminal.hostFrame(present: false) != GHOSTTY_HOST_FRAME_NONE

        // The same turn: half its pane's height is asked ahead, as the second split's turn asks it.
        let next = CGSize(width: host.bounds.width, height: (host.bounds.height / 2).rounded())
        host.drawAheadOfFollow(nextHostSize: next, keyPress: false)
        try #require(terminal.frameOwnership.pendingAhead != nil, "SETUP: the new terminal took no size to draw ahead")

        var wrong: [String] = []
        var pictures = 0
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while pictures < 40, ContinuousClock.now < deadline {
            await Frames.commit()
            guard let layer = terminal.layer, let picture = terminal.presentedFrame else { continue }
            pictures += 1
            let scale = layer.contentsScale
            let width = Int((layer.bounds.width * scale).rounded()), height = Int((layer.bounds.height * scale).rounded())
            if picture.width != width || picture.height != height {
                wrong.append("\(pictures): \(picture.width)x\(picture.height) px in a \(width)x\(height) px layer")
            }
        }
        try #require(pictures > 0, "the new terminal showed no frame in 10 s")
        #expect(wrong.isEmpty,
                "the new terminal's picture had another size than its layer in \(wrong.count) of \(pictures) commits (commit: picture, layer): \(wrong.prefix(6)); its first frame \(shownFirst ? "showed before" : "had not shown when") its next size was asked")
    }
}
