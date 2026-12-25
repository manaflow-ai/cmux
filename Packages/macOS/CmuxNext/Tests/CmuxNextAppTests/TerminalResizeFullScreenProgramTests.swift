import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextCompat
@testable import CmuxNextLayout
@testable import CmuxNextTerminal
import CmuxNextTerminalGeometry
import CmuxNextTestSupport
import Foundation
import GhosttyNextKit
import Testing

/// A resize waits for no program. Aziz, 2026-12-07: "in full screen mode where we don't control the way the terminal
/// responds to the frame and scroll we let them size themselves, since waiting depends on the program". For a key
/// resize, a divider drag and a key press whose frames snap, over a full-screen program (the alternate screen):
/// - a terminal's frame of its pane's new size shows with its bounds as soon as Ghostty drew it, in the first presenter
///   pass that finds it drawn, whether the program redraws at once, late or never;
/// - until the program draws at the new grid, that frame is the program's last picture at the new size, clipped or
///   padded, never stretched and never empty;
/// - the program's PTY has the new grid when that frame presents, and the program's picture at the new grid shows when
///   it comes.
///
/// Before, such a size waited for the frame Ghostty drew after the program's output at its grid, for up to 3 refreshes
/// from the grid's send (RESIZE P0 12, 15 and 23): the terminal kept its old size and its last frame, top-left in its
/// pane, behind its pane for those refreshes at each new size of a key spring or a drag over a slow program.
///
/// p1 | p2 (``TerminalKeyResizeFrameTests/PaneScreen``), each a full-screen program that shows a page of text from edge
/// to edge (``page(cols:rows:)``). The test steps each gesture a frame at a time, each frame the first of a display
/// refresh (``nextRefresh(_:)``), and gives Ghostty the time it needs to draw each size (``Watch/frame(_:)``): the rule
/// is what the presenter does with a frame Ghostty has drawn, not how fast this host draws one.
@MainActor @Suite(.serialized, .closesItsWindows, .timeLimit(.minutes(1)),
                  .enabled(if: ["CMUX_TEST_REQUIRE_GUI", "CMUX_CI_DISPLAY_ROUTED"].contains { ProcessInfo.processInfo.environment[$0] == "1" },
                           "needs a display (cmux-ci run --display)"))
struct TerminalResizeFullScreenProgramTests {
    typealias Rig = TerminalKeyResizeFrameTests
    typealias Redraw = TerminalCommitMotionFrameTests.Redraw

    /// A key spring: Ctrl-Shift-L on p2, twice, each to its landing (p2 gets narrower, p1 wider). Each size of the
    /// spring is asked of Ghostty a refresh ahead with its grid to the PTY, and its frame shows with its bounds as soon
    /// as it is drawn. Red before for a program that redraws late or never: the presenter kept each drawn frame for the
    /// program, for 3 refreshes from its grid's send (one that redraws at once was kept only the few ms to its redraw).
    @Test(arguments: Redraw.allCases)
    func aKeySpringShowsEachSizeAsSoonAsItIsDrawnWhateverItsProgramDoes(redraw: Redraw) async throws {
        let program = Program(redraw)
        let screen = try await Self.fullScreen(program)
        defer { screen.close() }
        let before = screen.sessions.map { $0.surfaceView.fittedGrid }
        let watch = Watch(screen)
        defer { watch.stop() }

        for press in 1...2 {
            try #require(PaneResize.press("p2", .right, model: screen.model, view: screen.root), "press \(press): Ctrl-Shift-L on p2 moved nothing")
            // The key's turn: its presenter pass gives Ghostty each terminal's size at the press's first refresh.
            await Rig.commit()
            await watch.draws()
            var moving = true, steps = 0
            while moving, steps < 240 {
                await Self.nextRefresh(screen)
                program.redrawIfDue(screen)
                moving = await Rig.stepFrame(screen).moving
                await watch.frame("press \(press)")
                steps += 1
            }
            try #require(steps >= 4, "press \(press): the spring ran \(steps) frames: no spring ran")
            await Rig.settle(screen)
        }
        try await Self.check(watch, screen, program, before: before, what: "key spring, redraw \(redraw)")
    }

