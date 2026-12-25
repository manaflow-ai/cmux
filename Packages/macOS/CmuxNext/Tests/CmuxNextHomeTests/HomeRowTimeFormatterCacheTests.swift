import CmuxHomeCore
@testable import CmuxNextHome
import CmuxNextHomeModel
import Foundation
import Testing

@MainActor
struct HomeRowTimeFormatterCacheTests {
    private static func uncachedHomeListTime(_ date: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
        guard date > .distantPast else { return "" }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        if calendar.isDate(date, inSameDayAs: now) {
            formatter.dateStyle = .none
            formatter.timeStyle = .short
            return formatter.string(from: date)
        }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        if days == 1 { return HomeConversationStrings.yesterday }
        if (2...6).contains(days) {
            formatter.setLocalizedDateFormatFromTemplate("EEEE")
            return formatter.string(from: date)
        }
        formatter.dateStyle = .short
        formatter.timeStyle = .none
        return formatter.string(from: date)
    }

    @Test func matchesUncachedFormatterAcrossStylesLocalesCalendarsAndTimeZones() {
        let cache = HomeListTimeFormatterCache()
        let now = Date(timeIntervalSince1970: 1_766_500_000)
        let samples: [Date] = [
            .distantPast,
            now.addingTimeInterval(-120),            // today
            now.addingTimeInterval(-86_400),         // yesterday
            now.addingTimeInterval(-3 * 86_400),     // 3 days ago (weekday)
            now.addingTimeInterval(-6 * 86_400),     // 6 days ago (weekday)
            now.addingTimeInterval(-14 * 86_400),    // older (short date)
            now.addingTimeInterval(2 * 86_400),      // future (short date)
        ]
        let locales = ["en_US", "en_GB", "fr_FR", "ja_JP", "de_DE"].map(Locale.init(identifier:))
        let timeZones: [TimeZone] = [
            TimeZone(secondsFromGMT: 0),
            TimeZone(identifier: "America/Los_Angeles"),
            TimeZone(identifier: "Asia/Tokyo"),
            TimeZone(secondsFromGMT: 5 * 3600 + 1800),
        ].compactMap { $0 }
        let calendarIDs: [Calendar.Identifier] = [.gregorian, .iso8601, .japanese]

        for id in calendarIDs {
            for tz in timeZones {
                var calendar = Calendar(identifier: id)
                calendar.timeZone = tz
                for locale in locales {
                    for sample in samples {
                        let actual = sample.homeListTime(now: now, calendar: calendar, locale: locale, cache: cache)
                        let expected = Self.uncachedHomeListTime(sample, now: now, calendar: calendar, locale: locale)
                        #expect(actual == expected, "mismatch for \(id)/\(tz.identifier)/\(locale.identifier)/\(sample)")
                    }
                }
            }
        }
    }

    @Test func reusesFormattersAndSkipsAllocationForYesterdayAndBoundsCache() {
        let cache = HomeListTimeFormatterCache()
        let now = Date(timeIntervalSince1970: 1_766_500_000)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let locale = Locale(identifier: "en_US")

        // Yesterday returns early without inserting any formatter into the cache.
        let yesterday = now.addingTimeInterval(-86_400)
        #expect(yesterday.homeListTime(now: now, calendar: calendar, locale: locale, cache: cache) == HomeConversationStrings.yesterday)
        #expect(cache.cache.count == 0)

        // Repeated calls across 200 rows share at most 3 cached formatters (.time, .weekday, .shortDate).
        let todayFormatter = cache.formatter(calendar: calendar, locale: locale, style: .time)
        let sameTodayFormatter = cache.formatter(calendar: calendar, locale: locale, style: .time)
        #expect(todayFormatter === sameTodayFormatter)

        for i in 0..<200 {
            let offset: TimeInterval = switch i % 4 {
            case 0: -Double((i * 17) % 3600)
            case 1: -86_400
            case 2: -Double((i % 5 + 2) * 86_400)
            default: -Double((i % 30 + 10) * 86_400)
            }
            _ = now.addingTimeInterval(offset).homeListTime(now: now, calendar: calendar, locale: locale, cache: cache)
        }
        #expect(cache.cache.count == 3)

        // Cache stays bounded even across many distinct locales/styles.
        for i in 0..<(HomeListTimeFormatterCache.maxEntries + 10) {
            let distinct = Locale(identifier: "en_US_POSIX_\(i)")
            _ = cache.formatter(calendar: calendar, locale: distinct, style: .shortDate)
            #expect(cache.cache.count <= HomeListTimeFormatterCache.maxEntries)
        }
    }

