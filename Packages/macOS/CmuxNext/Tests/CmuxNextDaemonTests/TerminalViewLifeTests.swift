import Testing
@testable import CmuxNextDaemon

/// A parked terminal (its shell starts on its workspace's first show) said "Terminal lost: the session
/// shut down" with Restart Shell Here for the frames between its first show and the daemon's tree
/// naming the new shell: the tab is dead in the tree for those frames, while the daemon already answers
/// its view's attach with the new shell. A dead tab in restart is not ended to its view; one whose
/// restart failed is, with today's words and button.
@Suite struct TerminalViewLifeTests {
    @Test func aParkedTabInRestartIsNotEndedToItsView() {
        var life = TerminalViewLife()
        // Dead in the tree, parked, its restart in flight: the view is told nothing, at its making and after.
        #expect(life.take(dead: true, restarts: true) == .waits)
        #expect(!life.ended)
        #expect(life.take(dead: true, restarts: true) == .waits)
        #expect(life.waits, "in restart: its view reads a refused attach as restoring")
        // The tree names the new shell: an attach the daemon refused meanwhile opens again.
        #expect(life.take(dead: false, restarts: false) == .started)
        #expect(life.take(dead: false, restarts: false) == .same)
        #expect(!life.dead && !life.ended && !life.waits)
    }

    @Test func aFailedRestartIsEndedToItsViewAndStaysSoUntilTheTabRuns() {
        var life = TerminalViewLife()
        #expect(life.take(dead: true, restarts: true) == .waits)
        // The restart failed (the tab's cell stops drawing it as restarting): the dead look, once.
        #expect(life.take(dead: true, restarts: false) == .ended)
        #expect(life.ended && !life.waits, "a failed restart is not in flight")
        #expect(life.take(dead: true, restarts: false) == .same)
        // Asked again (Restart Shell Here, the next show): the view stays told until the tab runs.
        #expect(life.take(dead: true, restarts: true) == .same)
        #expect(life.ended)
        #expect(life.take(dead: false, restarts: false) == .revived)
        #expect(!life.ended)
    }

    @Test func aDeadTabThatNothingRestartsIsEndedAtOnce() {
        var life = TerminalViewLife()
        #expect(life.take(dead: false, restarts: false) == .same)
        #expect(life.take(dead: true, restarts: false) == .ended)
        #expect(life.take(dead: false, restarts: false) == .revived)
        // A running tab that dies into a restart (its host lost, the tab parked) is not ended either.
        #expect(life.take(dead: true, restarts: true) == .waits)
        #expect(life.take(dead: false, restarts: false) == .started)
    }
}
