@testable import CmuxNextBrowser
import CmuxNextWakeupsTestSupport
import Testing

/// A switch from a browser tab to a tab that has not painted kept the browser's toolbar on screen (the pane's paint
/// hold) over a page area that had already been emptied: the page was told hidden in the key's own turn, the toolbar
/// with the old address left up to half a second later (film of 2026-12-07: page area emptied 8 refreshes after the
/// key, the address row 25 refreshes after that). The hide is owed while the pane withdraws the tab, and applied when
/// the view that still shows the page leaves, in the same turn when nothing keeps it, and after its limit whatever
/// happened: no page stays shown past that.
@MainActor
struct OwedPageHidesTests {
    private final class Rig {
        let clock = ManualClock()
        var rows: [String] = []
        var hidden = 0
        /// The work a hold took to run when the kept view leaves (`settle`'s `wait` said true).
        var atHoldEnd: [() -> Void] = []
        lazy var hides: OwedPageHides = {
            let hides = OwedPageHides { [unowned self] key, event in rows.append("\(key) \(event)") }
            hides.clock = clock
            return hides
        }()

        /// The pane withdraws `key`: the lifecycle's conceal asks for the hide inside it.
        func withdraw(_ key: String, owing: Bool, limit: Duration = .milliseconds(500)) {
            hides.owing(owing ? key : nil, limit: limit) { hides.hide(key) { [unowned self] in hidden += 1 } }
        }

        func settle(_ key: String, held: Bool) {
            hides.settle(key) { [unowned self] hide in
                if held { atHoldEnd.append(hide) }
                return held
            }
        }

        func endHold() {
            let work = atHoldEnd
            atHoldEnd = []
            work.forEach { $0() }
        }

        /// Lets a timer's hop to the main actor run.
        func turn() async { for _ in 0..<50 { await Task.yield() } }
    }

    @Test func aHideNoPaneAskedToOweIsAppliedAtOnce() {
        let rig = Rig()
        rig.withdraw("a", owing: false)
        #expect(rig.hidden == 1)
        #expect(!rig.hides.owes("a"))
        #expect(rig.rows.isEmpty, "a plain hide journalled \(rig.rows)")
    }

    @Test func aHideOwedForAnotherTabIsAppliedAtOnce() {
        let rig = Rig()
        rig.hides.owing("b", limit: .milliseconds(500)) { rig.hides.hide("a") { rig.hidden += 1 } }
        #expect(rig.hidden == 1)
        #expect(!rig.hides.owes("a"))
    }

    @Test func anOwedHideWithNothingKeepingTheViewIsAppliedWhenThePaneSettlesIt() {
        let rig = Rig()
        rig.withdraw("a", owing: true)
        #expect(rig.hidden == 0, "the page was hidden before the pane knew whether it keeps its view")
        #expect(rig.hides.owes("a"))
        rig.settle("a", held: false)
        #expect(rig.hidden == 1, "nothing keeps the view: the page hides in the turn of the switch, as before")
        #expect(!rig.hides.owes("a"))
        #expect(rig.rows.first == "a page-hide owed")
        #expect(rig.rows.last?.hasPrefix("a page-hide applied by=settle ms=") == true, "journalled \(rig.rows)")
    }

    @Test func anOwedHideWaitsForTheHoldThatKeepsThePagesView() async throws {
        let rig = Rig()
        rig.withdraw("a", owing: true)
        rig.settle("a", held: true)
        #expect(rig.hidden == 0, "the page left while its toolbar was still on screen")
        #expect(rig.hides.owes("a"))
        rig.endHold()
        #expect(rig.hidden == 1, "the page did not leave with the view that showed it")
        #expect(rig.rows.last?.hasPrefix("a page-hide applied by=hold ms=") == true, "journalled \(rig.rows)")
        // The bound that was pending does not hide it a second time.
        rig.clock.advance(by: .seconds(2))
        await rig.turn()
        #expect(rig.hidden == 1)
    }

    @Test func noPageStaysShownPastTheLimitWhenTheHoldNeverSaysItEnded() async throws {
        let rig = Rig()
        rig.withdraw("a", owing: true, limit: .milliseconds(500))
        rig.settle("a", held: true) // a hold that is cancelled drops its work without running it
        try await rig.clock.waitForSleeper()
        rig.clock.advance(by: .milliseconds(499))
        await rig.turn()
        #expect(rig.hidden == 0)
        rig.clock.advance(by: .milliseconds(1))
        await rig.turn()
        #expect(rig.hidden == 1, "a browser page stayed shown past the hold's limit")
        #expect(!rig.hides.owes("a"))
        #expect(rig.rows.last?.hasPrefix("a page-hide applied by=limit ms=") == true, "journalled \(rig.rows)")
        // The hold's late end finds nothing to do.
        rig.endHold()
        #expect(rig.hidden == 1)
    }

    @Test func noPageStaysShownPastTheLimitWhenThePaneNeverSettledIt() async throws {
        let rig = Rig()
        rig.withdraw("a", owing: true, limit: .milliseconds(500))
        try await rig.clock.waitForSleeper()
        rig.clock.advance(by: .milliseconds(500))
        await rig.turn()
        #expect(rig.hidden == 1, "a hide the pane never settled was never applied")
    }

    @Test func aTabShownAgainOwesNothing() async throws {
        let rig = Rig()
        rig.withdraw("a", owing: true)
        rig.settle("a", held: true)
        rig.hides.shown("a")
        #expect(!rig.hides.owes("a"))
        rig.endHold()
        rig.clock.advance(by: .seconds(2))
        await rig.turn()
        #expect(rig.hidden == 0, "the page of a tab shown again was hidden by the switch it came back from")
        #expect(rig.rows.last == "a page-hide dropped")
    }

    /// The tab is left, shown again and left again while the first hold's work is still pending: that work belongs to
    /// the first hide and must not apply the second, whose own hold still shows the page.
    @Test func anEarlierHoldsEndDoesNotApplyALaterHide() async throws {
        let rig = Rig()
        rig.withdraw("a", owing: true)
        rig.settle("a", held: true)
        let first = rig.atHoldEnd
        rig.atHoldEnd = []
        rig.hides.shown("a")
        rig.withdraw("a", owing: true)
        rig.settle("a", held: true)
        first.forEach { $0() }
        #expect(rig.hidden == 0, "the first switch's hold hid the page the second one still shows")
        rig.endHold()
        #expect(rig.hidden == 1)
    }

    @Test func aPlainHideTakesThePlaceOfAnOwedOne() async throws {
        let rig = Rig()
        rig.withdraw("a", owing: true)
        rig.settle("a", held: true)
        rig.withdraw("a", owing: false) // hidden by something else meanwhile (its pane closed)
        #expect(rig.hidden == 1)
        #expect(!rig.hides.owes("a"))
        rig.endHold()
        rig.clock.advance(by: .seconds(2))
        await rig.turn()
        #expect(rig.hidden == 1, "the owed hide ran after a plain one had taken its place")
    }

    @Test func eachTabsHideIsOwedOnItsOwn() async throws {
        let rig = Rig()
        rig.withdraw("a", owing: true)
        rig.settle("a", held: true)
        rig.withdraw("b", owing: true)
        #expect(rig.hides.owes("a") && rig.hides.owes("b"))
        rig.settle("b", held: false)
        #expect(rig.hidden == 1, "settling one tab applied another's hide, or none")
        #expect(rig.hides.owes("a"))
        rig.endHold()
        #expect(rig.hidden == 2)
    }
}
