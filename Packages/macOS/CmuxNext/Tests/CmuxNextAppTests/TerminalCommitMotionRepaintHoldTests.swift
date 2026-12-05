import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextCompat
@testable import CmuxNextLayout
@testable import CmuxNextTerminal
import CmuxNextTestSupport
import Foundation
import GhosttyNextKit
import IOSurface
import Testing

/// A zoom (Cmd-Shift-Enter) or an unzoom keeps the terminal on screen to the motion's end, never the screen its program
/// erased to repaint at the new grid (Aziz, 2026-12-01, a zoomed Claude Code: "the terminal disappears briefly towards the
/// end of the full screen transition ... should keep terminal alive until the very end of the transition").
///
/// The terminal has its final size from the motion's first frame. Its grid went to the program only once that size's
/// frame showed (``TerminalSurfaceView`` `frameDidLand()`, 62 ms into a zoom on a fleet host), and a program that erases its
/// screen at a new grid and repaints it later (Claude Code: `ESC [2J ESC [3J ESC [H`, then its transcript) showed the
/// zoomed pane empty from then to its repaint, near the motion's end. Now the grid goes with the size asked of Ghostty at
/// the motion's begin, as a key resize's does (RESIZE P0 11), and a frame of the new size only waits for the program's
/// whole picture or the motion's end (``TerminalFramePresenter/ridesCommitMotion(_:)``).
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

    /// A program that answers each new grid, once armed, as Claude Code starts to: the screen and the scrollback erased,
    /// the cursor home; its repaint never comes.
    nonisolated final class Eraser: Sendable {
        private let armed = Mutex(false)

        func arm() { armed.withLock { $0 = true } }

        func answer() -> Data { armed.withLock { $0 } ? Data("\u{1B}[2J\u{1B}[3J\u{1B}[H".utf8) : Data() }
    }

    /// What p2 showed in one motion.
    struct Motion {
        /// The grid p2's PTY had last been sent when p2's first frame of its new size presented (in the motion or at its
        /// end); nil: none presented.
        var gridAtFirstPresent: TerminalGridSize??
        /// p2's frames of its new size only (`GHOSTTY_HOST_FRAME_READY`) that presented in the motion, within the hold's
        /// bound (``inBound(_:since:)``).
        var sizeOnly: [String] = []
        /// The grids p2's PTY got while the pane moved.
        var gridsSent = 0
        /// The share of p2's on-screen frame that has text, at each step of the motion within the hold's bound
        /// (``ink(_:)``).
        var ink: [Double] = []
        /// Steps of the motion past the hold's bound: not judged.
        var late = 0
    }

    /// Whether `presenter`'s hold of a size asked at or after refresh `start` still applies: its bound
    /// (``TerminalFramePresenter/commitMotionHoldTicks``) counts the display's refreshes, and a motion stepped here
    /// spends more wall-clock time than its own, so on a slow or loaded host it can outlast the bound, past which the
    /// frame of the size shows by design.
    static func inBound(_ presenter: TerminalFramePresenter, since start: UInt64) -> Bool {
        presenter.currentEpoch &- start < TerminalFramePresenter.commitMotionHoldTicks
    }

    /// Whether `screen`'s split, close, zoom or unzoom motion runs: its own clock, which ends it (``PaneCommitMotion``
    /// `finish()`). Core Animation drops the layers' moves on wall-clock time, so a stepped motion can have none left
    /// while its time still runs.
    static func moves(_ screen: ScreenContentView) -> Bool { screen.zoomDim.motion.inFlight }

    /// Applies `screens` with the commit motion on and steps it to its end, recording p2's presents and on-screen frames,
    /// then waits for p2's new size to show.
    static func run(_ rig: Frames.PaneScreen, to screens: [LayoutScreen]) async throws -> Motion {
        let screen = try #require(rig.root.screenViews.values.first, "SETUP: the rig's screen has no view")
        let p2 = rig.sessions[1].surfaceView
        let owner = try #require(rig.sessions[1].io as? AnnouncingTerminalIO, "SETUP: p2's IO does not record its reports")
        let presenter = TerminalFramePresenter.forWindow(rig.window)
        let before = p2.bounds.size
        var motion = Motion()
        // p2's request comes in the motion's first frame, at or after this refresh.
        let start = presenter.currentEpoch
        presenter.presentingHook = { [unowned screen, unowned presenter] view, state in
            guard view === p2, let asked = view.frameOwnership.inFlight, asked != before else { return }
            if motion.gridAtFirstPresent == nil { motion.gridAtFirstPresent = .some(owner.reports.withLock { $0.last?.grid }) }
            guard state == GHOSTTY_HOST_FRAME_READY, Self.moves(screen), Self.inBound(presenter, since: start) else { return }
            motion.sizeOnly.append("\(Frames.text(view.bounds.size)) -> \(Frames.text(asked))")
        }
        defer { presenter.presentingHook = nil }

        let sentBefore = owner.reports.withLock { $0.count }
        rig.model.apply(screens: screens)
        rig.root.syncWithModel()
        _ = await Frames.stepFrame(rig)
        try #require(Self.moves(screen), "SETUP: the change showed in one frame (no motion)")
        var frames = 1
        while Self.moves(screen), frames < 240 {
            if let ink = ink(p2.presentedFrame) {
                if Self.inBound(presenter, since: start) { motion.ink.append(ink) } else { motion.late += 1 }
            }
            _ = await Frames.stepFrame(rig)
            await Frames.refreshOfTime()
            frames += 1
        }
        try #require(!Self.moves(screen), "SETUP: the motion ran \(frames) frames and did not end")
        motion.gridsSent = owner.reports.withLock { $0.count } - sentBefore
        // The hold ends with the motion: the new size shows at the next refreshes, repaint or not.
        let shown = await Frames.commits(rig, seconds: 2) { _ in p2.bounds.size != before && Frames.showsItsOwnFrame(rig.sessions[1]) }
        try #require(shown, "p2 kept its size before the change, \(Frames.text(p2.bounds.size)), after the motion ended")
        return motion
    }

    /// p1 | p2 with the commit motion on, each terminal's PTY announcing its grids; `redraws`: the program's answer.
    static func rig(redraws: (@Sendable (_ cols: Int, _ rows: Int) -> Data)? = nil) async throws -> Frames.PaneScreen {
        let rig = try await Frames.PaneScreen(announcesGrids: true, redraws: redraws)
        rig.root.context.commitMotionOverride = true
        await Frames.settle(rig)
        return rig
    }

    /// The share of `frame`'s pixels (every 4th in each direction) that are not its most common colour (the terminal's
    /// background): text. Nil: no frame.
    static func ink(_ frame: IOSurface?) -> Double? {
        guard let frame, frame.bytesPerElement == 4, frame.width > 8, frame.height > 8 else { return nil }
        frame.lock(options: .readOnly, seed: nil)
        defer { frame.unlock(options: .readOnly, seed: nil) }
        let base = frame.baseAddress
        var pixels: [UInt32] = []
        for y in stride(from: 0, to: frame.height, by: 4) {
            for x in stride(from: 0, to: frame.width, by: 4) {
                pixels.append(base.load(fromByteOffset: y * frame.bytesPerRow + x * 4, as: UInt32.self))
            }
        }
        var counts: [UInt32: Int] = [:]
        for pixel in pixels { counts[pixel, default: 0] += 1 }
        guard let background = counts.max(by: { $0.value < $1.value })?.key else { return nil }
        func channel(_ pixel: UInt32, _ shift: UInt32) -> Int { Int((pixel >> shift) & 0xFF) }
        let text = pixels.count { pixel in
            [0, 8, 16, 24].reduce(0) { $0 + abs(channel(pixel, $1) - channel(background, $1)) } > 48
        }
        return Double(text) / Double(pixels.count)
    }

    /// The new grid reaches the program before the new size shows, in a zoom and in an unzoom: before, it went only once
    /// that size's frame had presented, so a program's repaint at it always came after the frame. A program that prints
    /// nothing keeps its last picture to the motion's end too: no frame of the size only shows while the pane moves.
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
        let sent = try #require(motion.gridAtFirstPresent, "SETUP: no frame of p2's new size presented")
        #expect(sent == after,
                "p2's first frame of its new size presented while its PTY had \(Frames.text(sent)), not its new grid \(Frames.text(after)) (\(Frames.text(before)) before the \(zoom ? "zoom" : "unzoom")): the program repainted only after the frame showed")
        #expect(motion.sizeOnly.isEmpty,
                "the \(zoom ? "zoom" : "unzoom") showed p2's frame of its new size only in its motion \(motion.sizeOnly.count) times: \(motion.sizeOnly.prefix(6))")
    }

    /// A program that erases its screen at each new grid and has not repainted (Claude Code on the primary screen, or a
    /// full-screen program on the alternate one) keeps its last whole picture on screen to the zoom's end, and the new size
    /// shows then, repaint or not (``run(_:to:)``).
    @Test(arguments: [false, true])
    func aZoomedTerminalWhoseProgramErasesItsScreenStaysOnScreenToTheMotionsEnd(alternate: Bool) async throws {
        let program = Eraser()
        let rig = try await Self.rig { _, _ in program.answer() }
        defer { rig.close() }
        let p2 = rig.sessions[1].surfaceView
        let lines = Array(repeating: String(repeating: "y", count: 40), count: 80).joined(separator: "\r\n")
        for (io, session) in zip(rig.ios, rig.sessions) {
            let grid = try #require(session.surfaceView.fittedGrid, "SETUP: a terminal fits no grid")
            io.send(.output(alternate ? TerminalResizeProgramHoldTests.ring(cols: grid.columns, rows: grid.rows) : Data(("\r\n" + lines).utf8)))
        }
        let screenShown = await Frames.commits(rig, seconds: 2) { _ in p2.lane?.showsAlternateScreen == alternate }
        try #require(screenShown, "SETUP: p2's program is not on the \(alternate ? "alternate" : "primary") screen")
        await Frames.settle(rig)
        program.arm()
        let inkBefore = try #require(Self.ink(p2.presentedFrame), "SETUP: p2 shows no frame")
        try #require(inkBefore > 0.005, "SETUP: p2's picture has no text (\(inkBefore))")

        let motion = try await Self.run(rig, to: Self.zoomed("p2"))
        // Its erase came while the pane moved: its PTY got the zoomed grid then, with the fix or without it.
        try #require(motion.gridsSent > 0, "SETUP: p2's PTY got no grid while the pane moved")
        try #require(motion.ink.count >= 8,
                     "SETUP: only \(motion.ink.count) of the zoom's steps came within the hold's bound of \(TerminalFramePresenter.commitMotionHoldTicks) refreshes (\(motion.late) after it): this host steps the motion too slowly to judge")
        let blank = motion.ink.enumerated().filter { $0.element < inkBefore * 0.25 }
        #expect(blank.isEmpty,
                "p2 showed an empty terminal in \(blank.count) of the zoom's \(motion.ink.count) frames (text \(blank.prefix(6).map { "frame \($0.offset + 1): \($0.element)" }), \(inkBefore) before the zoom)")
        #expect(motion.sizeOnly.isEmpty,
                "the zoom showed p2's erased screen (a frame of its new size only) in its motion \(motion.sizeOnly.count) times: \(motion.sizeOnly.prefix(6))")
    }
}
