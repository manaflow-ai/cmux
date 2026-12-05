@testable import CmuxTabsKit
import Testing

/// The current chip's tab menu: one menu per tap, native or the strip's own, never both
/// (`ChipMenuRace`; the two stacked on a loaded iPhone 17 Pro Max simulator, 2026-12-04).
///
/// Every mutating call is made outside `#expect`: the macro captures its subject immutably
/// ("cannot use mutating member on immutable value: '$0' is immutable"), so a mutating call inside
/// it does not compile.
struct ChipMenuRaceTests {
    @Test func aMenuUIKitAsksForInTimeIsTheNativeOne() {
        var race = ChipMenuRace()
        let tap = race.begin()
        let asked = race.configurationRequested()
        #expect(asked)
        let display = race.willDisplay()
        #expect(display == .shown)
        let fellBack = race.deadline(tap)
        #expect(!fellBack)
        #expect(race.phase == .shown)
    }

    /// The stack: UIKit asked only after the strip's own menu opened. Its menu is refused, and one
    /// that comes up anyway is closed.
    @Test func aLateAskAfterTheFallbackGetsNoMenu() {
        var race = ChipMenuRace()
        let tap = race.begin()
        let fellBack = race.deadline(tap)
        #expect(fellBack)
        #expect(race.phase == .fellBack)
        let asked = race.configurationRequested()
        #expect(!asked)
        let display = race.willDisplay()
        #expect(display == .close)
    }

    /// Once UIKit has asked, its menu is on its way, however busy the main thread: the strip's own
    /// never opens on top of it.
    @Test func aMenuUIKitAskedForNeverFallsBack() {
        var race = ChipMenuRace()
        let tap = race.begin()
        let asked = race.configurationRequested()
        #expect(asked)
        let fellBack = race.deadline(tap)
        #expect(!fellBack)
        let display = race.willDisplay()
        #expect(display == .shown)
    }

    /// A deadline from an earlier tap does nothing to the newest one.
    @Test func anEarlierTapsDeadlineIsIgnored() {
        var race = ChipMenuRace()
        let first = race.begin()
        let second = race.begin()
        let firstFellBack = race.deadline(first)
        #expect(!firstFellBack)
        #expect(race.phase == .waiting)
        let secondFellBack = race.deadline(second)
        #expect(secondFellBack)
    }

    /// A new tap after a fallback asks UIKit again, and its menu may come up natively.
    @Test func aNewTapAfterAFallbackCanBeNative() {
        var race = ChipMenuRace()
        let first = race.begin()
        let fellBack = race.deadline(first)
        #expect(fellBack)
        _ = race.begin()
        let asked = race.configurationRequested()
        #expect(asked)
        let display = race.willDisplay()
        #expect(display == .shown)
    }

    /// The menu's own later display callbacks (and none before a tap) change nothing.
    @Test func displaysWithNoWaitingTapAreIgnored() {
        var race = ChipMenuRace()
        let beforeTap = race.willDisplay()
        #expect(beforeTap == .ignore)
        _ = race.begin()
        let first = race.willDisplay()
        #expect(first == .shown)
        let again = race.willDisplay()
        #expect(again == .ignore)
    }
}
