public import Foundation

/// Integrated primary-sidebar presentation variants for Teams & Channels (`labs.teamsCollabStyle`).
///
/// Strictly integrated sidebar variants only (no standalone 3-column page):
/// - `off`: Disabled by default with zero network traffic, zero sidebar changes, and zero Dock unread count.
/// - `integrated`: Blended primary sidebar with expandable project channels, nested threads, linked remote workspaces,
///   quiet presence indicators, and `tabular-nums` unread counts.
/// - `compact`: Tighter blended sidebar header (28 pt) omitting inline presence summaries and channel-header presence dots.
/// - `quiet`: Distraction-free blended channel tree suppressing all presence dots, unread badges, and Dock unread count.
public nonisolated enum CollabSidebarVariant: String, CaseIterable, Sendable, Hashable, Codable {
    case off
    case integrated
    case compact
    case quiet

    /// Whether Teams & Channels networking and primary-sidebar integration are active.
    public var isEnabled: Bool { self != .off }

    /// Whether the primary sidebar Team Switcher header displays the inline online count.
    public var showsHeaderPresenceSummary: Bool { self == .integrated }

    /// Whether channel headers and child tree rows show quiet presence dots.
    public var showsSidebarPresenceDots: Bool { self == .integrated }

    /// Whether channel headers and thread rows display unread badges.
    public var showsSidebarUnreadBadges: Bool { self != .off && self != .quiet }

    /// Whether unread channel/thread messages contribute to the macOS Dock unread badge.
    public var contributesDockUnreadCount: Bool { self != .off && self != .quiet }

    /// Whether the Team Switcher header uses compact 28 pt vertical chrome.
    public var usesCompactHeaderHeight: Bool { self == .compact }

    /// Search keywords matching this variant inside `⌘⇧P → Teams & Channels…`.
    public var paletteKeywords: [String] {
        switch self {
        case .off: ["off", "disable", "disabled", "none", "default", "turn off", "reset"]
        case .integrated: ["integrated", "sidebar", "default on", "full", "presence", "channels", "threads"]
        case .compact: ["compact", "dense", "narrow", "tight", "sidebar", "minimal"]
        case .quiet: ["quiet", "focus", "mute", "calm", "no badges", "no presence"]
        }
    }

    /// Resolves the effective variant from persisted raw config values (`labs.teamsCollab`, `labs.teamsCollabStyle`),
    /// keeping clean defaults strictly `.off`, honoring explicit `labs.teamsCollabStyle` choices across CLI/Settings/palette,
    /// and preserving legacy explicit `labs.teamsCollab = true` opt-ins as `.integrated`.
    public static func resolve(explicitEnabled: Bool?, explicitStyle: String?) -> CollabSidebarVariant {
        if let raw = explicitStyle?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !raw.isEmpty,
           let parsed = CollabSidebarVariant(rawValue: raw) {
            return parsed
        }
        if explicitEnabled == true { return .integrated }
        return .off
    }
}
