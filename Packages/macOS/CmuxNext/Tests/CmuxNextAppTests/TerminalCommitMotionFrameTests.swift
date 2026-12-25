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

/// A split, a close, a zoom (Cmd-Shift-Enter) or an unzoom changes a terminal in the frame that changes its pane.
///
/// Aziz, 2026-12-07 (a film of seven splits and five closes in a column of shells): "make it atomic with the pane
/// resizing and introduction of new panes ... terminal change should be instant", then: "it should be atomic for
/// terminal without making us lose frames, and in full screen mode where we don't control the way the terminal
/// responds to the frame and scroll we let them size themselves, since waiting depends on the program". Two rules:
/// - What cmux draws (the primary screen: a shell, its scrollback, a program's scrolling output) is Ghostty's reflow
///   at the new grid. Its frame presents with the terminal's new bounds in the commit that begins the motion, so no
///   frame of the motion shows the terminal at another size than its pane's.
/// - What the program draws (the alternate screen: vim, htop, a full-screen TUI; or a program that erases and repaints
///   the primary screen at each new grid, as an inline agent TUI does) is the program's. It hears its new grid at the
///   motion's begin, the terminal's layer has its new size from the motion's first frame with what the program had
///   drawn, and each thing the program draws after it shows as it comes. No frame is held and no output waits for it.
///
/// cmux#72678 had held every terminal's frame of its new size to the program's whole picture, the motion's end or 36
/// refreshes (for the report of 2026-12-01, a zoomed Claude Code that showed its erased screen near the zoom's end). A
/// shell then kept its old picture at its old size for 4 to 6 frames of a split or a close and the whole of a zoom.
/// That hold is gone for every terminal but one case, a zoom over a program that was seen to erase its primary screen
/// at a new grid: there the terminal keeps its last picture for the program's repaint, to the zoom's end at most
/// (``TerminalFramePresenter/keepsForRepaint(_:of:age:)``). The first size change over such a program, and each split
/// and close over it, show its erased screen until its repaint.
///
/// p1 | p2 (``TerminalKeyResizeFrameTests/PaneScreen``). Each motion is stepped frame by frame, each frame a refresh of
/// wall-clock time, so the PTY's answers are parsed and drawn in the motion. The tests read the terminal's own layer.
/// The rig's PTY owner announces each grid and sends no snapshot of its own reflow, as the daemon does: from the
/// announcement on its terminal shows its lines cut or padded, not reflowed. So the reflow is judged in the frame
/// that presents with the terminal's new bounds, which Ghostty draws before any announcement.
/// In an unzoom the pane's last picture shows over that layer while the pane's clip closes (`PaneCommitMotion`
/// `closeOver`): these tests do not judge that picture, only whether it covers the terminal (``Motion/uncovered``).
@MainActor @Suite(.serialized, .closesItsWindows, .timeLimit(.minutes(1)),
                  .enabled(if: ["CMUX_TEST_REQUIRE_GUI", "CMUX_CI_DISPLAY_ROUTED"].contains { ProcessInfo.processInfo.environment[$0] == "1" },
                           "needs a display (cmux-ci run --display)"))
struct TerminalCommitMotionFrameTests {
    typealias Frames = TerminalKeyResizeFrameTests

    /// The rig's screen with `pane` alone on it, zoomed.
    static func zoomed(_ pane: PaneID) -> [LayoutScreen] {
        [LayoutScreen(id: "s", name: "s", layout: .columns([LayoutColumn(id: "c0", width: 1, root: .leaf(pane))]), zoomed: true)]
    }

    /// The rig's screen as it starts: p1 | p2.
    static let unzoomed = [LayoutScreen(id: "s", name: "s", layout: .columns([
        LayoutColumn(id: "c0", width: 1, root: .split("x", axis: .horizontal, ratio: 0.5, a: .leaf("p1"), b: .leaf("p2"))),
    ]))]

    /// p1 alone: p2 closed (and, from it, ``unzoomed`` is a split that brings p2 back).
    static let closed = [LayoutScreen(id: "s", name: "s", layout: .columns([LayoutColumn(id: "c0", width: 1, root: .leaf("p1"))]))]

    /// A program in the rig's terminals. Once armed it answers each new grid with `now` at once and, `later.delay` ms
    /// after it, sends `later.output` to the terminals it was armed for.
    nonisolated final class Program: Sendable {
        typealias Output = @Sendable (_ cols: Int, _ rows: Int) -> Data
        private let armed = Mutex(false)
        private let ios = Mutex<[ScriptedTerminalIO]>([])
        private let now: Output
        private let later: (delay: Int, output: Output)?

        init(now: @escaping Output = { _, _ in Data() }, later: (delay: Int, output: Output)? = nil) {
            self.now = now
            self.later = later
        }

        func arm(for terminals: [ScriptedTerminalIO]) {
            ios.withLock { $0 = terminals }
            armed.withLock { $0 = true }
        }

        func answer(cols: Int, rows: Int) -> Data {
            guard armed.withLock({ $0 }) else { return Data() }
            if let later {
                Task.detached { [self] in
                    try? await Task.sleep(for: .milliseconds(later.delay))
                    let output = later.output(cols, rows)
                    for io in ios.withLock({ $0 }) { io.send(.output(output)) }
                }
            }
            return now(cols, rows)
        }

        /// As Claude Code starts its answer to a new grid: the screen and the scrollback erased, the cursor home.
        static let erase: Output = { _, _ in Data("\u{1B}[2J\u{1B}[3J\u{1B}[H".utf8) }

        /// The whole screen painted from the cursor home, as Claude Code's transcript.
        static let paint: Output = { cols, rows in
            Data(("\u{1B}[H" + (0..<rows).map { "\u{1B}[\($0 + 1);1H" + String(repeating: "z", count: max(1, cols - 1)) }.joined()).utf8)
        }
    }

