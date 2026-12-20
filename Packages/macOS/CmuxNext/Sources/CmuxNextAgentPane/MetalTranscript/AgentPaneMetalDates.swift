import Foundation

/// The timestamp line over a turn (DEBUG prototype, `CMUX_METAL_TRANSCRIPT=1`), as the React pane draws it
/// (`conversation/timestamps.ts`, DateLine.tsx): a turn gets one when its prompt is the chat's first, loaded from the
/// start and over an hour old, or when it comes more than an hour after the previous turn's answer. A day change alone
/// draws none. The presenter draws it centred in the gap over the prompt, as chrome (never copied or read).
nonisolated enum AgentPaneMetalDates {
    static let hour: Double = 3_600_000

    /// When a prompt sent at `promptAt` (ms) gets a line, its date, else nil.
    static func line(promptAt: Double?, first: Bool, fromStart: Bool, previousAnswerAt: Double?, now: Date = Date()) -> Date? {
        guard let promptAt, promptAt > 0 else { return nil }
        let nowMs = now.timeIntervalSince1970 * 1000
        let shows = (first && fromStart && nowMs - promptAt > hour)
            || (previousAnswerAt.map { promptAt - $0 > hour } ?? false)
        return shows ? Date(timeIntervalSince1970: promptAt / 1000) : nil
    }

    /// "Today 4:53 AM", "Yesterday 5:04 PM", "Thursday 9:12 AM", "Sun, Sep 13, 7:55 PM", "Sep 13, 2025, 7:55 PM"
    /// (timestamps.ts `timestampText`, the same fields: Foundation's format styles, cached by Foundation); `words`
    /// are ``dayWords(_:)``.
    static func text(_ date: Date, now: Date, words: [String], calendar: Calendar = .current, locale: Locale = .current) -> String {
        let days = max(0, calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0)
        let style = Date.FormatStyle(date: .omitted, time: .omitted, locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        let time = date.formatted(style.hour().minute())
        if days <= 1, words.count == 2 { return "\(words[days]) \(time)" }
        if days <= 7 { return "\(date.formatted(style.weekday(.wide))) \(time)" }
        if days <= 365 { return date.formatted(style.weekday(.abbreviated).month(.abbreviated).day().hour().minute()) }
        return date.formatted(style.year().month(.abbreviated).day().hour().minute())
    }

    /// "Today" and "Yesterday" in `locale` (the named relative days, capitalised in English). The chat's mapping
    /// makes them once and keeps them across rebuilds (``AgentPaneMetalRecords/dayWords``).
    static func dayWords(_ locale: Locale = .current) -> [String] {
        // per-call-formatter-allow: once per chat pane, the words kept by its mapping across rebuilds
        let relative = RelativeDateTimeFormatter()
        relative.locale = locale
        relative.dateTimeStyle = .named
        return [0, -1].map { days in
            let day = relative.localizedString(from: DateComponents(day: days))
            guard locale.identifier.hasPrefix("en"), let first = day.first else { return day }
            return first.uppercased() + day.dropFirst()
        }
    }
}
