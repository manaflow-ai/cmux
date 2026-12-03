import CmuxDomain
import Foundation

/// The times the Workspaces list writes: a row's short age ("now", "5m", "3h", "2d", then the
/// date) and a Mac's presence ("Online", "Last seen 2h ago").
@MainActor
enum WorkspaceStamp {
    /// A row's time: the age in one unit for a week, then the numeric date.
    static func short(_ date: Date, now: Date) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return "now" }
        if seconds < 3600 { return "\(Int(seconds / 60))m" }
        if seconds < 86_400 { return "\(Int(seconds / 3600))h" }
        if seconds < 7 * 86_400 { return "\(Int(seconds / 86_400))d" }
        return date.formatted(date: .numeric, time: .omitted)
    }

    /// The same time as VoiceOver says it ("5 minutes ago").
    static func spoken(_ date: Date, now: Date) -> String {
        if now.timeIntervalSince(date) < 60 { return "now" }
        return spokenFormatter.localizedString(for: date, relativeTo: now)
    }

    private static let spokenFormatter = RelativeDateTimeFormatter()

    /// Whether a Mac is there: "Online", or when it was last seen.
    static func presence(_ mac: Mac, now: Date) -> String {
        if mac.link.isOnline { return "Online" }
        guard let lastSeen = mac.lastSeen else { return "Offline" }
        let value = short(lastSeen, now: now)
        return value == "now" ? "Last seen just now" : (value.count <= 4 ? "Last seen \(value) ago" : "Last seen \(value)")
    }
}
