@testable import CmuxTabsKit
import Testing

/// The current chip's tab menu: one menu per tap, native or the strip's own, never both
/// (`ChipMenuRace`; the two stacked on a loaded iPhone 17 Pro Max simulator, 2026-12-04).
struct ChipMenuRaceTests {
    @Test func aMenuUIKitAsksForInTimeIsTheNativeOne() {
        var race = ChipMenuRace()
        let tap = race.begin()
        #expect(race.configurationRequested())
        #expect(race.willDisplay() == .shown)
        #expect(!race.deadline(tap))
        #expect(race.phase == .shown)
    }

    /// The stack: UIKit asked only after the strip's own menu opened. Its menu is refused, and one
    /// that comes up anyway is closed.
    @Test func aLateAskAfterTheFallbackGetsNoMenu() {
        var race = ChipMenuRace()
        let tap = race.begin()
        #expect(race.deadline(tap))
        #expect(race.phase == .fellBack)
        #expect(!race.configurationRequested())
        #expect(race.willDisplay() == .close)
    }

    /// Once UIKit has asked, its menu is on its way, however busy the main thread: the strip's own
    /// never opens on top of it.
    @Test func aMenuUIKitAskedForNeverFallsBack() {
        var race = ChipMenuRace()
        let tap = race.begin()
        #expect(race.configurationRequested())
        #expect(!race.deadline(tap))
        #expect(race.willDisplay() == .shown)
    }

    /// A deadline from an earlier tap does nothing to the newest one.
    @Test func anEarlierTapsDeadlineIsIgnored() {
        var race = ChipMenuRace()
        let first = race.begin()
        let second = race.begin()
        #expect(!race.deadline(first))
        #expect(race.phase == .waiting)
        #expect(race.deadline(second))
    }

    /// A new tap after a fallback asks UIKit again, and its menu may come up natively.
    @Test func aNewTapAfterAFallbackCanBeNative() {
        var race = ChipMenuRace()
        let first = race.begin()
        #expect(race.deadline(first))
        _ = race.begin()
        #expect(race.configurationRequested())
        #expect(race.willDisplay() == .shown)
    }

    /// The menu's own later display callbacks (and none before a tap) change nothing.
    @Test func displaysWithNoWaitingTapAreIgnored() {
        var race = ChipMenuRace()
        #expect(race.willDisplay() == .ignore)
        _ = race.begin()
        #expect(race.willDisplay() == .shown)
        #expect(race.willDisplay() == .ignore)
    }
}
