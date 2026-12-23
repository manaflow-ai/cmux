import MessagesLabHome
import CmuxHomeCore
import Foundation

/// Bounded main-actor cache of `DateFormatter`s for `Date.homeListTime(now:calendar:locale:)`.
/// `DateFormatter` initialization loads ICU tables (~0.5 ms per instance on the main thread);
/// keying by resolved calendar, time zone, and locale keeps exact output for custom callers
/// and invalidates automatically when system settings change.
enum HomeListTimeFormatters {
    enum Style: Hashable {
        case time
        case weekday
        case shortDate
    }

    private struct Key: Hashable {
        let calendar: Calendar
        let timeZone: TimeZone
        let timeZoneIdentifier: String
        let locale: Locale
        let localeIdentifier: String
        let style: Style
    }

    static let maxEntries = 32
    private static var cache: [Key: DateFormatter] = [:]

    static func formatter(calendar: Calendar, locale: Locale, style: Style) -> DateFormatter {
        let timeZone = calendar.timeZone
        let key = Key(
            calendar: calendar,
            timeZone: timeZone,
            timeZoneIdentifier: timeZone.identifier,
            locale: locale,
            localeIdentifier: locale.identifier,
            style: style
        )
        if let cached = cache[key] { return cached }
        if cache.count >= maxEntries { cache.removeAll(keepingCapacity: true) }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = timeZone
        formatter.locale = locale
        switch style {
        case .time:
            formatter.dateStyle = .none
            formatter.timeStyle = .short
        case .weekday:
            formatter.setLocalizedDateFormatFromTemplate("EEEE")
        case .shortDate:
            formatter.dateStyle = .short
            formatter.timeStyle = .none
        }
        cache[key] = formatter
        return formatter
    }

    static var cachedCount: Int { cache.count }

    static func resetForTesting() { cache.removeAll(keepingCapacity: false) }
}

extension Date {
    /// Messages' list time: the time today, "Yesterday", the weekday within
    /// the last week, else the short date (the locale's own words and order).
    func homeListTime(now: Date, calendar: Calendar, locale: Locale) -> String {
        guard self > .distantPast else { return "" }
        if calendar.isDate(self, inSameDayAs: now) {
            return HomeListTimeFormatters.formatter(calendar: calendar, locale: locale, style: .time).string(from: self)
        }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: self), to: calendar.startOfDay(for: now)).day ?? 0
        // Foundation's relative formatting compares with the real clock, not `now`.
        if days == 1 { return HomeConversationStrings.yesterday }
        if (2...6).contains(days) {
            return HomeListTimeFormatters.formatter(calendar: calendar, locale: locale, style: .weekday).string(from: self)
        }
        return HomeListTimeFormatters.formatter(calendar: calendar, locale: locale, style: .shortDate).string(from: self)
    }
}

/// A row's preview: the newest message, or a reaction to it.
struct HomeRowPreview: Hashable {
    var text: String
    var isReply: Bool
}

extension InboxRow {
    /// The newest message's text (an agent's Markdown without its markers);
    /// when someone reacted to it, the reaction
    /// ("Lucas loved “Good luck!”"); a reply keeps its text and says so.
    func homePreview(me: ParticipantID?) -> HomeRowPreview {
        guard let last = summary.lastMessage, last.retractedAt == nil else {
            return HomeRowPreview(text: preview.replacingOccurrences(of: "\n", with: " "), isReply: false)
        }
        // An agent's Markdown shows as the transcript shows it: no markers.
        let text = HomeMarkdownPreview(preview, author: last.author, in: summary).text.replacingOccurrences(of: "\n", with: " ")
        if let reaction = last.reactions.last {
            let who = reaction.author == me ? HomeConversationStrings.you
                : (summary.participants.first { $0.id == reaction.author }?.displayName ?? "")
            let quoted = HomeMarkdownPreview(last.plainText, author: last.author, in: summary).text.replacingOccurrences(of: "\n", with: " ")
            return HomeRowPreview(text: HomeConversationStrings.reaction(reaction.kind, by: who, to: quoted), isReply: false)
        }
        return HomeRowPreview(text: text, isReply: last.replyTo != nil)
    }
}