    /// What one terminal showed in one motion.
    struct Motion {
        /// The grid the terminal's PTY had last been sent when its first frame of its new size presented (in the motion
        /// or at its end); nil: none presented.
        var gridAtFirstPresent: TerminalGridSize??
        /// The terminal's frames of its new size only (`GHOSTTY_HOST_FRAME_READY`: what it showed before, at the new
        /// size) that presented while the pane moved.
        var sizeOnly = 0
        /// The grids the terminal's PTY got while the pane moved.
        var gridsSent = 0
        /// The share of the terminal's on-screen frame that has text, at each step of the motion (``ink(_:columns:)``).
        var ink: [Double] = []
        /// ``ink`` at the steps at which the terminal's own layer showed (``uncovered``): what a person saw of it.
        var inkShown: [Double] = []
        /// The steps of the motion at which the terminal's own layer showed: no last picture of an unzoom covered it
        /// (``isUnderLastPicture(_:in:)``).
        var uncovered = 0
        /// That share in three bands of the width (``reflowBands(_:)``) of the terminal's first frame of its new size, read
        /// in the pass that made it the layer's contents with the terminal's new bounds (``TerminalFramePresenter``
        /// `presentedHook`): the picture the motion's first frame shows.
        var firstBands: (left: Double, widened: Double, narrowed: Double)?
        /// The steps of the motion, from its first frame, at which the terminal did not show a frame of its pane's final
        /// size in bounds of that size ("step: bounds, wanted").
        var notAtItsSize: [String] = []
        /// The steps of the motion.
        var steps = 0
        /// The terminal's last line of text at each step of the motion.
        var tails: [String] = []
        /// The frame ticks the change waited for its terminals' frames before its motion began.
        var waited = 0
        /// The main-thread time of each frame tick from the change to the one that showed it (its step and layout, ms).
        var tickMs: [Double] = []
    }

    /// The last line of `session`'s viewport that has text.
    static func tail(_ session: TerminalSession) -> String {
        let lines = (session.surfaceView.viewportText() ?? "").split(whereSeparator: \.isNewline)
        return lines.last { !$0.allSatisfy(\.isWhitespace) }.map(String.init) ?? ""
    }

    /// The first line of `session`'s viewport.
    static func head(_ session: TerminalSession) -> String {
        (session.surfaceView.viewportText() ?? "").split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    }

    /// Whether `session` shows ``Program/paint`` at the grid it fits now: its first row is that grid's, a column short.
    static func showsPaint(_ session: TerminalSession) -> Bool {
        guard let grid = session.surfaceView.fittedGrid else { return false }
        return head(session).trimmingCharacters(in: .whitespaces) == String(repeating: "z", count: max(1, grid.columns - 1))
    }

    /// Whether an unzoom's last picture covers `terminal` now: the picture is up, and the live layer that the motion
    /// hid under it (`PaneCommitMotion` `closeOver`) holds the terminal's layer.
    static func isUnderLastPicture(_ terminal: NSView, in screen: ScreenContentView) -> Bool {
        let motion = screen.zoomDim.motion
        guard motion.lastFrame != nil, let hidden = motion.hiddenUnzoomContent?.layer, hidden.opacity == 0 else { return false }
        var layer = terminal.layer
        while let current = layer {
            if current === hidden { return true }
            layer = current.superlayer
        }
        return false
    }

    /// Whether `screen`'s split, close, zoom or unzoom motion runs: its own clock, which ends it (``PaneCommitMotion``
    /// `finish()`). Core Animation drops the layers' moves on wall-clock time, so a stepped motion can have none left
    /// while its time still runs.
    static func moves(_ screen: ScreenContentView) -> Bool { screen.zoomDim.motion.inFlight }

