import CmuxMobileModel
import Foundation
import Testing

/// A row's time label is made once a minute for each elapsed value, not formatted in each row's
/// body (2.5% of the main thread in a fast scroll, list bench 2026-12-20). What it says is what
/// it said: every value, and the next minute's value after the minute clock ticks.
@Suite struct RelativeStampMinuteTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func expected(_ seconds: Int) -> String {
        switch seconds {
        case ..<60: "now"
        case ..<3600: "\(seconds / 60)m"
        case ..<86_400: "\(seconds / 3600)h"
        default: "\(seconds / 86_400)d"
        }
    }

    /// Every row of a long list at one minute, and again at the next: each says its own time.
    @Test func everyElapsedTimeReadsTheSameAtEachMinute() {
        for tick in 0..<3 {
            let at = now.addingTimeInterval(Double(tick) * 60)
            let stamp = RelativeStamp(now: at)
            // Up to the week's cutoff at the last tick (past it is a date).
            for seconds in stride(from: 0, to: 7 * 86_400 - 3 * 60, by: 37) {
                let date = now.addingTimeInterval(-Double(seconds))
                #expect(stamp.string(for: date) == Self.expected(seconds + tick * 60), "\(seconds) s at tick \(tick)")
            }
        }
    }

    /// One row as the minute clock ticks: "4m", then "5m", never the last minute's words.
    @Test func theNextMinuteSaysTheNextTime() {
        let row = now.addingTimeInterval(-4 * 60)
        #expect(RelativeStamp(now: now).string(for: row) == "4m")
        #expect(RelativeStamp(now: now.addingTimeInterval(60)).string(for: row) == "5m")
        #expect(RelativeStamp(now: now.addingTimeInterval(3 * 3600)).string(for: row) == "3h")
    }

    /// Two surfaces with their own minute clocks (a list and Settings → Devices), read in turn.
    @Test func twoClocksReadInTurnEachSayTheirOwn() {
        let other = now.addingTimeInterval(-3 * 60)
        let row = now.addingTimeInterval(-10 * 60)
        for _ in 0..<5 {
            #expect(RelativeStamp(now: now).string(for: row) == "10m")
            #expect(RelativeStamp(now: other).string(for: row) == "7m")
        }
        // Past a week it is still the date.
        let old = now.addingTimeInterval(-8 * 86_400)
        #expect(!RelativeStamp(now: now).string(for: old).hasSuffix("d"))
    }
}
