import Darwin
@testable import CmuxNextUpdater
import Foundation
import Testing

/// The make-before-break update relaunch's rules (RFD 0082 path 1): the Swift mirror answers until the pinned app FFI
/// release carries `cmux_update_handoff.h`, so it is held to the Rust crate's cases
/// (cmux-tui/crates/cmux-update-handoff-core/tests/rules.rs).
@Suite struct UpdateHandoffTests {
    typealias Rules = UpdateHandoffRules

    @Test func aRelaunchGoesBesideOnlyWhenNothingStopsIt() {
        #expect(Rules.plan(.init()) == .init(beside: true, reason: "beside"))
        #expect(Rules.plan(.init(disabled: true)).reason == "disabled")
        #expect(Rules.plan(.init(hasBundle: false)).reason == "no_bundle")
        #expect(Rules.plan(.init(sparkleStaged: true)).reason == "sparkle_staged")
        #expect(Rules.plan(.init(unsavedDocuments: true)).reason == "unsaved_documents")
        #expect(Rules.plan(.init(automatic: true)).reason == "automatic")
        #expect(Rules.plan(.init(disabled: true, unsavedDocuments: true)).reason == "disabled", "the first reason wins")
    }

    @Test func theNewCopyIsReadyOnceItsRestoreEndedWithAWindow() {
        #expect(!Rules.ready(daemonLoaded: false, restore: .restored, windows: 1).ready)
        #expect(Rules.ready(daemonLoaded: true, restore: .restoring, windows: 1).reason == "restore")
        #expect(Rules.ready(daemonLoaded: true, restore: .restored, windows: 0).reason == "windows")
        #expect(Rules.ready(daemonLoaded: true, restore: .restored, windows: 2).ready)
        #expect(Rules.ready(daemonLoaded: true, restore: .gaveUp, windows: 1).ready, "a restore that gave up keeps its launch window")
        #expect(Rules.ready(daemonLoaded: true, restore: .waitingLaunch, windows: 2).ready, "nothing to apply: the launch window stays")
    }

    @Test func theOldCopyLeavesOnlyAfterTheNewOneIsReady() {
        #expect(Rules.oldNext(.waitingReady, .ready, elapsed: .zero) == (.waitingShown, .postLeaving))
        #expect(Rules.oldNext(.waitingReady, .tick, elapsed: .milliseconds(9_999)) == (.waitingReady, .wait))
        #expect(Rules.oldNext(.waitingReady, .tick, elapsed: Rules.readyDeadline) == (.fellBack, .fallBack("ready_timeout")))
        #expect(Rules.oldNext(.waitingReady, .newExited, elapsed: .zero) == (.fellBack, .fallBack("new_exited")))
        #expect(Rules.oldNext(.waitingReady, .shown, elapsed: .zero) == (.waitingReady, .wait), "shown before ready is ignored")
        #expect(Rules.oldNext(.waitingShown, .shown, elapsed: .zero) == (.quitting, .hideAndQuit))
        #expect(Rules.oldNext(.waitingShown, .tick, elapsed: Rules.shownDeadline) == (.quitting, .hideAndQuit))
        #expect(Rules.oldNext(.waitingShown, .newExited, elapsed: .zero) == (.fellBack, .fallBack("new_exited")))
        #expect(Rules.oldNext(.quitting, .newExited, elapsed: .zero) == (.quitting, .wait))
    }

    @Test func theNewCopyShowsOnLeavingAndOwnsTheAppOnceTheOldExited() {
        #expect(Rules.newNext(.restoring, .ready, elapsed: .zero) == (.readySent, .postReady))
        #expect(Rules.newNext(.restoring, .leaving, elapsed: .zero) == (.restoring, .wait), "leaving before ready is ignored")
        #expect(Rules.newNext(.readySent, .leaving, elapsed: .zero) == (.shown, .show))
        #expect(Rules.newNext(.shown, .oldExited, elapsed: .zero) == (.owner, .claim))
        #expect(Rules.newNext(.readySent, .oldExited, elapsed: .zero) == (.owner, .showAndClaim))
        #expect(Rules.newNext(.readySent, .abort, elapsed: .zero) == (.gone, .exit("abort")))
        #expect(Rules.newNext(.shown, .abort, elapsed: .zero) == (.gone, .exit("quit_refused")))
        #expect(Rules.newNext(.readySent, .tick, elapsed: Rules.newGiveUp) == (.gone, .exit("old_silent")))
        #expect(Rules.newNext(.shown, .tick, elapsed: .seconds(60)) == (.shown, .wait), "a shown copy never gives up")
    }

    @Test func theNewCopyShowsOnceEveryVisiblePaneDrewLiveOrAStill() {
        let home = Rules.PaneFact(name: "home"), browser = Rules.PaneFact(name: "browser")
        #expect(Rules.drawn([], elapsed: .zero) == .show, "no pane: nothing to wait for")
        #expect(Rules.drawn([home, browser], elapsed: .milliseconds(100)) == .wait)
        #expect(Rules.drawn([.init(name: "home", painted: true), browser], elapsed: .milliseconds(100)) == .wait)
        #expect(Rules.drawn([.init(name: "home", painted: true), .init(name: "browser", still: true)], elapsed: .milliseconds(100)) == .show,
                "a browser pane drew once the old copy's still of its page is up")
    }

    @Test func theNewCopyShowsOnTimeoutNamingThePanesThatDrewNothing() {
        let panes = [Rules.PaneFact(name: "home"), .init(name: "terminal", painted: true), .init(name: "browser")]
        #expect(Rules.drawn(panes, elapsed: Rules.drawnCap - .milliseconds(1)) == .wait)
        #expect(Rules.drawn(panes, elapsed: Rules.drawnCap) == .showOnTimeout(["home", "browser"]))
    }

    @Test func theOldCopyWaitsForShownPastTheNewCopysCap() {
        #expect(Rules.shownDeadline > Rules.drawnCap, "the old copy outwaits the new copy's own cap, so it never quits on an unshown copy")
        #expect(Rules.oldNext(.waitingShown, .tick, elapsed: Rules.drawnCap) == (.waitingShown, .wait))
        #expect(Rules.oldNext(.waitingShown, .tick, elapsed: Rules.shownDeadline) == (.quitting, .hideAndQuit))
    }

    @Test func onlyAHandoffLaunchNamesAnOldCopy() {
        #expect(UpdateHandoffArrival.oldPID(arguments: ["cmux", "--cmux-handoff-from", "4242"]) == 4242)
        #expect(UpdateHandoffArrival.oldPID(arguments: ["cmux"]) == nil)
        #expect(UpdateHandoffArrival.oldPID(arguments: ["cmux", "--cmux-handoff-from"]) == nil)
        #expect(UpdateHandoffArrival.oldPID(arguments: ["cmux", "--cmux-handoff-from", "x"]) == nil)
        #expect(UpdateHandoffArrival.oldPID(arguments: ["cmux", "--cmux-handoff-from", "1"]) == nil, "never launchd")
        #expect(UpdateHandoffArrival.oldPID(arguments: ["cmux", "--cmux-handoff-from", String(getpid())]) == nil, "never itself")
    }

    @Test func notesAreNamedForTheOldCopy() {
        #expect(UpdateHandoffNotes.name(.ready, oldPID: 77) == "com.cmuxterm.next.handoff.77.ready")
    }

    @Test func aGuardDecisionCarriesTheOldCopy() {
        #expect(SingleInstanceGuard.Decision.arrive(from: 77) != .launch)
        #expect(SingleInstanceGuard(bundleIdentifier: "b", environment: [:], arguments: ["x"]).arguments == ["x"])
    }
}
