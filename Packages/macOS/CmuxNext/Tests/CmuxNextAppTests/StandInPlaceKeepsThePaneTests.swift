import AppKit
import CmuxNextAgentPane
@testable import CmuxNextApp
@testable import CmuxNextTerminal
import CmuxNextTestSupport
import CmuxNextWakeupsTestSupport
import Testing

/// A new terminal tab's terminal is made right after its key's frame (`AfterKeyFrameGate`), so in that frame its pane
/// had nothing to show for it: it dropped the tab it showed and showed its bare ground, then the new terminal's ground
/// with no text and no cursor until that terminal's first frame. A place stands for the content that comes
/// (``PaneStandInPlace``): the pane's hold keeps the tab the pane showed from the key's frame on, hands that picture on
/// when the terminal takes the place, and lets it go at the terminal's first frame or at the hold's usual limit.
/// Counts only: what the pane draws after each step, and the limit the hold asks of its clock.
@MainActor @Suite(.serialized, .closesItsWindows) struct StandInPlaceKeepsThePaneTests {
    typealias Pane = TabSwitchNoBlankFrameTests.Pane
    typealias Terminal = TerminalAwaitsItsFirstFrameTests.Terminal

    /// `pane` shows `terminal`, which has drawn; its hold's limit runs on a clock that never passes by itself.
    static func showing(_ terminal: Terminal, in pane: Pane) -> ManualClock {
        let clock = ManualClock()
        pane.pane.paintHold.clock = clock
        terminal.shows(sequence: 1)
        pane.select(terminal.host)
        return clock
    }

    /// No view the pane draws now holds a terminal's frame: a person sees its ground, or a terminal's with nothing on it.
    static func isBare(_ pane: Pane) -> Bool {
        !pane.shown.contains { ($0 as? TerminalHostView).map { !TerminalFirstFrame.awaits($0) } ?? false }
    }

    /// The key's frame, then the frame in which the new terminal is made, then its first frame: the pane shows the
    /// terminal it showed before the key in each one until the new terminal has drawn.
    @Test func aPaneKeepsTheTabItShowedFromTheKeysFrameToTheNewTerminalsFirstFrame() async throws {
        let pane = Pane(), before = Terminal(), new = Terminal()
        defer { before.close(); new.close(); pane.tearDown() }
        try #require(before.session.surfaceView.surface != nil && new.session.surfaceView.surface != nil, "libghostty created no surface")
        _ = Self.showing(before, in: pane)
        var bare = 0, frames = 0
        func look() { frames += 1; if Self.isBare(pane) { bare += 1 } }
        look()
        // The key's frame: the new tab's terminal is not made yet, and its place stands for it.
        let place = try #require(PaneStandInPlace.keeping(pane.pane.hostsContent, waits: true), "a pane that shows a tab got no place to keep it by")
        pane.select(place)
        look()
        #expect(pane.pane.paintHold.kept === before.host, "the key's frame dropped the tab the pane showed")
        // Right after that frame the terminal is made and takes the place. It has shown no frame.
        pane.select(new.host)
        look()
        #expect(pane.pane.paintHold.kept === before.host, "the pane dropped the tab it showed when the new terminal was made")
        #expect(place.superview == nil && !pane.shown.contains { $0 === new.host }, "the place stayed, or a terminal with no frame shows")
        new.shows(sequence: 1)
        #expect(await new.settles { pane.pane.paintHold.kept == nil }, "the new terminal's first frame showed and the pane still kept the tab before")
        pane.pane.layoutSubtreeIfNeeded()
        look()
        #expect(bare == 0, "\(bare) of \(frames) frames, from the key's frame to the new terminal's first, showed the pane with no terminal's frame in it")
        #expect(pane.shown.contains { $0 === new.host } && !pane.shown.contains { $0 === before.host }, "the new terminal does not show alone after its first frame")
    }

