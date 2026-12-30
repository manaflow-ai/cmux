import CmuxNextCompat
import MessagesLabHome
import CmuxHomeCore
public import Foundation

/// Bounded main-actor cache of `DateFormatter`s for `Date.homeListTime(now:calendar:locale:cache:)`.
/// Owned by a long-lived sidebar source (`HomeSidebarSource`) or scoped to a single `HomeSidebarModel`
/// build pass; keying by resolved calendar, time zone, and locale preserves exact output for custom
/// callers and invalidates automatically when system settings change.
public final class HomeListTimeFormatterCache {
    public enum Style: Hashable {
        case time
        case weekday
        case shortDate
    }

    struct Key: Hashable {
        let calendar: Calendar
        let timeZone: TimeZone
        let timeZoneIdentifier: String
        let locale: Locale
        let localeIdentifier: String
        let style: Style
    }

    static let maxEntries = 32
    private static let makeFormatter: @Sendable () -> DateFormatter = { DateFormatter() }
    private let maxCapacity: Int
    private(set) var cache: [Key: DateFormatter] = [:]
    private var order: [Key] = []
    private(set) var createCount = 0

    static func fallback() -> HomeListTimeFormatterCache {
        let dict = Thread.current.threadDictionary, key = "cmux.HomeListTimeFormatterCache.fallback"
        return (dict[key] as? HomeListTimeFormatterCache) ?? { let c = HomeListTimeFormatterCache(); dict[key] = c; return c }()
    }

    public init() {
        self.maxCapacity = Self.maxEntries
    }

    init(maxEntries: Int) {
        self.maxCapacity = max(1, maxEntries)
    }

    public func formatter(calendar: Calendar, locale: Locale, style: Style) -> DateFormatter {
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
        createCount += 1
        if order.count >= maxCapacity {
            let evicted = order.removeFirst()
            cache.removeValue(forKey: evicted)
        }
        let formatter = Self.makeFormatter()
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
        order.append(key)
        cache[key] = formatter
        return formatter
    }

}

extension Date {
    /// Messages' list time: the time today, "Yesterday", the weekday within
    /// the last week, else the short date (the locale's own words and order).
    func homeListTime(now: Date, calendar: Calendar, locale: Locale,
                      cache: HomeListTimeFormatterCache? = nil) -> String {
        guard self > .distantPast else { return "" }
        let resolved = cache ?? HomeListTimeFormatterCache.fallback()
        if calendar.isDate(self, inSameDayAs: now) {
            return resolved.formatter(calendar: calendar, locale: locale, style: .time).string(from: self)
        }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: self), to: calendar.startOfDay(for: now)).day ?? 0
        // Foundation's relative formatting compares with the real clock, not `now`.
        if days == 1 { return HomeConversationStrings.yesterday }
        if (2...6).contains(days) {
            return resolved.formatter(calendar: calendar, locale: locale, style: .weekday).string(from: self)
        }
        return resolved.formatter(calendar: calendar, locale: locale, style: .shortDate).string(from: self)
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
        let previewStrings = MessagesLabHomeView.packageStrings.inAppLanguage
        let text = HomeMarkdownPreview(preview, author: last.author, in: summary, strings: previewStrings).text.replacingOccurrences(of: "\n", with: " ")
        if let reaction = last.reactions.last {
            let who = reaction.author == me ? HomeConversationStrings.you
                : (summary.participants.first { $0.id == reaction.author }?.displayName ?? "")
            let quoted = HomeMarkdownPreview(last.plainText, author: last.author, in: summary, strings: previewStrings).text.replacingOccurrences(of: "\n", with: " ")
            return HomeRowPreview(text: HomeConversationStrings.reaction(reaction.kind, by: who, to: quoted), isReply: false)
        }
        return HomeRowPreview(text: text, isReply: last.replyTo != nil)
    }
}
