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

/// A split, a close, a zoom (Cmd-Shift-Enter) or an unzoom changes a terminal's text in the frame that changes its pane,
/// and never shows the screen its program erased to repaint at the new grid.
///
/// Two reports, one rule each:
/// - Aziz, 2026-12-07 (a film of seven splits and five closes in a column of shells): "make it atomic with the pane
///   resizing and introduction of new panes ... terminal change should be instant". cmux#72678 had kept every
///   terminal's last picture, at its old size, to the motion's end: a shell's reflow came 4 to 6 frames after its pane
///   began to move, and until then its old picture sat on a guessed edge (53 px low in one close, then back). Now a
///   primary-screen terminal's first frame of its new size (Ghostty's reflow at the final grid) presents with its bounds
///   in the commit that begins the motion.
/// - Aziz, 2026-12-01 (a zoomed Claude Code): "the terminal disappears briefly towards the end of the full screen
///   transition ... should keep terminal alive until the very end of the transition". A program that erases its screen
///   at a new grid and repaints it later (Claude Code: `ESC [2J ESC [3J ESC [H`, then its transcript) must not show the
///   pane empty in the motion. cmux#72678 covered it with that hold; now the terminal's output waits for the motion's
///   end (``TerminalOutputPause``), bounded, in order, and a full-screen program's terminal (the alternate screen, no
///   reflow) still keeps its last picture for the program's whole one (``TerminalSurfaceView/keepsPictureForProgram``).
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
        /// The steps of the motion, from its first frame, at which the terminal did not show a frame of its pane's final
        /// size in bounds of that size ("step: bounds, wanted").
        var notAtItsSize: [String] = []
        /// The steps of the motion.
        var steps = 0
        /// What the terminal's last line of text was at each step at which its output was paused.
        var pausedTails: [String] = []
        /// How many of ``ink``'s steps came before the pause ended at its limit (``TerminalOutputPause/limit``); nil: it
        /// ended with the motion. A motion stepped here spends more wall-clock time than its own, so it can outlast the
        /// limit, past which the output shows by design.
        var inkAtExpiry: Int?
        /// The wall-clock time the stepped motion took.
        var wall = Duration.zero
    }

    /// p1 alone: p2 closed (and, from it, ``unzoomed`` is a split that brings p2 back).
    static let closed = [LayoutScreen(id: "s", name: "s", layout: .columns([LayoutColumn(id: "c0", width: 1, root: .leaf("p1"))]))]

    /// The last line of `session`'s viewport that has text.
    static func tail(_ session: TerminalSession) -> String {
        let lines = (session.surfaceView.viewportText() ?? "").split(whereSeparator: \.isNewline)
        return lines.last { !$0.allSatisfy(\.isWhitespace) }.map(String.init) ?? ""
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

    /// Applies `screens` with the commit motion on and steps it to its end, recording the presents and on-screen frames
    /// of the terminal `index` (p2 unless said), then waits for its new size to show.
    static func run(_ rig: Frames.PaneScreen, to screens: [LayoutScreen], terminal index: Int = 1) async throws -> Motion {
        let screen = try #require(rig.root.screenViews.values.first, "SETUP: the rig's screen has no view")
        let session = rig.sessions[index]
        let p2 = session.surfaceView
        let owner = try #require(session.io as? AnnouncingTerminalIO, "SETUP: the terminal's IO does not record its reports")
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
        let expiredBefore = session.outputPause.stats.expired
        let began = ContinuousClock.now
        rig.model.apply(screens: screens)
        rig.root.syncWithModel()
        _ = await Frames.stepFrame(rig)
        try #require(Self.moves(screen), "SETUP: the change showed in one frame (no motion)")
        var frames = 1
        while Self.moves(screen), frames < 240 {
            motion.steps += 1
            if p2.bounds.size != p2.frameOwnership.wanted?.size ?? p2.bounds.size || !Frames.showsItsOwnFrame(session) {
                motion.notAtItsSize.append("\(frames): \(Frames.text(p2.bounds.size)), \(p2.frameOwnership.wanted.map { Frames.text($0.size) } ?? "-")")
            }
            if session.outputPause.isPaused { motion.pausedTails.append(Self.tail(session)) }
            if motion.inkAtExpiry == nil, session.outputPause.stats.expired > expiredBefore { motion.inkAtExpiry = motion.ink.count }
            if let ink = ink(p2.presentedFrame) {
                if Self.inBound(presenter, since: start) { motion.ink.append(ink) } else { motion.late += 1 }
            }
            _ = await Frames.stepFrame(rig)
            await Frames.refreshOfTime()
            frames += 1
        }
        try #require(!Self.moves(screen), "SETUP: the motion ran \(frames) frames and did not end")
        motion.wall = began.duration(to: .now)
        motion.gridsSent = owner.reports.withLock { $0.count } - sentBefore
        // The hold ends with the motion: the new size shows at the next refreshes, repaint or not.
        let shown = await Frames.commits(rig, seconds: 2) { _ in p2.bounds.size != before && Frames.showsItsOwnFrame(session) }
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

    /// What moves a terminal's pane.
    enum Act: String, CaseIterable, CustomTestStringConvertible {
        case zoom, unzoom, close, split
        var testDescription: String { rawValue }
        /// The terminal whose size the act changes and that the test reads: p2 in a zoom, p1 beside a close or a split.
        var terminal: Int { self == .zoom || self == .unzoom ? 1 : 0 }
    }

    /// Brings `rig` to where `act` starts, runs it and returns what its terminal showed.
    static func run(_ act: Act, on rig: Frames.PaneScreen) async throws -> Motion {
        switch act {
        case .zoom: break
        case .unzoom: _ = try await run(rig, to: zoomed("p2"))
        case .close: break
        case .split: _ = try await run(rig, to: closed, terminal: 0)
        }
        await Frames.settle(rig)
        // The output had its share since the motion that set the act up (``TerminalOutputPause``).
        try await Task.sleep(for: TerminalOutputPause.limit)
        switch act {
        case .zoom: return try await run(rig, to: zoomed("p2"))
        case .unzoom: return try await run(rig, to: unzoomed)
        case .close: return try await run(rig, to: closed, terminal: 0)
        case .split: return try await run(rig, to: unzoomed, terminal: 0)
        }
    }

    /// A shell's terminal (the primary screen, a program that prints nothing at a new grid) shows its new size, reflowed,
    /// from the first frame of each motion: no step of the motion shows it at its old size in its moving pane. Its PTY
    /// gets one grid for the motion, the final one. Red before: every step of the motion kept the old size.
    @Test(arguments: Act.allCases)
    func aShellsTerminalChangesInTheFrameThatMovesItsPane(act: Act) async throws {
        let rig = try await Self.rig()
        defer { rig.close() }
        let session = rig.sessions[act.terminal]
        let motion = try await Self.run(act, on: rig)
        await Frames.settle(rig)
        try #require(motion.steps >= 4, "SETUP: the \(act) had only \(motion.steps) steps")
        #expect(motion.notAtItsSize.isEmpty,
                "the \(act) showed its terminal at another size than its pane's in \(motion.notAtItsSize.count) of \(motion.steps) frames (step: bounds, wanted): \(motion.notAtItsSize.prefix(6))")
        #expect(motion.gridsSent == 1, "the \(act) sent its terminal's PTY \(motion.gridsSent) grids, not one")
        let owner = try #require(session.io as? AnnouncingTerminalIO)
        #expect(owner.reports.withLock { $0.last?.grid } == session.surfaceView.fittedGrid, "the PTY's last grid is not the grid the terminal rests at")
        #expect(motion.inkAtExpiry == nil || motion.wall >= TerminalOutputPause.limit,
                "a pause ended at its limit in a motion of \(motion.wall)")
        #expect(!session.outputPause.isPaused, "the terminal's output is still paused after its motion")
    }

    /// A full-screen program's terminal (the alternate screen) has no reflow: it keeps its last whole picture until the
    /// program's whole one or the motion's end, its PTY has the new grid before its new size shows, and its output is
    /// not paused (the program's picture must be parsed to show).
    @Test func aFullScreenProgramsTerminalKeepsItsPictureForItsRedraw() async throws {
        let rig = try await Self.rig()
        defer { rig.close() }
        let p2 = rig.sessions[1].surfaceView
        for (io, session) in zip(rig.ios, rig.sessions) {
            let grid = try #require(session.surfaceView.fittedGrid, "SETUP: a terminal fits no grid")
            io.send(.output(TerminalResizeProgramHoldTests.ring(cols: grid.columns, rows: grid.rows)))
        }
        let screenShown = await Frames.commits(rig, seconds: 2) { _ in p2.lane?.showsAlternateScreen == true }
        try #require(screenShown, "SETUP: p2's program is not on the alternate screen")
        await Frames.settle(rig)
        let before = try #require(p2.fittedGrid, "SETUP: p2 fits no grid")
        let motion = try await Self.run(rig, to: Self.zoomed("p2"))
        await Frames.settle(rig)
        let after = try #require(p2.fittedGrid, "SETUP: p2 fits no grid after the motion")
        try #require(after != before, "SETUP: p2's grid stayed \(Frames.text(before)) through the zoom")
        let sent = try #require(motion.gridAtFirstPresent, "SETUP: no frame of p2's new size presented")
        #expect(sent == after, "p2's first frame of its new size presented while its PTY had \(Frames.text(sent)), not its new grid \(Frames.text(after))")
        #expect(motion.sizeOnly.isEmpty, "the zoom showed p2's frame of its new size only in its motion \(motion.sizeOnly.count) times: \(motion.sizeOnly.prefix(6))")
        #expect(rig.sessions[1].outputPause.stats.pauses == 0, "a full-screen program's output was paused")
    }

    /// A program that erases its screen at each new grid (Claude Code on the primary screen, or a full-screen program
    /// on the alternate one) never shows its terminal empty or half drawn while its pane moves, in a zoom, a close and a
    /// split, whether its repaint comes 40 ms later, 200 ms later or never; a repaint that came shows after the motion.
    /// One eraser: its screen, the act that moves its pane, and how long after its erase its repaint comes (nil: never).
    struct Erasing: Sendable, CustomTestStringConvertible {
        var alternate = false
        var act = Act.zoom
        var repaintsAfter: Int?
        var testDescription: String { "\(alternate ? "alternate" : "primary") \(act) repaint \(repaintsAfter.map { "\($0) ms" } ?? "never")" }
    }

    @Test(arguments: [Erasing(repaintsAfter: 40), Erasing(repaintsAfter: 200), Erasing(), Erasing(act: .close, repaintsAfter: 40),
                      Erasing(act: .split, repaintsAfter: 40), Erasing(alternate: true, repaintsAfter: 40), Erasing(alternate: true)])
    func aProgramThatErasesItsScreenNeverShowsItEmptyInTheMotion(_ erasing: Erasing) async throws {
        let (alternate, act, repaintsAfter) = (erasing.alternate, erasing.act, erasing.repaintsAfter)
        let program = Eraser()
        let scripted = Mutex<[ScriptedTerminalIO]>([])
        let rig = try await Self.rig { cols, rows in
            let erase = program.answer()
            guard !erase.isEmpty, let delay = repaintsAfter else { return erase }
            // The repaint, `delay` ms after the erase: the whole screen from the cursor home, as Claude Code's transcript.
            let picture = Data((0..<rows).map { "\u{1B}[\($0 + 1);1H" + String(repeating: "z", count: max(1, cols - 1)) }.joined().utf8)
            Task.detached {
                try? await Task.sleep(for: .milliseconds(delay))
                for io in scripted.withLock({ $0 }) { io.send(.output(Data("\u{1B}[H".utf8) + picture)) }
            }
            return erase
        }
        defer { rig.close() }
        let session = rig.sessions[act.terminal]
        let terminal = session.surfaceView
        // Only the judged terminal's program repaints (its IO).
        scripted.withLock { $0 = [rig.ios[act.terminal]] }
        let lines = Array(repeating: String(repeating: "y", count: 40), count: 80).joined(separator: "\r\n")
        for (io, session) in zip(rig.ios, rig.sessions) {
            let grid = try #require(session.surfaceView.fittedGrid, "SETUP: a terminal fits no grid")
            io.send(.output(alternate ? TerminalResizeProgramHoldTests.ring(cols: grid.columns, rows: grid.rows) : Data(("\r\n" + lines).utf8)))
        }
        let screenShown = await Frames.commits(rig, seconds: 2) { _ in terminal.lane?.showsAlternateScreen == alternate }
        try #require(screenShown, "SETUP: the program is not on the \(alternate ? "alternate" : "primary") screen")
        await Frames.settle(rig)
        if act == .split {
            _ = try await Self.run(rig, to: Self.closed, terminal: 0)
            await Frames.settle(rig)
            try await Task.sleep(for: TerminalOutputPause.limit)
        }
        let inkBefore = try #require(Self.ink(terminal.presentedFrame), "SETUP: the terminal shows no frame")
        try #require(inkBefore > 0.005, "SETUP: the terminal's picture has no text (\(inkBefore))")
        program.arm()

        let screens = act == .zoom ? Self.zoomed("p2") : act == .close ? Self.closed : Self.unzoomed
        let motion = try await Self.run(rig, to: screens, terminal: act.terminal)
        // Its erase came while the pane moved: its PTY got the new grid then.
        try #require(motion.gridsSent > 0, "SETUP: the PTY got no grid while the pane moved")
        try #require(motion.ink.count >= 4,
                     "SETUP: only \(motion.ink.count) of the motion's steps came within the bound of \(TerminalFramePresenter.commitMotionHoldTicks) refreshes (\(motion.late) after it): this host steps the motion too slowly to judge")
        // Judged while the pause was on: this host's stepped motion can outlast the pause's limit.
        let judged = motion.ink.prefix(motion.inkAtExpiry ?? motion.ink.count)
        try #require(alternate || judged.count >= 4, "SETUP: the pause ended at its limit after \(judged.count) steps (\(motion.wall) for \(motion.steps)): this host steps the motion too slowly to judge")
        let blank = (alternate ? motion.ink[...] : judged).enumerated().filter { $0.element < inkBefore * 0.25 }
        #expect(blank.isEmpty,
                "the terminal showed empty in \(blank.count) of the \(act)'s \(motion.ink.count) frames (text \(blank.prefix(6).map { "frame \($0.offset + 1): \($0.element)" }), \(inkBefore) before)")
        if alternate {
            #expect(motion.sizeOnly.isEmpty, "the \(act) showed the erased screen (a frame of its new size only) \(motion.sizeOnly.count) times: \(motion.sizeOnly.prefix(6))")
        } else {
            #expect(motion.notAtItsSize.isEmpty, "the \(act) showed its terminal at another size than its pane's in \(motion.notAtItsSize.count) of \(motion.steps) frames: \(motion.notAtItsSize.prefix(6))")
        }
        if repaintsAfter != nil {
            let repainted = await Frames.commits(rig, seconds: 3) { _ in (Self.ink(terminal.presentedFrame) ?? 0) > inkBefore * 0.25 && Self.tail(session).contains("zzzz") }
            #expect(repainted, "the program's repaint never showed after the \(act): its output was dropped or is still paused")
        }
        #expect(!session.outputPause.isPaused)
    }

    /// A program that prints without end (`yes`, a build's log, an agent's stream) through a zoom: its terminal changes
    /// with its pane, takes no output while its pause is on, is paused at most ``TerminalOutputPause/limit`` at once, and
    /// then shows every line it was sent, in order: nothing dropped, nothing out of place.
    @Test func aStreamingTerminalLosesNothingAndIsQuietOnlyForTheMotion() async throws {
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
        #expect(motion.notAtItsSize.isEmpty, "the zoom showed the streaming terminal at another size than its pane's in \(motion.notAtItsSize.count) of \(motion.steps) frames: \(motion.notAtItsSize.prefix(6))")
        #expect(Set(motion.pausedTails).count <= 1, "output showed while the terminal's pause was on: \(Array(Set(motion.pausedTails)).prefix(4))")
        let stats = session.outputPause.stats
        #expect(stats.pauses == 1, "the zoom paused the streaming terminal \(stats.pauses) times")
        #expect(stats.longest <= TerminalOutputPause.limit + .milliseconds(250), "the stream was quiet for \(stats.longest)")
        let caughtUp = await Frames.commits(rig, seconds: 5) { _ in Self.tail(session) == "line \(last) of the stream" }
        #expect(caughtUp, "the terminal's last line is \"\(Self.tail(session))\", not line \(last): output was dropped or is still paused")
        // Every line on screen is the one after the line above it.
        let numbers = (session.surfaceView.viewportText() ?? "").split(whereSeparator: \.isNewline).compactMap { line -> Int? in
            let words = line.split(separator: " ")
            return words.count == 5 && words[0] == "line" ? Int(words[1]) : nil
        }
        try #require(numbers.count >= 4, "SETUP: the viewport shows \(numbers.count) lines of the stream")
        #expect(zip(numbers, numbers.dropFirst()).allSatisfy { $1 == $0 + 1 }, "the stream's lines are out of order or have gaps: \(numbers.suffix(12))")
    }

    /// A motion that never ends (its `finish()` never runs: a stalled main thread, a lost end) cannot hold a terminal's
    /// output: the pause ends at its limit by its own timer, and a close of the session ends it at once.
    @Test func aMotionThatNeverEndsCannotHoldTheOutput() async throws {
        let rig = try await Self.rig()
        defer { rig.close() }
        let session = rig.sessions[1]
        let host = try #require(session.surfaceView.superview as? TerminalHostView, "SETUP: p2's surface has no host")
        // The begin of a motion with no end, for a terminal that shows a new size in it.
        rig.model.apply(screens: Self.zoomed("p2"))
        rig.root.syncWithModel()
        _ = await Frames.stepFrame(rig)
        try #require(session.outputPause.stats.pauses == 1, "SETUP: the zoom did not pause p2's output")
        host.paneCommitMotionDidBegin() // a ride with no end
        rig.ios[1].send(.output(Data("\r\nafter the bound".utf8)))
        let began = ContinuousClock.now
        let shown = await Frames.commits(rig, seconds: 3) { _ in Self.tail(session) == "after the bound" }
        #expect(shown, "output sent in a motion that never ends never showed")
        #expect(began.duration(to: .now) < .seconds(2))
        #expect(!session.outputPause.isPaused)
        host.paneCommitMotionDidEnd()
    }
}