    /// Applies `screens` with the commit motion on and steps it to its end, recording the presents and on-screen frames
    /// of the terminal `index` (p2 unless said), then waits for its new size to show.
    static func run(_ rig: Frames.PaneScreen, to screens: [LayoutScreen], terminal index: Int = 1) async throws -> Motion {
        let screen = try #require(rig.root.screenViews.values.first, "SETUP: the rig's screen has no view")
        let session = rig.sessions[index]
        let terminal = session.surfaceView
        let owner = try #require(session.io as? AnnouncingTerminalIO, "SETUP: the terminal's IO does not record its reports")
        let presenter = TerminalFramePresenter.forWindow(rig.window)
        let before = terminal.bounds.size
        var motion = Motion()
        presenter.presentingHook = { [unowned screen] view, state in
            guard view === terminal, let asked = view.frameOwnership.inFlight, asked != before else { return }
            if motion.gridAtFirstPresent == nil { motion.gridAtFirstPresent = .some(owner.reports.withLock { $0.last?.grid }) }
            if state == GHOSTTY_HOST_FRAME_READY, Self.moves(screen) { motion.sizeOnly += 1 }
        }
        presenter.presentedHook = { view in
            guard view === terminal, motion.firstBands == nil, view.bounds.size != before else { return }
            motion.firstBands = reflowBands(view.presentedFrame)
        }
        defer { (presenter.presentingHook, presenter.presentedHook) = (nil, nil) }

        let sentBefore = owner.reports.withLock { $0.count }
        rig.model.apply(screens: screens)
        rig.root.syncWithModel()
        motion.tickMs.append(await Frames.stepFrame(rig).ms)
        // The change shows once its terminals' frames are drawn, at most ``TerminalHostView/commitReportTicks`` later.
        while !Self.moves(screen), motion.waited <= TerminalHostView.commitReportTicks {
            await Frames.refreshOfTime()
            motion.tickMs.append(await Frames.stepFrame(rig).ms)
            motion.waited += 1
        }
        try #require(Self.moves(screen), "SETUP: the change showed with no motion")
        var frames = 1
        while Self.moves(screen), frames < 240 {
            motion.steps += 1
            if terminal.bounds.size != terminal.frameOwnership.wanted?.size ?? terminal.bounds.size || !Frames.showsItsOwnFrame(session) {
                motion.notAtItsSize.append("\(frames): \(Frames.text(terminal.bounds.size)), \(terminal.frameOwnership.wanted.map { Frames.text($0.size) } ?? "-")")
            }
            motion.tails.append(Self.tail(session))
            let covered = Self.isUnderLastPicture(terminal, in: screen)
            if !covered { motion.uncovered += 1 }
            if let ink = ink(terminal.presentedFrame) {
                motion.ink.append(ink)
                if !covered { motion.inkShown.append(ink) }
            }
            _ = await Frames.stepFrame(rig)
            await Frames.refreshOfTime()
            frames += 1
        }
        try #require(!Self.moves(screen), "SETUP: the motion ran \(frames) frames and did not end")
        motion.gridsSent = owner.reports.withLock { $0.count } - sentBefore
        let shown = await Frames.commits(rig, seconds: 2) { _ in terminal.bounds.size != before && Frames.showsItsOwnFrame(session) }
        try #require(shown, "the terminal kept its size before the change, \(Frames.text(terminal.bounds.size)), after the motion ended")
        return motion
    }

    /// p1 | p2 with the commit motion on, each terminal's PTY announcing its grids; `program`: what runs in them.
    static func rig(_ program: Program? = nil) async throws -> Frames.PaneScreen {
        var redraws: Program.Output?
        if let program { redraws = { cols, rows in program.answer(cols: cols, rows: rows) } }
        let rig = try await Frames.PaneScreen(announcesGrids: true, redraws: redraws)
        rig.root.context.commitMotionOverride = true
        await Frames.settle(rig)
        return rig
    }

    /// The share of `frame`'s pixels (every 4th in each direction) in the `columns` part of its width that are not its
    /// most common colour (the terminal's background): text. Nil: no frame.
    static func ink(_ frame: IOSurface?, columns: ClosedRange<Double> = 0...1) -> Double? {
        guard let frame, frame.bytesPerElement == 4, frame.width > 8, frame.height > 8 else { return nil }
        frame.lock(options: .readOnly, seed: nil)
        defer { frame.unlock(options: .readOnly, seed: nil) }
        let base = frame.baseAddress
        let xs = Array(stride(from: 0, to: frame.width, by: 4))
        var pixels: [UInt32] = []
        for y in stride(from: 0, to: frame.height, by: 4) {
            for x in xs { pixels.append(base.load(fromByteOffset: y * frame.bytesPerRow + x * 4, as: UInt32.self)) }
        }
        var counts: [UInt32: Int] = [:]
        for pixel in pixels { counts[pixel, default: 0] += 1 }
        guard let background = counts.max(by: { $0.value < $1.value })?.key else { return nil }
        func channel(_ pixel: UInt32, _ shift: UInt32) -> Int { Int((pixel >> shift) & 0xFF) }
        let from = Int(Double(xs.count) * columns.lowerBound)
        let band = from..<max(from + 1, Int(Double(xs.count) * columns.upperBound))
        var (text, judged) = (0, 0)
        for (index, pixel) in pixels.enumerated() where band.contains(index % xs.count) {
            judged += 1
            if [0, 8, 16, 24].reduce(0, { $0 + abs(channel(pixel, $1) - channel(background, $1)) }) > 48 { text += 1 }
        }
        return judged > 0 ? Double(text) / Double(judged) : nil
    }

