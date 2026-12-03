import CmuxDomain
import Foundation

/// Whether a Mac is there, in words: "Online", or when it was last seen ("Last seen 2h ago").
///
/// One wording for every place a Mac is listed with its presence: the Workspaces filter and its
/// subtitle, and the Chiefs bar's Mac menu.
public enum MacPresenceWords {
    public static func text(for mac: Mac, now: Date = .now) -> String {
        if mac.link.isOnline { return "Online" }
        guard let lastSeen = mac.lastSeen else { return "Offline" }
        let age = age(of: lastSeen, now: now)
        return age == "now" ? "Last seen just now" : (age.count <= 4 ? "Last seen \(age) ago" : "Last seen \(age)")
    }

    /// A time's age in one unit for a week ("now", "5m", "3h", "2d"), then the numeric date.
    public static func age(of date: Date, now: Date = .now) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return "now" }
        if seconds < 3600 { return "\(Int(seconds / 60))m" }
        if seconds < 86_400 { return "\(Int(seconds / 3600))h" }
        if seconds < 7 * 86_400 { return "\(Int(seconds / 86_400))d" }
        return date.formatted(date: .numeric, time: .omitted)
    }
}