    /// A person's divider drag: the split's divider moves 6 pt left per frame for 20 frames (p1 gets narrower, p2
    /// wider), then the release and its landing. A drag has no next size to draw ahead: each move asks Ghostty for its
    /// size with its grid to the PTY, and that size's frame shows with its bounds as soon as it is drawn. Red before, as
    /// for the key spring.
    @Test(arguments: Redraw.allCases)
    func aDividerDragShowsEachSizeAsSoonAsItIsDrawnWhateverItsProgramDoes(redraw: Redraw) async throws {
        let program = Program(redraw)
        let screen = try await Self.fullScreen(program)
        defer { screen.close() }
        let before = screen.sessions.map { $0.surfaceView.fittedGrid }
        let view = try #require(screen.root.screenViews["s"])
        let handle = try #require(view.dividerViews[.split("x")])
        let start = handle.convert(CGPoint(x: handle.bounds.midX, y: handle.bounds.midY), to: nil)
        let watch = Watch(screen)
        defer { watch.stop() }

        view.handleDrag(kind: .split("x"), event: .began(start, []))
        let moves = 20
        for move in 1...moves {
            await Self.nextRefresh(screen)
            program.redrawIfDue(screen)
            view.handleDrag(kind: .split("x"), event: .moved(CGPoint(x: start.x - CGFloat(move) * 6, y: start.y), []))
            _ = screen.root.advanceFrame(1.0 / 120)
            screen.root.layoutSubtreeIfNeeded() // sync-layout: the stepped frame's own layout pass, as the frame tick runs it
            await Rig.commit()
            await watch.frame("move \(move)")
        }
        view.handleDrag(kind: .split("x"), event: .ended(CGPoint(x: start.x - CGFloat(moves) * 6, y: start.y), []))
        screen.root.syncWithModel()
        var moving = true, steps = 0
        while moving || steps < 6, steps < 240 {
            await Self.nextRefresh(screen)
            moving = screen.root.advanceFrame(1.0 / 120)
            screen.root.layoutSubtreeIfNeeded() // sync-layout: the release's frames
            await Rig.commit()
            steps += 1
        }
        try await Self.check(watch, screen, program, before: before, what: "divider drag, redraw \(redraw)")
    }

    /// Beside its terminal a host shows the program's own background when the program set one (OSC 11), not the
    /// theme's, and it clips its terminal at its own edge: while a frame of a larger size is not drawn yet, the strip
    /// the pane's growth opens has the colour of the program's empty cells, and a frame larger than a pane that got
    /// smaller never draws over the neighbour.
    @Test func aHostShowsItsProgramsBackgroundBesideItsTerminalAndClipsIt() async throws {
        let background: (UInt8, UInt8, UInt8) = (0x20, 0x40, 0x60)
        let screen = try await Self.fullScreen(Program(.never), background: background)
        defer { screen.close() }
        let session = screen.sessions[1]
        let host = try #require(session.surfaceView.superview as? TerminalHostView, "SETUP: p2's surface has no host")
        let painted = await Rig.commits(screen, seconds: 2) { _ in session.model.backgroundOverride != nil }
        try #require(painted, "SETUP: p2's OSC 11 set no background")
        let clips = host.layer?.masksToBounds == true
        #expect(clips, "the host does not clip its surface: a frame larger than its pane draws over the neighbour")
        let programs = Self.sameColor(host.layer?.backgroundColor, background)
        #expect(programs, "beside its terminal the host shows \(String(describing: host.layer?.backgroundColor)), not the program's background")
    }

