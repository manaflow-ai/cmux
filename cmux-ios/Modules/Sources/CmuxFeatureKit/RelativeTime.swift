import Foundation

/// A row's time, the way Mail and Messages write it: "now", "5m", "3h", "Yesterday", a weekday
/// within the week, then a short date.
public enum RelativeTime {
    public static func text(for date: Date, now: Date = .now, calendar: Calendar = .current, locale: Locale = .current) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return String(localized: "now", comment: "A row's time: under a minute ago") }
        if seconds < 3600 { return "\(Int(seconds / 60))m" }
        if calendar.isDate(date, inSameDayAs: now) { return "\(Int(seconds / 3600))h" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return String(localized: "Yesterday", comment: "A row's time: the day before today")
        }
        if seconds < 7 * 86_400 {
            return date.formatted(Date.FormatStyle(locale: locale, calendar: calendar).weekday(.wide))
        }
        return date.formatted(Date.FormatStyle(locale: locale, calendar: calendar).month(.abbreviated).day())
    }
}