    /// Fills each terminal with 80 lines of text one and a half times as long as its grid is wide now (N columns). At N
    /// columns each line is a full row and a half row; at 2N columns it is one row that ends at three quarters of the
    /// width. So Ghostty's reflow at the other width is another picture than the old one cut or padded.
    static func fillWithLongLines(_ rig: Frames.PaneScreen) async throws {
        for (io, session) in zip(rig.ios, rig.sessions) {
            let grid = try #require(session.surfaceView.fittedGrid, "SETUP: a terminal fits no grid")
            let line = String(repeating: "y", count: grid.columns * 3 / 2)
            io.send(.output(Data(("\r\n" + Array(repeating: line, count: 80).joined(separator: "\r\n")).utf8)))
        }
        await Frames.settle(rig)
    }

    /// The text in three bands of `frame`'s width (``fillWithLongLines(_:)``): `left` (10 to 40%: text in every row at
    /// each width), `widened` (55 to 70%: text in every row once the terminal is 2N columns wide and reflowed, none in
    /// the N-column picture padded) and `narrowed` (60 to 90%: text in every second row once it is N columns wide and
    /// reflowed, in every row of the 2N-column picture cut).
    static func reflowBands(_ frame: IOSurface?) -> (left: Double, widened: Double, narrowed: Double)? {
        guard let left = ink(frame, columns: 0.1...0.4), let widened = ink(frame, columns: 0.55...0.7),
              let narrowed = ink(frame, columns: 0.6...0.9) else { return nil }
        return (left, widened, narrowed)
    }

    /// What moves a terminal's pane.
    enum Act: String, CaseIterable, CustomTestStringConvertible {
        case zoom, unzoom, close, split
        var testDescription: String { rawValue }
        /// The terminal whose size the act changes and that the test reads: p2 in a zoom, p1 beside a close or a split.
        var terminal: Int { self == .zoom || self == .unzoom ? 1 : 0 }
        /// Whether the act makes that terminal wider.
        var widens: Bool { self == .zoom || self == .close }
        /// The rig's screen after the act.
        var screens: [LayoutScreen] {
            switch self {
            case .zoom: TerminalCommitMotionFrameTests.zoomed("p2")
            case .close: TerminalCommitMotionFrameTests.closed
            case .unzoom, .split: TerminalCommitMotionFrameTests.unzoomed
            }
        }
    }

    /// Brings `rig` to where `act` starts (an unzoom starts zoomed, a split starts with p2 closed).
    static func setUp(_ act: Act, on rig: Frames.PaneScreen) async throws {
        switch act {
        case .zoom, .close: break
        case .unzoom: _ = try await run(rig, to: zoomed("p2"))
        case .split: _ = try await run(rig, to: closed, terminal: 0)
        }
        await Frames.settle(rig)
    }

