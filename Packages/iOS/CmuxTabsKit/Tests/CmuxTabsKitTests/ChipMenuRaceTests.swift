@testable import CmuxTabsKit
import Testing

/// The current chip's tab menu: one menu per tap, native or the strip's own, never both
/// (`ChipMenuRace`; the two stacked on a loaded iPhone 17 Pro Max simulator, 2026-12-04).
/// Each mutating call runs on its own line before its `#expect`: Swift Testing 27.2 refuses a mutating
/// member inside the macro ("cannot use mutating member on immutable value").
struct ChipMenuRaceTests {
    @Test func aMenuUIKitAsksForInTimeIsTheNativeOne() {
        var race = ChipMenuRace()
        let tap = race.begin()
        do { let asked = race.configurationRequested(); #expect(asked) }
        do { let display = race.willDisplay(); #expect(display == .shown) }
        do { let fellBack = race.deadline(tap); #expect(!fellBack) }
        #expect(race.phase == .shown)
    }

    /// The stack: UIKit asked only after the strip's own menu opened. Its menu is refused, and one
    /// that comes up anyway is closed.
    @Test func aLateAskAfterTheFallbackGetsNoMenu() {
        var race = ChipMenuRace()
        let tap = race.begin()
        do { let fellBack = race.deadline(tap); #expect(fellBack) }
        #expect(race.phase == .fellBack)
        do { let asked = race.configurationRequested(); #expect(!asked) }
        do { let display = race.willDisplay(); #expect(display == .close) }
    }

    /// Once UIKit has asked, its menu is on its way, however busy the main thread: the strip's own
    /// never opens on top of it.
    @Test func aMenuUIKitAskedForNeverFallsBack() {
        var race = ChipMenuRace()
        let tap = race.begin()
        do { let asked = race.configurationRequested(); #expect(asked) }
        do { let fellBack = race.deadline(tap); #expect(!fellBack) }
        do { let display = race.willDisplay(); #expect(display == .shown) }
    }

    /// A deadline from an earlier tap does nothing to the newest one.
    @Test func anEarlierTapsDeadlineIsIgnored() {
        var race = ChipMenuRace()
        let first = race.begin()
        let second = race.begin()
        do { let fellBack = race.deadline(first); #expect(!fellBack) }
        #expect(race.phase == .waiting)
        do { let fellBack = race.deadline(second); #expect(fellBack) }
    }

    /// A new tap after a fallback asks UIKit again, and its menu may come up natively.
    @Test func aNewTapAfterAFallbackCanBeNative() {
        var race = ChipMenuRace()
        let first = race.begin()
        do { let fellBack = race.deadline(first); #expect(fellBack) }
        _ = race.begin()
        do { let asked = race.configurationRequested(); #expect(asked) }
        do { let display = race.willDisplay(); #expect(display == .shown) }
    }

    /// The menu's own later display callbacks (and none before a tap) change nothing.
    @Test func displaysWithNoWaitingTapAreIgnored() {
        var race = ChipMenuRace()
        do { let display = race.willDisplay(); #expect(display == .ignore) }
        _ = race.begin()
        do { let display = race.willDisplay(); #expect(display == .shown) }
        do { let display = race.willDisplay(); #expect(display == .ignore) }
    }
}
