import Foundation
import Synchronization

/// Compact relative times (SPEC 11.1 `meta`): "now", "4m", "3h", "2d", then
/// a short date. The one formatter for a Mac's "Last seen" on every surface
/// (Workspaces rows and filter, Settings → Devices). The surfaces pass the
/// shared `MinuteClock`'s `now`, so they all agree; the elapsed time itself is
/// exact ("1m" from 60 s, "2m" from 120 s).
public struct RelativeStamp: Sendable {
    private static let justNow = String(localized: "mobile.stamp.now", defaultValue: "now", bundle: .module)
    public var now: Date
    public var calendar: Calendar

    public init(now: Date = Date(), calendar: Calendar = .current) {
        self.now = now
        self.calendar = calendar
    }

    /// What VoiceOver says for `date`, matching ``string(for:)``: "now" under a minute
    /// (also for a time a little ahead of the minute clock, which read "in 10 seconds",
    /// full verify D14), else "5 minutes ago".
    public func spoken(for date: Date) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return Self.justNow }
        #if !canImport(Darwin)
        // No RelativeDateTimeFormatter off Apple platforms (the Linux test build).
        return string(for: date)
        #else
        // One formatter per calendar: a row's VoiceOver label made a new one per row per pass.
        let (now, calendar) = (now, calendar)
        return Self.formatters.withLock { formatters in
            if let formatter = formatters[calendar] { return formatter.localizedString(for: date, relativeTo: now) }
            let formatter = RelativeDateTimeFormatter()
            formatter.calendar = calendar
            formatters[calendar] = formatter
            return formatter.localizedString(for: date, relativeTo: now)
        }
        #endif
    }

    #if canImport(Darwin)
    private static let formatters = Mutex<[Calendar: RelativeDateTimeFormatter]>([:])
    #endif

    public func string(for date: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        switch seconds {
        case ..<60: return Self.justNow
        case ..<3600: return Self.words(.minutes, Int(seconds / 60), now: now)
        case ..<86_400: return Self.words(.hours, Int(seconds / 3600), now: now)
        case ..<(7 * 86_400): return Self.words(.days, Int(seconds / 86_400), now: now)
        default:
            var style = Date.FormatStyle(date: .numeric, time: .omitted)
            style.calendar = calendar
            return date.formatted(style)
        }
    }

    private enum Unit: Int, Sendable {
        case minutes, hours, days
    }

    /// The words for `count` `unit`s ("4m"), made once for each minute-clock `now` and read from
    /// the minute's words after: every row of a list draws its time with the same `now` (its
    /// surface's `MinuteClock`), and a localized string with a number in it goes through the
    /// number formatter each time. Made in each row's body, it was 2.5% of the main thread while
    /// the Workspaces list scrolled fast (list bench, 2026-12-20). A new `now` starts the words
    /// again, so a change of language or region shows by the next minute, as the times do.
    private static func words(_ unit: Unit, _ count: Int, now: Date) -> String {
        let key = unit.rawValue * 1_000 + count
        if let made = minuteWords.withLock({ $0.now == now ? $0.words[key] : nil }) { return made }
        let made = switch unit {
        case .minutes: String(localized: "mobile.stamp.minutes", defaultValue: "\(count)m", bundle: .module)
        case .hours: String(localized: "mobile.stamp.hours", defaultValue: "\(count)h", bundle: .module)
        case .days: String(localized: "mobile.stamp.days", defaultValue: "\(count)d", bundle: .module)
        }
        minuteWords.withLock { kept in
            if kept.now != now { kept = MinuteWords(now: now) }
            kept.words[key] = made
        }
        return made
    }

    private struct MinuteWords: Sendable {
        var now: Date
        var words: [Int: String] = [:]
    }

    private static let minuteWords = Mutex(MinuteWords(now: .distantPast))

    /// "Online", or "Last seen 2h ago" for an offline Mac. With the reason the Mac gave
    /// (``MacOfflineReason``) it comes first: "Asleep · Last seen 2h ago", or just "Asleep"
    /// when the last-seen time is not known.
    public func presence(isOnline: Bool, lastSeenAt: Date?, reason: MacOfflineReason? = nil) -> String {
        if isOnline { return String(localized: "mobile.presence.online", defaultValue: "Online", bundle: .module) }
        guard let lastSeenAt else {
            return reason?.detail ?? String(localized: "mobile.presence.offline", defaultValue: "Offline", bundle: .module)
        }
        let value = string(for: lastSeenAt)
        // A translated duration can be longer than a date. Use the same cutoffs as the stamp.
        let seen: String
        switch now.timeIntervalSince(lastSeenAt) {
        case ..<60:
            seen = String(localized: "mobile.presence.justNow", defaultValue: "Last seen just now", bundle: .module)
        case ..<(7 * 86_400):
            seen = String(localized: "mobile.presence.elapsed", defaultValue: "Last seen \(value) ago", bundle: .module)
        default:
            seen = String(localized: "mobile.presence.date", defaultValue: "Last seen \(value)", bundle: .module)
        }
        return reason.map { "\($0.detail) · \(seen)" } ?? seen
    }
}
