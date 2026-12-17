#if os(iOS)
@testable import CmuxMobileFeed
import Foundation
import Testing

/// A Feed row's age ("now", "3m") was hand-built English, so a German Feed read "Claude · cmux · 1m" and a
/// fresh row "now" (ios-breaker-claude 2026-12-17). The age now comes from Foundation's formatters in the
/// reader's language; English reads as it did.
@MainActor
@Suite struct FeedAgeLocalizedTests {
    static let now = Date(timeIntervalSince1970: 2_000_000_000)

    static func age(_ seconds: TimeInterval, _ language: String) -> String {
        FeedRowCell.relativeTime(now.addingTimeInterval(-seconds), now: now, locale: Locale(identifier: language))
    }

    @Test func englishReadsAsBefore() {
        #expect(Self.age(10, "en_US") == "now")
        #expect(Self.age(180, "en_US") == "3m")
        #expect(Self.age(2 * 3600 + 60, "en_US") == "2h")
        #expect(Self.age(86_400 + 5, "en_US") == "1d")
    }

    @Test func germanAndArabicReadTheirOwnShortForms() {
        #expect(Self.age(10, "de_DE") == "jetzt")
        for (seconds, digit) in [(180.0, "3"), (2 * 3600.0 + 60, "2"), (86_400.0 + 5, "1")] {
            let german = Self.age(seconds, "de_DE")
            #expect(german.contains(digit), "\(german)")
            #expect(german != Self.age(seconds, "en_US"), "German reads the English \(german)")
        }
        #expect(Self.age(180, "de_DE").contains("Min"), "\(Self.age(180, "de_DE"))")
        let arabic = Self.age(180, "ar")
        #expect(!arabic.contains("m"), "Arabic reads a Latin unit: \(arabic)")
    }
}
#endif