    /// A place whose terminal never comes ends at the hold's usual limit, and a terminal that comes after that still
    /// takes the place: nothing of the place is left in the pane.
    @Test func aPlaceWhoseTerminalDoesNotComeEndsAtTheHoldsUsualLimit() async throws {
        let pane = Pane(), before = Terminal(), late = Terminal()
        defer { before.close(); late.close(); pane.tearDown() }
        try #require(before.session.surfaceView.surface != nil && late.session.surfaceView.surface != nil, "libghostty created no surface")
        let clock = Self.showing(before, in: pane)
        let place = try #require(PaneStandInPlace.keeping(pane.pane.hostsContent, waits: true))
        pane.select(place)
        try #require(pane.pane.paintHold.kept === before.host, "the key's frame dropped the tab the pane showed")
        try await clock.waitForSleeper()
        #expect(clock.sleeperDeadlines.map(\.offset) == [PanePaintHold.limit], "the place's hold is not bounded by the hold's usual limit")
        clock.advance(by: PanePaintHold.limit)
        #expect(await before.settles { pane.pane.paintHold.kept == nil }, "a place whose terminal never came kept the tab before past the limit")
        pane.select(late.host)
        late.shows(sequence: 1)
        #expect(await late.settles { pane.pane.paintHold.kept == nil && place.superview == nil }, "the terminal that came late did not take the place")
        pane.pane.layoutSubtreeIfNeeded()
        #expect(pane.shown.contains { $0 === late.host })
    }

    /// New tabs under a held key: each key's place and each terminal made after it hand the same picture on, so the
    /// pane shows the terminal from before the run until one of the new ones has drawn, and never a tab it passed over.
    @Test func aRunOfNewTabsKeepsThePictureFromBeforeTheRun() async throws {
        let pane = Pane(), before = Terminal(), first = Terminal(), second = Terminal()
        defer { before.close(); first.close(); second.close(); pane.tearDown() }
        try #require([before, first, second].allSatisfy { $0.session.surfaceView.surface != nil }, "libghostty created no surface")
        _ = Self.showing(before, in: pane)
        var bare = 0, frames = 0
        for terminal in [first, second] {
            let place = try #require(PaneStandInPlace.keeping(pane.pane.hostsContent, waits: true))
            for view in [place, terminal.host] {
                pane.select(view)
                frames += 1
                if Self.isBare(pane) { bare += 1 }
                #expect(pane.pane.paintHold.kept === before.host, "the run dropped the picture from before it at frame \(frames)")
            }
        }
        #expect(!pane.shown.contains { $0 === first.host }, "a tab the run passed over shows")
        second.shows(sequence: 1)
        #expect(await second.settles { pane.pane.paintHold.kept == nil }, "the last tab's first frame showed and the pane still kept the tab before the run")
        pane.pane.layoutSubtreeIfNeeded()
        #expect(bare == 0, "\(bare) of \(frames) frames of the run showed the pane with no terminal's frame in it")
        #expect(pane.shown.contains { $0 === second.host } && !pane.shown.contains { $0 === first.host || $0 === before.host })
    }

    /// A pane with nothing to keep, and a tab whose content does not wait for its key's frame, get no place; and a place
    /// answers what waits for it when it leaves its pane.
    @Test func onlyAPaneThatShowsATabWhoseNextContentWaitsGetsAPlace() {
        #expect(PaneStandInPlace.keeping(false, waits: true) == nil, "a pane that shows nothing has nothing to keep")
        #expect(PaneStandInPlace.keeping(true, waits: false) == nil, "content that is made in its key's turn needs no place")
        let place = PaneStandInPlace(), host = NSView()
        var answered = 0
        place.whenFirstPainted { answered += 1 }
        host.addSubview(place)
        #expect(place.awaitsFirstPaint && answered == 0, "a place in its pane answered")
        place.removeFromSuperview()
        #expect(answered == 1, "a place that left its pane left its waiter unanswered")
    }
}
