import AppKit
import CmuxNextAgentPane
@testable import CmuxNextApp
@testable import CmuxNextDesign
@testable import CmuxNextTerminal
import CmuxNextTestSupport
import CmuxNextWakeupsTestSupport
import Foundation
import Testing

/// A terminal that has shown no frame yet has no picture: a tab made while another showed and never shown itself (a run
/// of new tabs under a held key), a terminal in a workspace not shown since launch. A pane that showed it at once showed
/// the terminal's ground with no text and no cursor until its renderer's first frame: a close that revealed such a tab
/// left the pane blank, and a switch to such a workspace showed its tab strip over an empty page. It says it waits for
/// its first frame, as a chat or a page that never painted does, so the pane keeps the tab it showed and the window the
/// workspace it showed until that frame is on its layer. Counts only: what the pane and the window draw after each
/// step, and the limit the hold asks of its clock.
@MainActor @Suite(.serialized, .closesItsWindows) struct TerminalAwaitsItsFirstFrameTests {
    typealias Pane = TabSwitchNoBlankFrameTests.Pane
    typealias Window = WorkspaceSwitchRedrawHoldTests

    /// A terminal whose surface is made and has shown nothing. `drawing` false keeps its renderer from drawing (as for a
    /// terminal that is not shown), so its only frames are the ones a test reports.
    final class Terminal {
        let io = ScriptedTerminalIO()
        let session: TerminalSession
        var host: TerminalHostView { session.view }
        var presents: TerminalPresents { session.surfaceView.bridge.takeUnretainedValue().presents }

        init(drawing: Bool = false) {
            session = TerminalSession(io: io, initialFrame: NSRect(x: 0, y: 0, width: 640, height: 400), initialScale: 2)
            session.isRenderingSuspended = !drawing
            session.view.frame = NSRect(x: 0, y: 0, width: 640, height: 400)
        }

        /// Ghostty's present callback: a frame became the layer's contents. `sequence` 0 is a frame a display pass drew
        /// on the main thread, above 0 one the renderer drew.
        func shows(sequence: UInt64) {
            presents.record(TerminalPresents.Present(widthPixels: 1280, heightPixels: 800, reason: .resize, sequence: sequence, hostTime: 1))
        }

        /// Lets what a present queued on the main queue run, and its window's presenter pass (a size the reveal gave
        /// the surface lands there); true once `condition` holds (no sleep, no wall wait past 2 s).
        func settles(_ condition: () -> Bool) async -> Bool {
            let by = ContinuousClock.now + .seconds(2)
            while !condition(), ContinuousClock.now < by {
                session.surfaceView.framePresenter?.pass()
                await Task.yield()
            }
            return condition()
        }

        func close() {
            io.finish()
            session.close()
        }
    }

    /// A pane that shows a tab, then `terminal`'s, its hold's limit on a clock that never passes by itself.
    static func swapped(to terminal: Terminal, in pane: Pane) -> (before: NSView, clock: ManualClock) {
        let clock = ManualClock()
        pane.pane.paintHold.clock = clock
        let before = NSView()
        pane.select(before)
        pane.select(terminal.host)
        return (before, clock)
    }

