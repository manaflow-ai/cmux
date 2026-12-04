import Foundation

/// A Mac that is offline (its presence says so; there is nothing to dial), in the one set of
/// words Home and Workspaces both show (I37, 2026-12-03: one copy for "{Mac} is offline" on
/// both tabs). Home names its conversations, Workspaces its workspaces; the rest is the same.
public struct MacOfflineCopy: Equatable, Sendable {
    /// What the Mac would show on this tab.
    public enum Shows: Equatable, Sendable {
        case conversations
        case workspaces
    }

    /// The empty state's symbol on both tabs.
    public static let symbol = "moon.zzz"

    public let title: String
    public let message: String

    /// `macName`: the Mac's name as the tab shows it ("Your Mac" when it has none).
    /// `lastSeen`: the Mac's presence line ("Last seen 5m ago"), when known.
    public init(macName: String, shows: Shows, lastSeen: String? = nil) {
        title = String(localized: "\(macName) is offline")
        let open = switch shows {
        case .conversations: String(localized: "Open cmux on it to see its conversations.")
        case .workspaces: String(localized: "Open cmux on it to see its workspaces.")
        }
        message = lastSeen.map { "\($0). \(open)" } ?? open
    }
}
