import CmuxMobileModel
import Testing
@testable import CmuxMobileChief

/// Aziz, 2026-12-05, Home on his TestFlight build with an "Updating…" capsule floating over the tab
/// bar: "also the updating chip below is redundant ui. we already have a toast in the app that's also
/// used in chief and says "Reconnecting", so we should use that same toast as well when updating is
/// happening". Home's kept rows say "Updating…" in its one top toast (``HomeToast/updating``), once
/// their update has run the shared quiet bound (Home's `updatingGate`); a connection toast wins over
/// it, and a pull's wheel replaces it.
@Suite struct HomeUpdatingToastTests {
    /// Kept rows whose update has run the bound: the toast says Updating….
    @Test func keptRowsUpdatingPastTheBoundSayUpdating() {
        #expect(HomeToast.make(status: nil, keptRowsShow: true, pulling: false, updating: true) == .updating)
    }

    /// Before the bound (a quick refresh), nothing.
    @Test func aQuickUpdateSaysNothing() {
        #expect(HomeToast.make(status: nil, keptRowsShow: true, pulling: false, updating: false) == nil)
    }

    /// A pull to refresh shows only its wheel (#74996): no Updating… while it turns.
    @Test func aPullShowsOnlyItsWheel() {
        #expect(HomeToast.make(status: nil, keptRowsShow: true, pulling: true, updating: true) == nil)
        let pullRetry = HomeConnectionStatus.make(linkDown: false, macOnline: true, failed: false, retrying: true, macName: "Studio")
        #expect(HomeToast.make(status: pullRetry, keptRowsShow: true, pulling: true, updating: true) == nil)
    }

    /// One toast at a time: every connection state wins over Updating… (it says more, or has Retry).
    @Test func aConnectionToastWinsOverUpdating() {
        let retry = HomeConnectionStatus.make(linkDown: false, macOnline: true, failed: false, retrying: true, macName: "Studio")
        #expect(HomeToast.make(status: retry, keptRowsShow: true, pulling: false, updating: true) == .reconnecting)
        let dropped = HomeConnectionStatus.make(linkDown: true, macOnline: true, failed: false, retrying: false, macName: "Studio")
        #expect(HomeToast.make(status: dropped, keptRowsShow: true, pulling: false, updating: true) == .unreachable)
        let asleep = HomeConnectionStatus.make(linkDown: true, macOnline: false, failed: false, retrying: false, macName: "Studio")
        #expect(HomeToast.make(status: asleep, keptRowsShow: true, pulling: false, updating: true) == .macOffline)
        let failed = HomeConnectionStatus.make(linkDown: false, macOnline: true, failed: true, retrying: false, macName: "Studio")
        #expect(HomeToast.make(status: failed, keptRowsShow: true, pulling: false, updating: true) == .refreshFailed)
    }

    /// No rows on screen: the page's own note says it loads (no toast over nothing).
    @Test func noToastWithoutKeptRows() {
        #expect(HomeToast.make(status: nil, keptRowsShow: false, pulling: false, updating: true) == nil)
    }

    /// The note the toast follows: kept rows are updating; the Mac's own rows are not.
    @Test func onlyKeptRowsAreUpdating() {
        #expect(HomeListNote.make(rows: [], showingKept: true, homeMacID: "m", macsMayExist: true,
                                  searching: false, failing: false) == .updating)
        #expect(HomeListNote.make(rows: [], showingKept: false, homeMacID: "m", macsMayExist: true,
                                  searching: false, failing: false) == .none)
        #expect(HomeListNote.make(rows: [], showingKept: true, homeMacID: "m", macsMayExist: true,
                                  searching: false, failing: true) == .none, "a failure's toast says it")
    }
}