    /// A tab's close shows the tab behind it, and one made in a run of new tabs has no frame: the pane keeps the tab it
    /// showed until the terminal's renderer shows one (a close's kept picture asks this same gate of the tab it reveals).
    @Test func aPaneKeepsTheTabItShowedUntilATerminalWithNoFrameShowsItsFirst() async throws {
        let pane = Pane(), terminal = Terminal()
        defer { terminal.close(); pane.tearDown() }
        try #require(terminal.session.surfaceView.surface != nil, "libghostty created no surface")
        let (before, _) = Self.swapped(to: terminal, in: pane)
        #expect(pane.pane.paintHold.kept === before, "the pane dropped the tab it showed for a terminal with no frame")
        #expect(pane.shown.contains { $0 === before } && !pane.shown.contains { $0 === terminal.host },
                "the pane showed a terminal with no frame: its ground with no text and no cursor")
        terminal.shows(sequence: 1)
        #expect(await terminal.settles { pane.pane.paintHold.kept == nil }, "its first frame showed and the pane still kept the tab before")
        pane.pane.layoutSubtreeIfNeeded()
        #expect(pane.shown.contains { $0 === terminal.host } && !pane.shown.contains { $0 === before },
                "the terminal does not show alone once its first frame is on its layer")
    }

    /// The frame a display pass draws on the main thread can come before the renderer built any cells: it does not end
    /// the wait by itself. It holds the cells when no frame of the renderer follows it, so it counts once its commit is
    /// reported.
    @Test func aFrameDrawnOnTheMainThreadCountsOnceItsCommitIsReported() async throws {
        let pane = Pane(), terminal = Terminal()
        defer { terminal.close(); pane.tearDown() }
        try #require(terminal.session.surfaceView.surface != nil, "libghostty created no surface")
        let (before, _) = Self.swapped(to: terminal, in: pane)
        let surface = terminal.session.surfaceView
        surface.framePresenter?.pass() // a size the reveal gave the surface lands: nothing else holds what waits on it
        try #require(pane.pane.paintHold.kept === before, "the pane dropped the tab it showed for a terminal with no frame")
        // In one turn, so no refresh of the window's presenter comes between the steps.
        terminal.shows(sequence: 0)
        surface.resolveRevealRedraws() // what its present asks of the main thread
        #expect(pane.pane.paintHold.kept === before, "a frame drawn on the main thread ended the wait: it may hold no cells")
        surface.hostFrameCommitted()
        #expect(await terminal.settles { pane.pane.paintHold.kept == nil }, "its commit was reported and the pane still kept the tab before")
    }

    /// A workspace not shown since launch: the window keeps the workspace it showed until the terminal's first frame.
    @Test func theWindowKeepsTheWorkspaceItShowedUntilATerminalWithNoFrameShowsItsFirst() async throws {
        let (window, root) = Window.root()
        let terminal = Terminal()
        defer { terminal.close(); window.close() }
        try #require(terminal.session.surfaceView.surface != nil, "libghostty created no surface")
        root.paintHold.clock = ManualClock() // the hold's limit never passes by itself
        let old = Window.workspace(NSView()), new = Window.workspace(terminal.host)
        Window.show(old, in: root)
        root.show(new)
        #expect(new.alphaValue == 0 && !old.isHidden, "the window showed a workspace whose terminal has no frame: its strip over an empty page")
        terminal.shows(sequence: 1)
        #expect(await terminal.settles { new.alphaValue == 1 && old.isHidden }, "its terminal's first frame showed and the window still kept the workspace before")
    }

    /// A terminal that shows a notice (its process ended, its link is lost) has something to show: it never waits for a
    /// first frame, and a notice that shows while a pane waits for a terminal's first frame ends that wait. Shown at
    /// another size than its own, it still waits for its frame at that size, as any terminal does: the short limit of a
    /// new size, never the usual one of a first frame.
    @Test func aTerminalThatShowsANoticeAnswersAtOnce() async throws {
        let pane = Pane(), noticed = Terminal(), waiting = Terminal()
        defer { noticed.close(); waiting.close(); pane.tearDown() }
        try #require(noticed.session.surfaceView.surface != nil, "libghostty created no surface")
        noticed.host.showStatus(.exited)
        try #require(noticed.host.statusText != nil, "the label of a process that ended shows at once")
        #expect(!noticed.host.awaitsFirstPaint && !noticed.host.neverPainted, "a terminal that shows a notice waits for a frame")
        let (before, clock) = Self.swapped(to: noticed, in: pane)
        if pane.pane.paintHold.kept === before {
            try await clock.waitForSleeper()
            #expect(clock.sleeperDeadlines.map(\.offset) == [.milliseconds(100)], "a terminal that shows a notice waited as for a first frame")
            clock.advance(by: .milliseconds(100))
        }
        #expect(await noticed.settles { pane.pane.paintHold.kept == nil }, "the pane kept the tab before past a new size's limit for a terminal that shows its notice")
        pane.pane.layoutSubtreeIfNeeded()
        #expect(pane.shown.contains { $0 === noticed.host } && !pane.shown.contains { $0 === before })

        pane.select(waiting.host)
        try #require(pane.pane.paintHold.kept === noticed.host, "the pane dropped the tab it showed for a terminal with no frame")
        try #require(waiting.session.surfaceView.frameOwnership.firstFrameWaits, "the reveal does not wait for the terminal's first frame")
        waiting.host.showStatus(.exited)
        #expect(!waiting.session.surfaceView.frameOwnership.firstFrameWaits && !TerminalFirstFrame.awaits(waiting.host),
                "its notice showed and the reveal still waits for its first frame")
    }

    /// A terminal that never shows a frame ends its hold at the hold's usual limit, the one a page that never paints
    /// gets, not at the 100 ms a new size gets.
    @Test func aTerminalThatNeverShowsAFrameEndsAtTheHoldsLimit() async throws {
        let pane = Pane(), terminal = Terminal()
        defer { terminal.close(); pane.tearDown() }
        try #require(terminal.session.surfaceView.surface != nil, "libghostty created no surface")
        #expect(terminal.host.paintHoldLimit == nil, "a terminal with no frame asks a limit of its own")
        let (before, clock) = Self.swapped(to: terminal, in: pane)
        try #require(pane.pane.paintHold.kept === before, "the pane dropped the tab it showed for a terminal with no frame")
        try await clock.waitForSleeper()
        #expect(clock.sleeperDeadlines.map(\.offset) == [PanePaintHold.limit], "its hold's limit is not the hold's usual one")
        clock.advance(by: PanePaintHold.limit)
        #expect(await terminal.settles { pane.pane.paintHold.kept == nil }, "a terminal that never showed a frame kept the tab before past the limit")
        pane.pane.layoutSubtreeIfNeeded()
        #expect(pane.shown.contains { $0 === terminal.host })
    }

    /// The same with a terminal that draws: no frame is reported by the test, and the hold's limit never passes, so only
    /// a frame of the real renderer, drawn while its pane keeps it unseen, ends the wait.
    @Test func aDrawingTerminalsOwnFirstFrameEndsTheWait() async throws {
        _ = NSApplication.shared
        let drew = WindowDrawPolicy.drawsWhenOccluded
        WindowDrawPolicy.drawsWhenOccluded = true
        defer { WindowDrawPolicy.drawsWhenOccluded = drew }
        let pane = Pane(), terminal = Terminal(drawing: true)
        defer { terminal.close(); pane.tearDown() }
        try #require(terminal.session.surfaceView.surface != nil, "libghostty created no surface")
        terminal.io.send(.output(Data("you@mac ~ % ".utf8)))
        #expect(terminal.presents.count == 0, "a terminal never shown showed a frame")
        let (before, _) = Self.swapped(to: terminal, in: pane)
        try #require(pane.pane.paintHold.kept === before, "the pane dropped the tab it showed for a terminal with no frame")
        try await EvictedTerminalRevealFrameTests.drawn(terminal.session)
        #expect(await terminal.settles { pane.pane.paintHold.kept == nil }, "the terminal drew its first frame and the pane still kept the tab before")
        #expect(terminal.presents.count > 0)
    }
}