    @Test func sidebarModelReusesInjectedCacheAcrossRefreshes() {
        let cache = HomeListTimeFormatterCache()
        let now = Date(timeIntervalSince1970: 1_766_500_000)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let locale = Locale(identifier: "en_US")
        let me = Participant(id: ParticipantID("me"), kind: .human, displayName: "Me")
        let summaries = (0..<40).map { i -> ConversationSummary in
            let offset: TimeInterval = switch i % 4 {
            case 0: -Double((i + 1) * 60)
            case 1: -86_400
            case 2: -Double((i % 5 + 2) * 86_400)
            default: -Double((i % 20 + 10) * 86_400)
            }
            let ts = now.addingTimeInterval(offset)
            let peer = Participant(id: ParticipantID("p_\(i)"), kind: .human, displayName: "Peer \(i)")
            return ConversationSummary(id: ConversationID("conv_\(i)"), title: "Peer \(i)",
                                       participants: [me, peer], lastSeq: 1, createdAt: ts, updatedAt: ts)
        }
        var mirror = HomeMirror()
        _ = mirror.apply(inbox: InboxSnapshot(me: me, conversations: summaries, rev: 1))
        let rows = mirror.inboxRows(log: IntentLog())

        let first = HomeSidebarModel(rows: rows, pins: HomePins(), me: me.id, now: now,
                                     calendar: calendar, locale: locale, timeFormatters: cache)
        #expect(cache.cache.count == 3)
        let second = HomeSidebarModel(rows: rows, pins: HomePins(), me: me.id, now: now,
                                      calendar: calendar, locale: locale, timeFormatters: cache)
        #expect(cache.cache.count == 3)
        #expect(first.rows.map(\.time) == second.rows.map(\.time))
    }

    @Test func chiefRosterActivityMatchesFreshFormatter() {
        let now = Date(timeIntervalSince1970: 1_766_500_000)
        let me = Participant(id: ParticipantID("me"), kind: .human, displayName: "Me")
        let chief = Participant(id: ParticipantID("chief"), kind: .agent, displayName: "Chief", agentClass: .chief)

        let emptySummary = ConversationSummary(id: ConversationID("conv_empty"), title: "Chief",
                                               participants: [me, chief], lastSeq: 0, createdAt: now, updatedAt: now)
        var emptyMirror = HomeMirror()
        _ = emptyMirror.apply(inbox: InboxSnapshot(me: me, conversations: [emptySummary], rev: 1))
        let emptyRow = emptyMirror.inboxRows(log: IntentLog())[0]
        #expect(HomeChiefRoster.activity(of: emptyRow, now: now) == HomeConversationStrings.noMessagesYet)

        let fresh = RelativeDateTimeFormatter()
        fresh.unitsStyle = .full
        for delta: TimeInterval in [-60, -7_200, -172_800, 300] {
            let ts = now.addingTimeInterval(delta)
            let summary = ConversationSummary(id: ConversationID("conv_active"), title: "Chief",
                                              participants: [me, chief], lastSeq: 4, createdAt: ts, updatedAt: ts)
            var mirror = HomeMirror()
            _ = mirror.apply(inbox: InboxSnapshot(me: me, conversations: [summary], rev: 1))
            let row = mirror.inboxRows(log: IntentLog())[0]
            let expected = HomeConversationStrings.activeAgo(fresh.localizedString(for: min(ts, now), relativeTo: now))
            #expect(HomeChiefRoster.activity(of: row, now: now) == expected)
        }
    }

    @Test func nilCacheReusesFallbackCacheAndMatchesUncachedFormatter() {
        let now = Date(timeIntervalSince1970: 1_766_500_000)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let locale = Locale(identifier: "en_US")
        let samples = [
            now.addingTimeInterval(-60),
            now.addingTimeInterval(-86_400),
            now.addingTimeInterval(-3 * 86_400),
            now.addingTimeInterval(-20 * 86_400),
        ]
        for sample in samples {
            let actual = sample.homeListTime(now: now, calendar: calendar, locale: locale)
            let expected = Self.uncachedHomeListTime(sample, now: now, calendar: calendar, locale: locale)
            #expect(actual == expected)
        }
        let cachedAfterFirstPass = HomeListTimeFormatterCache.fallback().cache.count
        #expect(cachedAfterFirstPass >= 3)
        for sample in samples {
            _ = sample.homeListTime(now: now, calendar: calendar, locale: locale)
        }
        #expect(HomeListTimeFormatterCache.fallback().cache.count == cachedAfterFirstPass)
    }
}