    /// What every gesture must have shown (the suite's rule), and what its terminals rest at. `frames`: the fewest
    /// frames the gesture has.
    static func check(_ watch: Watch, _ screen: Rig.PaneScreen, _ program: Program, before: [TerminalGridSize?], what: String,
                      frames: Int = 4) async throws {
        watch.stop()
        print("RESIZE no program wait (\(what)): \(watch.frames) frames, \(watch.inStep) at their sizes in the step's own commit; "
            + "presents of the size only \(watch.sizeOnly), after the program's output \(watch.program); kept \(watch.kept.count), "
            + "not at its size \(watch.notAtItsSize.count), before its grid \(watch.gridless.count) of \(watch.gridJudged)")
        try #require(watch.frames >= frames, "SETUP: \(what) had \(watch.frames) frames")
        let inked = watch.inkBefore.allSatisfy { $0 > 0.005 }
        try #require(inked, "SETUP: a program's page has no text on screen before \(what) (\(watch.inkBefore))")
        try #require(watch.program + watch.sizeOnly >= 2, "SETUP: \(what) presented \(watch.program + watch.sizeOnly) frames of a new size")
        try #require(watch.gridJudged >= 1, "SETUP: \(what) presented no frame of a size the gesture drove: no present was judged for its PTY's grid")
        #expect(watch.undrawn.isEmpty, "SETUP: Ghostty did not draw a size in 2 s in \(watch.undrawn.count) frames: \(watch.undrawn.prefix(6))")
        #expect(watch.kept.isEmpty,
                "\(what): in \(watch.kept.count) of \(watch.frames) frames the presenter kept a frame Ghostty had drawn at its pane's size: it waited for the program: \(watch.kept.prefix(8))")
        #expect(watch.notAtItsSize.isEmpty,
                "\(what): \(watch.notAtItsSize.count) terminals did not show their pane's size with a frame of that size once Ghostty drew it (bounds, its pane's): \(watch.notAtItsSize.prefix(8))")
        #expect(watch.gridless.isEmpty,
                "\(what): \(watch.gridless.count) frames of a new size presented before their PTY had the grid: \(watch.gridless.prefix(8))")
        #expect(watch.blank.isEmpty, "\(what): \(watch.blank.count) frames showed a terminal empty: \(watch.blank.prefix(8))")
        #expect(watch.lostPicture.isEmpty,
                "\(what): \(watch.lostPicture.count) frames did not show the program's page, whole, clipped or padded: \(watch.lostPicture.prefix(8))")
        if program.redraw != .atOnce {
            #expect(watch.sizeOnly >= 1, "\(what): no frame of a new size only showed: every size waited for its program's redraw")
        }

        await Rig.settle(screen)
        for (index, session) in screen.sessions.enumerated() {
            let name = "p\(index + 1)"
            let after = try #require(session.surfaceView.fittedGrid, "SETUP: \(name) fits no grid after \(what)")
            let resized = before[index] != after
            try #require(resized, "SETUP: \(name)'s grid stayed \(Rig.text(after)) through \(what)")
            let sample = Rig.Sample(session)
            let rests = abs(sample.layer.width - sample.area.width) * sample.scale <= 1
                && abs(sample.layer.height - sample.area.height) * sample.scale <= 1 && Rig.showsItsOwnFrame(session)
            #expect(rests, "after \(what) \(name) does not rest at its pane's size: layer \(Rig.text(sample.layer)), area \(Rig.text(sample.area))")
            let whole = Self.row(after.columns)
            if program.redraw == .never {
                // Nothing drew since the gesture began: the program's last page, cut or padded at the new grid.
                let line = Self.firstLine(session)
                let last = line != whole && line?.hasPrefix(Self.rowPrefix) == true
                #expect(last, "after \(what) \(name) does not show its program's last page clipped or padded at \(Rig.text(after)): its first line is \(String(describing: line?.prefix(24)))")
                // The program draws at last, at the grid its PTY has.
                screen.ios[index].send(.output(Self.page(cols: after.columns, rows: after.rows)))
            }
            let redrawn = await Rig.commits(screen, seconds: 3) { _ in
                program.redrawIfDue(screen)
                return Self.firstLine(session) == whole
            }
            #expect(redrawn, "after \(what) \(name) never showed its program's page at \(Rig.text(after)): its first line is \(String(describing: Self.firstLine(session)?.prefix(24)))")
        }
        let ends = Rig.ptyEndsAtItsViewsGrid(screen)
        #expect(ends.isEmpty, "after \(what) a PTY does not end at its view's grid: \(ends)")
    }

    /// Whether `session`'s terminal shows its pane's size with a frame of that size: its bounds are the size its host
    /// places it at, no size waits for its frame, and its layer's pixels are its frame's (unstretched).
    static func atItsPanesSize(_ session: TerminalSession) -> Bool {
        let view = session.surfaceView
        let wanted = view.frameOwnership.wanted?.size ?? view.bounds.size
        return view.bounds.size == wanted && Rig.showsItsOwnFrame(session)
    }

    /// The first line of `session`'s viewport; nil when Ghostty could not read it now.
    static func firstLine(_ session: TerminalSession) -> String? {
        guard let text = session.surfaceView.viewportText() else { return nil }
        return text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    }

    /// The presenter's next display refresh (its own link's: 60 or 120 Hz), at most 50 ms (the link stops when nothing
    /// waits). A gesture moves once per refresh, and a terminal's grid goes to its PTY at once only as the first of its
    /// refresh (``TerminalGridReportCoalescer``), so each stepped frame is the first of a refresh.
    static func nextRefresh(_ screen: Rig.PaneScreen) async {
        let presenter = TerminalFramePresenter.forWindow(screen.window)
        let epoch = presenter.currentEpoch
        let until = ContinuousClock.now.advanced(by: .milliseconds(50))
        repeat { await Rig.commit() } while presenter.currentEpoch == epoch && ContinuousClock.now < until
    }

    /// p1 | p2, each running `program` on the alternate screen with its page drawn at its grid; `background`: the
    /// colour the program sets as its own (OSC 11).
    static func fullScreen(_ program: Program, background: (UInt8, UInt8, UInt8)? = nil) async throws -> Rig.PaneScreen {
        var redraws: (@Sendable (_ cols: Int, _ rows: Int) -> Data)?
        if program.redraw == .atOnce {
            redraws = { cols, rows in TerminalResizeFullScreenProgramTests.page(cols: cols, rows: rows) }
        }
        let screen = try await Rig.PaneScreen(announcesGrids: true, redraws: redraws)
        let osc = background.map { String(format: "\u{1B}]11;rgb:%02x/%02x/%02x\u{1B}\\", $0.0, $0.1, $0.2) } ?? ""
        var drew = 0
        for (io, session) in zip(screen.ios, screen.sessions) {
            guard let grid = session.surfaceView.fittedGrid else { break }
            io.send(.output(Data(osc.utf8) + Self.page(cols: grid.columns, rows: grid.rows)))
            drew += 1
        }
        let fitted = drew == screen.sessions.count
        if !fitted { screen.close() }
        try #require(fitted, "SETUP: a terminal fits no grid")
        let shown = await Rig.commits(screen, seconds: 2) { screen in
            screen.sessions.allSatisfy { $0.surfaceView.lane?.showsAlternateScreen == true }
        }
        if !shown { screen.close() }
        try #require(shown, "SETUP: a program is not on the alternate screen")
        await Rig.settle(screen)
        return screen
    }

    /// A full-screen program in both terminals and how it answers a new grid (``Redraw``): its page at that grid about
    /// 3 ms later (the rig's PTY owner sends it, ``AnnouncingTerminalIO``); late, as a slow program that reads its size
    /// when it gets to draw (``redrawIfDue(_:)``, which the test calls between frames); or never.
    @MainActor final class Program {
        let redraw: Redraw
        /// When each terminal was first seen without its program's page at the grid its PTY has.
        private var due: [Int: ContinuousClock.Instant] = [:]

        init(_ redraw: Redraw) {
            self.redraw = redraw
        }

        /// A late program's redraw, when one is due: 200 ms after a terminal was first seen without its page at the grid
        /// its PTY has, the page at the grid its PTY has by then. It draws again, as late, while the terminal does not
        /// show that page (a grid that came while it drew).
        func redrawIfDue(_ screen: Rig.PaneScreen) {
            guard redraw == .late else { return }
            for (index, io) in screen.ios.enumerated() {
                guard index < screen.sessions.count, let last = io.resizes.last else { continue }
                let line = TerminalResizeFullScreenProgramTests.firstLine(screen.sessions[index])
                if line == TerminalResizeFullScreenProgramTests.row(last.columns) {
                    due[index] = nil
                    continue
                }
                guard let since = due[index] else {
                    due[index] = ContinuousClock.now
                    continue
                }
                guard since.duration(to: .now) >= .milliseconds(200) else { continue }
                io.send(.output(TerminalResizeFullScreenProgramTests.page(cols: last.columns, rows: last.rows)))
                due[index] = nil
            }
        }
    }

    /// What a gesture's frames showed, over both terminals. It is the presenter's hook while the gesture runs, and the
    /// test asks it after each frame's step and commit (``frame(_:)``).
    @MainActor final class Watch {
        /// Checks in a row, a main turn (its presenter pass and its commit) between each, that find the presenter waiting
        /// with every frame it waits for drawn, before a pass kept a drawn frame for certain: the first check can come
        /// right after the draw, before any pass, and the second after a pass that presented and asked a newer size.
        static let keptChecks = 3
        /// And the time those checks span at least: a main turn takes tens of microseconds, and a frame kept for the
        /// program stayed kept for refreshes (3 from its grid's send), not for a turn or two.
        static let keptTime: Duration = .milliseconds(4)

        private let screen: Rig.PaneScreen
        private let presenter: TerminalFramePresenter
        /// The share of each terminal's frame that has text before the gesture (`TerminalCommitMotionFrameTests.ink`).
        let inkBefore: [Double]
        /// Frames judged.
        private(set) var frames = 0
        /// Frames whose terminals all showed their pane's size in the step's own commit, before any wait.
        private(set) var inStep = 0
        /// Presents of a new size with a frame Ghostty drew after the program's output at its grid.
        private(set) var program = 0
        /// Presents of a new size with a frame of the size only: the program's last picture, clipped or padded.
        private(set) var sizeOnly = 0
        /// Frames in which presenter passes kept a frame Ghostty had drawn (``keptChecks``, ``keptTime``).
        private(set) var kept: [String] = []
        /// Frames whose sizes Ghostty did not draw in 2 s.
        private(set) var undrawn: [String] = []
        /// Terminals that did not show their pane's size with a frame of that size once Ghostty drew it.
        private(set) var notAtItsSize: [String] = []
        /// Presents of a size the gesture drove, each judged for the grid its PTY had.
        private(set) var gridJudged = 0
        /// Those of them that presented while the terminal's PTY had another grid than that size's.
        private(set) var gridless: [String] = []
        /// Frames that showed a terminal with under a quarter of the text it had before the gesture.
        private(set) var blank: [String] = []
        /// Frames in which a terminal's first line was not its program's page's.
        private(set) var lostPicture: [String] = []

        init(_ screen: Rig.PaneScreen) {
            self.screen = screen
            presenter = TerminalFramePresenter.forWindow(screen.window)
            inkBefore = screen.sessions.map { TerminalCommitMotionFrameTests.ink($0.surfaceView.presentedFrame) ?? 0 }
            presenter.presentingHook = { [weak self] view, state in
                self?.presenting(view, state)
            }
        }

        func stop() {
            presenter.presentingHook = nil
        }

        /// A pass is about to present `view`'s frame of the size it asked (Ghostty drew it: `state` is a ready one): what
        /// Ghostty says of that frame, and the grid its PTY has. The grid is judged for a size the gesture drives (a key
        /// resize's or a drag's: its grid goes with the size asked of Ghostty); a landing's last size reports as a size
        /// at rest does.
        private func presenting(_ view: TerminalSurfaceView, _ state: ghostty_host_frame_e) {
            let ofTheProgram = state == GHOSTTY_HOST_FRAME_READY_PROGRAM
            guard ofTheProgram || state == GHOSTTY_HOST_FRAME_READY, let asked = view.frameOwnership.inFlight,
                  let index = screen.sessions.firstIndex(where: { $0.surfaceView === view }),
                  let owner = screen.sessions[index].io as? AnnouncingTerminalIO else { return }
            if ofTheProgram { program += 1 } else { sizeOnly += 1 }
            guard view.followsKeyResize || view.isFollowingResizeGesture else { return }
            gridJudged += 1
            let sent: TerminalGridSize? = owner.reports.withLock { $0.last?.grid }
            let fits: TerminalGridSize? = view.fittedGrid
            if sent != fits {
                gridless.append("p\(index + 1) at \(Rig.text(asked)): its PTY had \(Rig.text(sent)), not \(Rig.text(fits))")
            }
        }

        /// Gives Ghostty the time it needs (at most 2 s) to draw every size it was given, a main turn at a time, until
        /// no terminal waits for a frame. Whether it drew them all, and whether a pass kept a frame it had drawn.
        private func waitForDraws() async -> (drawn: Bool, kept: Bool) {
            var streak = 0
            var since: ContinuousClock.Instant?
            var keptDrawn = false
            let allDrawn = await Rig.commits(screen, seconds: 2) { rig in
                var waiting = 0
                var waitingDrawn = 0
                var due = 0
                for session in rig.sessions {
                    let view = session.surfaceView
                    let state = view.hostFrame(present: false)
                    let pending = state == GHOSTTY_HOST_FRAME_PENDING || state == GHOSTTY_HOST_FRAME_HELD
                    if self.presenter.isWaiting(view) {
                        waiting += 1
                        if !pending { waitingDrawn += 1 }
                    }
                    if pending || view.frameOwnership.pendingAhead != nil { due += 1 }
                }
                if waiting > 0, waitingDrawn == waiting {
                    let first = since ?? ContinuousClock.now
                    since = first
                    streak += 1
                    if streak >= Watch.keptChecks, first.duration(to: .now) >= Watch.keptTime { keptDrawn = true }
                } else {
                    (streak, since) = (0, nil)
                }
                return waiting == 0 && due == 0
            }
            return (allDrawn, keptDrawn)
        }

        /// After a key's turn: Ghostty draws the sizes that turn gave it, before the frame that shows them.
        func draws() async {
            _ = await waitForDraws()
        }

        /// One frame of the gesture, after its step and its commit. Ghostty gets the time it needs to draw each
        /// terminal's frame of its pane's size; from then on a pass that keeps that frame waits for something else
        /// (``kept``). Then every terminal shows its pane's size with a frame of that size, and its program's page.
        func frame(_ what: String) async {
            frames += 1
            let label = "frame \(frames) (\(what))"
            if screen.sessions.allSatisfy({ TerminalResizeFullScreenProgramTests.atItsPanesSize($0) }) { inStep += 1 }
            let waited = await waitForDraws()
            if waited.kept { kept.append(label) }
            if !waited.drawn { undrawn.append(label) }
            for (index, session) in screen.sessions.enumerated() {
                let view = session.surfaceView
                let name = "\(label) p\(index + 1)"
                if !TerminalResizeFullScreenProgramTests.atItsPanesSize(session) {
                    let wanted = view.frameOwnership.wanted.map { Rig.text($0.size) } ?? "-"
                    notAtItsSize.append("\(name): \(Rig.text(view.bounds.size)), \(wanted)")
                }
                if let ink = TerminalCommitMotionFrameTests.ink(view.presentedFrame), ink < inkBefore[index] * 0.25 {
                    blank.append("\(name): text \(ink), \(inkBefore[index]) before")
                }
                if let line = TerminalResizeFullScreenProgramTests.firstLine(session),
                   !line.hasPrefix(TerminalResizeFullScreenProgramTests.rowPrefix) {
                    lostPicture.append("\(name): \(line.prefix(24))")
                }
            }
        }
    }

    /// Whether `color` is the sRGB colour `rgb` (to 1/255), opaque.
    static func sameColor(_ color: CGColor?, _ rgb: (UInt8, UInt8, UInt8)?) -> Bool {
        guard let rgb, let color, let srgb = NSColor(cgColor: color)?.usingColorSpace(.sRGB), srgb.alphaComponent == 1 else { return false }
        let parts = [srgb.redComponent, srgb.greenComponent, srgb.blueComponent].map { Int(($0 * 255).rounded()) }
        return parts == [Int(rgb.0), Int(rgb.1), Int(rgb.2)]
    }

    /// How every row of ``page(cols:rows:)`` starts, at any grid: the program's page, whole, clipped or padded.
    static let rowPrefix = "<xxx"

    /// One row of ``page(cols:rows:)`` at `cols` columns: text from the first column to the last.
    nonisolated static func row(_ cols: Int) -> String {
        "<" + String(repeating: "x", count: max(0, cols - 2)) + ">"
    }

    /// A full-screen program's page at `cols` x `rows`: the alternate screen, every row text from its first column to
    /// its last, drawn over what was there (no erase: no frame between an erase and the rows) with line wrap off (a
    /// page drawn for a grid its terminal no longer has stays one line per row). So the page of another grid is another
    /// picture than this one clipped (no ">" at its right edge) or padded (blank after ">").
    nonisolated static func page(cols: Int, rows: Int) -> Data {
        guard cols >= 2, rows >= 1 else { return Data() }
        let lines = Array(repeating: row(cols), count: rows)
        return Data(("\u{1B}[?1049h\u{1B}[?7l\u{1B}[H" + lines.joined(separator: "\r\n")).utf8)
    }

    /// A full-screen program's picture at `cols` x `rows`: the alternate screen, cleared, a ring on its edges.
    nonisolated static func ring(cols: Int, rows: Int) -> Data {
        guard cols >= 2, rows >= 2 else { return Data() }
        let edge = "+" + String(repeating: "-", count: cols - 2) + "+"
        let middle = "|" + String(repeating: " ", count: cols - 2) + "|"
        let lines = [edge] + Array(repeating: middle, count: rows - 2) + [edge]
        return Data(("\u{1B}[?1049h\u{1B}[H\u{1B}[2J" + lines.joined(separator: "\r\n")).utf8)
    }
}
