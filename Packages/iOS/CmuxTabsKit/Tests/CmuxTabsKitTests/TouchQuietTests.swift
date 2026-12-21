@testable import CmuxTabsKit
import Testing

/// Costly drawings (a grid card's picture of a whole chat, a dock still) wait for `TouchQuiet`: a
/// Done or card tap that came during one waited for it (2026-12-20 bench profile: 32 ms on
/// average, single turns of 85 and 125 ms).
struct TouchQuietTests {
    @Test func isQuietBeforeAnyTouch() {
        let quiet = TouchQuiet()
        #expect(quiet.isQuiet(now: 0))
        #expect(quiet.quietAt() == -.infinity)
    }

    @Test func notQuietWhileATouchIsDownHoweverLong() {
        var quiet = TouchQuiet()
        quiet.began(at: 10)
        #expect(!quiet.isQuiet(now: 10 + TouchQuiet.settle * 10))
        #expect(quiet.quietAt() == nil)
    }

    @Test func quietOnlyOnceTheLastTouchHasSettled() {
        var quiet = TouchQuiet()
        quiet.began(at: 10)
        quiet.began(at: 10.1)
        quiet.ended(at: 10.2)
        // One finger of a pinch still down.
        #expect(!quiet.isQuiet(now: 12))
        quiet.ended(at: 10.3)
        #expect(!quiet.isQuiet(now: 10.3 + TouchQuiet.settle - 0.01))
        #expect(quiet.isQuiet(now: 10.3 + TouchQuiet.settle))
        #expect(quiet.quietAt() == 10.3 + TouchQuiet.settle)
    }

    @Test func aStrayEndNeverLeavesATouchCountedDown() {
        var quiet = TouchQuiet()
        quiet.ended(at: 5)
        quiet.ended(at: 5)
        quiet.began(at: 6)
        quiet.ended(at: 6.1)
        #expect(quiet.isQuiet(now: 6.1 + TouchQuiet.settle))
    }
}
