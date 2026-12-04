import MessagesLabHome
import CmuxHomeCore
import Foundation

extension Date {
    /// Messages' list time: the time today, "Yesterday", the weekday within
    /// the last week, else the short date (the locale's own words and order).
    func homeListTime(now: Date, times: HomeListTimes) -> String {
        guard self > .distantPast else { return "" }
        if times.calendar.isDate(self, inSameDayAs: now) { return times.time.string(from: self) }
        let days = times.calendar.dateComponents([.day], from: times.calendar.startOfDay(for: self), to: times.calendar.startOfDay(for: now)).day ?? 0
        // Foundation's relative formatting compares with the real clock, not `now`.
        if days == 1 { return HomeConversationStrings.yesterday }
        if (2...6).contains(days) { return times.weekday.string(from: self) }
        return times.date.string(from: self)
    }
}

/// The list's three time looks (``Foundation/Date/homeListTime(now:times:)``), made once per build of the list
/// (``HomeSidebarModel``) and only when a row needs one: each row made and set up its own `DateFormatter`, on every
/// build (a rows change of any conversation).
final class HomeListTimes {
    let calendar: Calendar
    private let locale: Locale

    init(calendar: Calendar, locale: Locale) {
        self.calendar = calendar
        self.locale = locale
    }

    private(set) lazy var time = formatter { $0.dateStyle = .none; $0.timeStyle = .short }
    private(set) lazy var weekday = formatter { $0.setLocalizedDateFormatFromTemplate("EEEE") }
    private(set) lazy var date = formatter { $0.dateStyle = .short; $0.timeStyle = .none }

    private func formatter(_ look: (DateFormatter) -> Void) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        look(formatter)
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