    /// A shell's terminal (the primary screen, a program that prints nothing at a new grid) shows its new size with
    /// Ghostty's reflow at it from the first frame of each motion: no step of the motion shows it at another size than
    /// its pane's, and the first step's picture is the text reflowed, not the old picture cut or padded. The change
    /// waits at most ``TerminalHostView/commitReportTicks`` frame ticks for that frame, and its PTY gets one grid for the
    /// motion, the final one. Red before: every step of the motion kept the old size.
    @Test(arguments: Act.allCases)
    func aShellsTerminalChangesInTheFrameThatMovesItsPane(act: Act) async throws {
        let rig = try await Self.rig()
        defer { rig.close() }
        let session = rig.sessions[act.terminal]
        try await Self.fillWithLongLines(rig)
        try await Self.setUp(act, on: rig)
        let inkBefore = try #require(Self.ink(session.surfaceView.presentedFrame), "SETUP: the terminal shows no frame")
        try #require(inkBefore > 0.005, "SETUP: the terminal's picture has no text (\(inkBefore))")
        let motion = try await Self.run(rig, to: act.screens, terminal: act.terminal)
        await Frames.settle(rig)
        try #require(motion.steps >= 4, "SETUP: the \(act) had only \(motion.steps) steps")
        #expect(motion.notAtItsSize.isEmpty,
                "the \(act) showed its terminal at another size than its pane's in \(motion.notAtItsSize.count) of \(motion.steps) frames (step: bounds, wanted): \(motion.notAtItsSize.prefix(6))")
        let bands = try #require(motion.firstBands, "SETUP: no frame of the terminal's new size presented in the \(act)")
        try #require(bands.left > 0.005, "SETUP: the \(act)'s first frame has no text at its left (\(bands))")
        if act.widens {
            #expect(bands.widened > bands.left * 0.5,
                    "the \(act)'s first frame is not the text reflowed at the wider grid: text \(bands.widened) past the old width, \(bands.left) at the left")
        } else {
            #expect(bands.narrowed > bands.left * 0.2 && bands.narrowed < bands.left * 0.8,
                    "the \(act)'s first frame is not the text reflowed at the narrower grid (every second row a half row): text \(bands.narrowed) at the right, \(bands.left) at the left")
        }
        let blank = motion.ink.enumerated().filter { $0.element < inkBefore * 0.25 }
        #expect(blank.isEmpty, "the \(act) showed its terminal empty in \(blank.count) of \(motion.ink.count) frames")
        #expect(motion.waited <= TerminalHostView.commitReportTicks, "the \(act) waited \(motion.waited) frame ticks for its terminal")
        #expect(motion.gridsSent == 1, "the \(act) sent its terminal's PTY \(motion.gridsSent) grids, not one")
        let owner = try #require(session.io as? AnnouncingTerminalIO)
        #expect(owner.reports.withLock { $0.last?.grid } == session.surfaceView.fittedGrid, "the PTY's last grid is not the grid the terminal rests at")
    }

    /// How a full-screen program answers a new grid: its whole picture about 3 ms later, 200 ms later, or never.
    enum Redraw: String, CaseIterable, CustomTestStringConvertible {
        case atOnce, late, never
        var testDescription: String { rawValue }
    }

    /// One full-screen program's motion: the act that moves its pane and how it redraws.
    struct FullScreen: Sendable, CustomTestStringConvertible {
        var act = Act.zoom
        var redraw = Redraw.never
        var testDescription: String { "\(act) redraw \(redraw)" }
    }

    /// A full-screen program's terminal (the alternate screen) is never held for its program: its layer has its new size
    /// from the motion's first frame, with what the program had drawn (a frame of the size only), whether the program
    /// redraws at once, late or never; its PTY has the new grid when that frame presents; the presenter keeps no drawn
    /// frame for the program; and the program's picture at the new grid shows when it comes. Red before: the frame of
    /// the new size waited for the program's picture or the motion's end.
    @Test(arguments: [FullScreen(redraw: .atOnce), FullScreen(redraw: .late), FullScreen(), FullScreen(act: .unzoom),
                      FullScreen(act: .close), FullScreen(act: .split)])
    func aFullScreenProgramsTerminalIsNeverHeldForItsProgram(_ fullScreen: FullScreen) async throws {
        let (act, redraw) = (fullScreen.act, fullScreen.redraw)
        let ring: Program.Output = { TerminalResizeFullScreenProgramTests.ring(cols: $0, rows: $1) }
        let program = switch redraw {
        case .atOnce: Program(now: ring)
        case .late: Program(later: (delay: 200, output: ring))
        case .never: Program()
        }
        let rig = try await Self.rig(program)
        defer { rig.close() }
        let session = rig.sessions[act.terminal]
        let terminal = session.surfaceView
        try await Self.setUp(act, on: rig)
        for (io, session) in zip(rig.ios, rig.sessions) {
            let grid = try #require(session.surfaceView.fittedGrid, "SETUP: a terminal fits no grid")
            io.send(.output(TerminalResizeFullScreenProgramTests.ring(cols: grid.columns, rows: grid.rows)))
        }
        let screenShown = await Frames.commits(rig, seconds: 2) { _ in terminal.lane?.showsAlternateScreen == true }
        try #require(screenShown, "SETUP: the program is not on the alternate screen")
        await Frames.settle(rig)
        let before = try #require(terminal.fittedGrid, "SETUP: the terminal fits no grid")
        program.arm(for: [rig.ios[act.terminal]])

        let motion = try await Self.run(rig, to: act.screens, terminal: act.terminal)
        let after = try #require(terminal.fittedGrid, "SETUP: the terminal fits no grid after the motion")
        try #require(after != before, "SETUP: the terminal's grid stayed \(Frames.text(before)) through the \(act)")
        #expect(motion.notAtItsSize.isEmpty,
                "the \(act) showed the program's terminal at another size than its pane's in \(motion.notAtItsSize.count) of \(motion.steps) frames (step: bounds, wanted): \(motion.notAtItsSize.prefix(6))")
        #expect(motion.waited <= TerminalHostView.commitReportTicks, "the \(act) waited \(motion.waited) frame ticks for its terminal")
        let sent = try #require(motion.gridAtFirstPresent, "SETUP: no frame of the terminal's new size presented")
        #expect(sent == after, "the first frame of the new size presented while the PTY had \(Frames.text(sent)), not the new grid \(Frames.text(after))")
        #expect(motion.gridsSent == 1, "the \(act) sent the program's PTY \(motion.gridsSent) grids, not one")
        if redraw != .atOnce {
            #expect(motion.sizeOnly >= 1, "no frame of the new size only showed while the pane moved: the terminal waited for its program")
        }
        if redraw != .never {
            let edge = "+" + String(repeating: "-", count: after.columns - 2) + "+"
            let redrawn = await Frames.commits(rig, seconds: 3) { _ in Self.head(session) == edge }
            #expect(redrawn, "the program's picture at \(Frames.text(after)) never showed: its first line is \"\(Self.head(session).prefix(24))...\"")
        }
    }

    /// One program that erases the primary screen at each new grid: the act that moves its pane, and how long after its
    /// erase its repaint comes (nil: never).
    struct Erasing: Sendable, CustomTestStringConvertible {
        var act = Act.zoom
        var repaintsAfter: Int?
        var testDescription: String { "\(act) repaint \(repaintsAfter.map { "\($0) ms" } ?? "never")" }
    }

    /// A program that erases the primary screen at each new grid and repaints it later (an inline agent TUI: Claude
    /// Code) draws its own screen, so it is shown as it draws: its terminal has its pane's size at each frame of the
    /// motion, no frame is kept for it, its erase shows while the pane moves (nothing pauses its output), and its
    /// repaint shows when it comes. A program that never repaints leaves the erased screen.
    @Test(arguments: [Erasing(repaintsAfter: 40), Erasing(repaintsAfter: 200), Erasing(), Erasing(act: .close, repaintsAfter: 200),
                      Erasing(act: .split, repaintsAfter: 200)])
    func aProgramThatErasesAndRepaintsIsShownAsItDraws(_ erasing: Erasing) async throws {
        let (act, repaintsAfter) = (erasing.act, erasing.repaintsAfter)
        let program = Program(now: Program.erase, later: repaintsAfter.map { (delay: $0, output: Program.paint) })
        let rig = try await Self.rig(program)
        defer { rig.close() }
        let session = rig.sessions[act.terminal]
        let terminal = session.surfaceView
        let lines = Array(repeating: String(repeating: "y", count: 40), count: 80).joined(separator: "\r\n")
        for io in rig.ios { io.send(.output(Data(("\r\n" + lines).utf8))) }
        await Frames.settle(rig)
        try await Self.setUp(act, on: rig)
        let inkBefore = try #require(Self.ink(terminal.presentedFrame), "SETUP: the terminal shows no frame")
        try #require(inkBefore > 0.005, "SETUP: the terminal's picture has no text (\(inkBefore))")
        program.arm(for: [rig.ios[act.terminal]])

        let motion = try await Self.run(rig, to: act.screens, terminal: act.terminal)
        // Its erase came while the pane moved: its PTY got the new grid then.
        try #require(motion.gridsSent > 0, "SETUP: the PTY got no grid while the pane moved")
        try #require(motion.ink.count >= 4, "SETUP: the \(act) had only \(motion.ink.count) judged steps")
        #expect(motion.notAtItsSize.isEmpty,
                "the \(act) showed its terminal at another size than its pane's in \(motion.notAtItsSize.count) of \(motion.steps) frames: \(motion.notAtItsSize.prefix(6))")
        if repaintsAfter != 40 {
            // Its repaint is 200 ms or more after its erase: the erased screen shows in between, while the pane moves.
            #expect(motion.ink.contains { $0 < inkBefore * 0.25 },
                    "the program's erase never showed in the \(act)'s \(motion.ink.count) frames: its output waited (text \(motion.ink.prefix(8)), \(inkBefore) before)")
        }
        if repaintsAfter != nil {
            let repainted = await Frames.commits(rig, seconds: 3) { _ in (Self.ink(terminal.presentedFrame) ?? 0) > inkBefore * 0.25 && Self.tail(session).contains("zzzz") }
            #expect(repainted, "the program's repaint never showed after the \(act): its output was dropped")
        } else {
            let erased = await Frames.commits(rig, seconds: 3) { _ in (Self.ink(terminal.presentedFrame) ?? 1) < inkBefore * 0.25 }
            #expect(erased, "the program's erase never showed after the \(act): its output was dropped")
        }
    }

    /// Commits until the program's answer to the grid `session` fits now shows (at most 3 s): its repaint, or, from a
    /// program that never repaints, its erased screen (`text`: the share of text before any erase). Whether it showed.
    static func answered(_ rig: Frames.PaneScreen, _ session: TerminalSession, repaints: Bool, text: Double) async -> Bool {
        await Frames.commits(rig, seconds: 3) { _ in
            repaints ? Self.showsPaint(session) : (Self.ink(session.surfaceView.presentedFrame) ?? 1) < text * 0.25
        }
    }

    /// A zoom over a program that was seen to erase its primary screen at a new grid (an inline agent TUI after its
    /// first size change: Claude Code) keeps the terminal's last picture for the program's repaint
    /// (``TerminalFramePresenter/keepsForRepaint(_:of:age:)``): no frame of the zoom shows the erased screen, and the
    /// repaint shows at the new size. The program has its new grid from the zoom's begin, and nothing pauses its
    /// output. What the keep costs is what cmux#72678 cost in this one case: the old picture at its old size while the
    /// pane grows, until the repaint or the zoom's end (the steps in ``Motion/notAtItsSize``). A program that never
    /// repaints is kept no longer than its zoom.
    ///
    /// The program is first seen in a zoom that keeps nothing and shows its erase
    /// (``aProgramThatErasesAndRepaintsIsShownAsItDraws(_:)``). The unzoom between the two zooms keeps nothing either
    /// and shows no erased frame: the pane's last picture covers the terminal while its clip closes.
    @Test(arguments: [Erasing(repaintsAfter: 40), Erasing(repaintsAfter: 200), Erasing()])
    func aZoomOverAProgramSeenToEraseKeepsItsPictureForTheRepaint(_ erasing: Erasing) async throws {
        let repaintsAfter = erasing.repaintsAfter
        let program = Program(now: Program.erase, later: repaintsAfter.map { (delay: $0, output: Program.paint) })
        let rig = try await Self.rig(program)
        defer { rig.close() }
        let session = rig.sessions[1]
        let terminal = session.surfaceView
        let presenter = TerminalFramePresenter.forWindow(rig.window)
        let lines = Array(repeating: String(repeating: "y", count: 40), count: 80).joined(separator: "\r\n")
        for io in rig.ios { io.send(.output(Data(("\r\n" + lines).utf8))) }
        await Frames.settle(rig)
        let text = try #require(Self.ink(terminal.presentedFrame), "SETUP: the terminal shows no frame")
        try #require(text > 0.005, "SETUP: the terminal's picture has no text (\(text))")
        program.arm(for: [rig.ios[1]])

        // The first zoom: the program was not seen to erase yet, so nothing is kept.
        _ = try await Self.run(rig, to: Self.zoomed("p2"))
        #expect(presenter.stats.repaintKeeps == 0, "the first zoom over the program kept its frame in \(presenter.stats.repaintKeeps) passes")
        var showed = await Self.answered(rig, session, repaints: repaintsAfter != nil, text: text)
        try #require(showed, "SETUP: the program's answer to the first zoom's grid never showed")
        await Frames.settle(rig)

        // The unzoom: nothing is kept, and the pane's last picture covers the terminal at each step.
        let unzoom = try await Self.run(rig, to: Self.unzoomed)
        #expect(presenter.stats.repaintKeeps == 0, "the unzoom kept its terminal's frame in \(presenter.stats.repaintKeeps) passes")
        #expect(unzoom.uncovered == 0, "the unzoom showed its terminal's own layer in \(unzoom.uncovered) of \(unzoom.steps) frames: no last picture covered it")
        showed = await Self.answered(rig, session, repaints: repaintsAfter != nil, text: text)
        try #require(showed, "SETUP: the program's answer to the unzoom's grid never showed")
        await Frames.settle(rig)

        // The zoom over the program that was seen to erase.
        let inkBefore = try #require(Self.ink(terminal.presentedFrame), "SETUP: the terminal shows no frame before the zoom")
        let motion = try await Self.run(rig, to: Self.zoomed("p2"))
        try #require(motion.gridsSent > 0, "SETUP: the PTY got no grid while the pane moved")
        #expect(motion.gridsSent == 1, "the zoom sent the program's PTY \(motion.gridsSent) grids, not one")
        #expect(presenter.stats.repaintKeeps > 0, "no pass kept the terminal's frame of its new size for its program's repaint")
        // `run` required the terminal's new size once the zoom ended: any end ends the keep.
        #expect(!terminal.frameOwnership.keepsForRepaint, "the keep outlived its zoom")
        #expect(!presenter.isWaiting(terminal), "the terminal still waits for a present after its zoom")
        guard repaintsAfter != nil else { return }
        try #require(inkBefore > 0.005, "SETUP: the program's picture before the zoom has no text (\(inkBefore))")
        try #require(motion.inkShown.count >= 4, "SETUP: the zoom had only \(motion.inkShown.count) judged steps")
        let erased = motion.inkShown.filter { $0 < inkBefore * 0.25 }
        #expect(erased.isEmpty,
                "the zoom showed the program's erased screen in \(erased.count) of \(motion.inkShown.count) frames (it kept the old size in \(motion.notAtItsSize.count) of \(motion.steps))")
        let repainted = await Frames.commits(rig, seconds: 3) { _ in
            Self.showsPaint(session) && (Self.ink(terminal.presentedFrame) ?? 0) > inkBefore * 0.25
        }
        #expect(repainted, "the program's repaint at the zoom's grid never showed: its first line is \"\(Self.head(session).prefix(24))...\"")
    }

    /// A shell's terminal through the same zoom, unzoom and zoom is never kept: it clears nothing in answer to a grid,
    /// so the zoom shows it at its pane's size from the first frame, as every zoom of
    /// ``aShellsTerminalChangesInTheFrameThatMovesItsPane(act:)``. Nor is one whose person cleared the screen (`clear`,
    /// Ctrl-L) at another time than a size change: a clear later than ``TerminalClearAfterGrid/length`` after the
    /// newest grid is no answer to it.
    @Test(arguments: [false, true])
    func aShellIsNeverKeptForARepaint(clears: Bool) async throws {
        let rig = try await Self.rig()
        defer { rig.close() }
        let session = rig.sessions[1]
        let presenter = TerminalFramePresenter.forWindow(rig.window)
        try await Self.fillWithLongLines(rig)
        for screens in [Self.zoomed("p2"), Self.unzoomed] {
            _ = try await Self.run(rig, to: screens)
            await Frames.settle(rig)
        }
        if clears {
            let unzoomed = ContinuousClock.now
            let answerTime = Duration.nanoseconds(Int64(TerminalClearAfterGrid.length)) + Duration.milliseconds(100)
            let later = await Frames.commits(rig, seconds: 3) { _ in unzoomed.duration(to: ContinuousClock.now) > answerTime }
            try #require(later, "SETUP: the clock did not pass the answer's time")
            rig.ios[1].send(.output(Data("\u{1B}[H\u{1B}[2J$ ".utf8)))
            let cleared = await Frames.commits(rig, seconds: 2) { _ in Self.tail(session).trimmingCharacters(in: .whitespaces) == "$" }
            try #require(cleared, "SETUP: the shell's clear never showed: its last line is \"\(Self.tail(session).prefix(24))\"")
        }
        let motion = try await Self.run(rig, to: Self.zoomed("p2"))
        try #require(motion.steps >= 4, "SETUP: the zoom had only \(motion.steps) steps")
        #expect(presenter.stats.repaintKeeps == 0, "a shell's frame was kept for a repaint in \(presenter.stats.repaintKeeps) passes")
        #expect(motion.notAtItsSize.isEmpty,
                "the zoom showed the shell's terminal at another size than its pane's in \(motion.notAtItsSize.count) of \(motion.steps) frames (step: bounds, wanted): \(motion.notAtItsSize.prefix(6))")
    }

    /// A program that prints without end (`yes`, a build's log, an agent's stream) through a zoom: its terminal has its
    /// pane's size at each frame, its output keeps showing while the pane moves, and every line it was sent shows in
    /// order: nothing waits, nothing is dropped, nothing is out of place.
    @Test func aStreamingTerminalKeepsStreamingWhileItsPaneMoves() async throws {
        let rig = try await Self.rig()
        defer { rig.close() }
        let session = rig.sessions[1]
        let io = rig.ios[1]
        let sent = Mutex(0)
        let stream = Task.detached {
            while !Task.isCancelled {
                let line = sent.withLock { count -> Int in count += 1; return count }
                io.send(.output(Data("\r\nline \(line) of the stream".utf8)))
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
        defer { stream.cancel() }
        let streams = await Frames.commits(rig, seconds: 3) { _ in Self.tail(session).hasPrefix("line ") }
        try #require(streams, "SETUP: the stream never showed")
        let motion = try await Self.run(rig, to: Self.zoomed("p2"))
        stream.cancel()
        _ = await stream.value
        let last = sent.withLock { $0 }
        try #require(motion.steps >= 4, "SETUP: the zoom had only \(motion.steps) steps")
        #expect(motion.notAtItsSize.isEmpty, "the zoom showed the streaming terminal at another size than its pane's in \(motion.notAtItsSize.count) of \(motion.steps) frames: \(motion.notAtItsSize.prefix(6))")
        #expect(Set(motion.tails).count >= 3, "the stream's last line changed \(Set(motion.tails).count - 1) times in the zoom's \(motion.steps) frames: its output waited")
        let caughtUp = await Frames.commits(rig, seconds: 5) { _ in Self.tail(session) == "line \(last) of the stream" }
        #expect(caughtUp, "the terminal's last line is \"\(Self.tail(session))\", not line \(last): output was dropped")
        // Every line on screen is the one after the line above it.
        let numbers = (session.surfaceView.viewportText() ?? "").split(whereSeparator: \.isNewline).compactMap { line -> Int? in
            let words = line.split(separator: " ")
            return words.count == 5 && words[0] == "line" ? Int(words[1]) : nil
        }
        try #require(numbers.count >= 4, "SETUP: the viewport shows \(numbers.count) lines of the stream")
        #expect(zip(numbers, numbers.dropFirst()).allSatisfy { $1 == $0 + 1 }, "the stream's lines are out of order or have gaps: \(numbers.suffix(12))")
    }

    /// A motion whose end never comes (its `finish()` never runs: a lost end) holds nothing: the terminal's output still
    /// shows, and its next change still shows its new size from that motion's first frame. Red before: a ride with no
    /// end kept each new size's frame for 36 refreshes.
    @Test func aMotionThatNeverEndsHoldsNothing() async throws {
        let rig = try await Self.rig()
        defer { rig.close() }
        let session = rig.sessions[1]
        let host = try #require(session.surfaceView.superview as? TerminalHostView, "SETUP: p2's surface has no host")
        host.paneCommitMotionDidBegin() // a ride with no end
        defer { host.paneCommitMotionDidEnd() }
        rig.ios[1].send(.output(Data("\r\nafter the ride began".utf8)))
        let shown = await Frames.commits(rig, seconds: 2) { _ in Self.tail(session) == "after the ride began" }
        #expect(shown, "output sent in a motion that never ends never showed")
        let motion = try await Self.run(rig, to: Self.zoomed("p2"))
        #expect(motion.notAtItsSize.isEmpty,
                "a zoom after a motion that never ended showed its terminal at another size than its pane's in \(motion.notAtItsSize.count) of \(motion.steps) frames: \(motion.notAtItsSize.prefix(6))")
    }
}
