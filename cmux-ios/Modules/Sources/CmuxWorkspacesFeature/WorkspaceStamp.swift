import CmuxDomain
import CmuxFeatureKit
import Foundation

/// The times the Workspaces list writes: a row's short age ("now", "5m", "3h", "2d", then the
/// date) and a Mac's presence ("Online", "Last seen 2h ago"). The words are `MacPresenceWords`',
/// shared with the Chiefs bar's Mac menu.
@MainActor
enum WorkspaceStamp {
    /// A row's time: the age in one unit for a week, then the numeric date.
    static func short(_ date: Date, now: Date) -> String {
        MacPresenceWords.age(of: date, now: now)
    }

    /// The same time as VoiceOver says it ("5 minutes ago").
    static func spoken(_ date: Date, now: Date) -> String {
        if now.timeIntervalSince(date) < 60 { return "now" }
        return spokenFormatter.localizedString(for: date, relativeTo: now)
    }

    private static let spokenFormatter = RelativeDateTimeFormatter()

    /// Whether a Mac is there: "Online", or when it was last seen.
    static func presence(_ mac: Mac, now: Date) -> String {
        MacPresenceWords.text(for: mac, now: now)
    }
}
