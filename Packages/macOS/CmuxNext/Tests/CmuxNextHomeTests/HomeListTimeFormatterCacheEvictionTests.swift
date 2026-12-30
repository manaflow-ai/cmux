@testable import CmuxNextHome
import Foundation
import Testing

@Suite struct HomeListTimeFormatterCacheEvictionTests {
    @Test func boundedFIFOEvictionRetainsRecentFormattersInsteadOfWipingAll() {
        let cache = HomeListTimeFormatterCache(maxEntries: 2)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let locale = Locale(identifier: "en_US_POSIX")

        _ = cache.formatter(calendar: calendar, locale: locale, style: .time)
        let weekday = cache.formatter(calendar: calendar, locale: locale, style: .weekday)
        #expect(cache.cache.count == 2)
        #expect(cache.createCount == 2)

        // Inserting a 3rd style evicts only the oldest (.time), retaining .weekday instance.
        _ = cache.formatter(calendar: calendar, locale: locale, style: .shortDate)
        #expect(cache.cache.count == 2)
        #expect(cache.createCount == 3)

        let weekdayHit = cache.formatter(calendar: calendar, locale: locale, style: .weekday)
        #expect(weekdayHit === weekday)
        #expect(cache.createCount == 3)

        _ = cache.formatter(calendar: calendar, locale: locale, style: .time)
        #expect(cache.createCount == 4)
    }
}
