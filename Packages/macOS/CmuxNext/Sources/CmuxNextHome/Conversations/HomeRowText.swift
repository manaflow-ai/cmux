import MessagesLabHome
import CmuxHomeCore
import Foundation

extension Date {
    /// Messages' list time: the time today, "Yesterday", the weekday within
    /// the last week, else the short date (the locale's own words and order).
    func homeListTime(now: Date, calendar: Calendar, locale: Locale) -> String {
        guard self > .distantPast else { return "" }
        if calendar.isDate(self, inSameDayAs: now) {
            return Self.homeListFormatter(.time, calendar: calendar, locale: locale).string(from: self)
        }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: self), to: calendar.startOfDay(for: now)).day ?? 0
        // Foundation's relative formatting compares with the real clock, not `now`.
        if days == 1 { return HomeConversationStrings.yesterday }
        if (2...6).contains(days) {
            return Self.homeListFormatter(.weekday, calendar: calendar, locale: locale).string(from: self)
        }
        return Self.homeListFormatter(.date, calendar: calendar, locale: locale).string(from: self)
    }

    /// The list's three time looks (``homeListTime(now:calendar:locale:)``).
    private enum HomeListTimeStyle: Hashable { case time, weekday, date }

    /// One formatter per look, kept while the calendar and locale stay: every row of the Home list read the time on
    /// each build of the list (a rows change of any conversation), and each read made and set up a `DateFormatter`.
    @MainActor private static var homeListFormatters: [HomeListTimeStyle: (calendar: Calendar, locale: Locale, formatter: DateFormatter)] = [:]

    @MainActor private static func homeListFormatter(_ style: HomeListTimeStyle, calendar: Calendar, locale: Locale) -> DateFormatter {
        if let kept = homeListFormatters[style], kept.calendar == calendar, kept.locale == locale { return kept.formatter }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        switch style {
        case .time:
            formatter.dateStyle = .none
            formatter.timeStyle = .short
        case .weekday:
            formatter.setLocalizedDateFormatFromTemplate("EEEE")
        case .date:
            formatter.dateStyle = .short
            formatter.timeStyle = .none
        }
        homeListFormatters[style] = (calendar, locale, formatter)
        return formatter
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
