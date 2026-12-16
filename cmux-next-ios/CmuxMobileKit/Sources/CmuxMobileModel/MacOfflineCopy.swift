import Foundation

/// A Mac that is offline (its presence says so; there is nothing to dial), in the one set of
/// words every tab shows (I37, 2026-12-03: one copy for "{Mac} is offline" on Home and
/// Workspaces). Home names its conversations, Workspaces its workspaces; the rest is the same.
/// When the Mac said why it went (``MacOfflineReason``) the words say exactly that, the same on
/// every tab; without a reason they say only that it is offline, never that it sleeps.
public struct MacOfflineCopy: Equatable, Sendable {
    /// What the Mac would show on this tab.
    public enum Shows: Equatable, Sendable {
        case conversations
        case workspaces
    }

    /// The empty state's symbol on both tabs for a Mac that did not say why.
    public static let symbol = "moon.zzz"

    public let title: String
    public let message: String
    /// The symbol for this Mac: the reason's (the moon only for a Mac that said it sleeps), else
    /// ``MacOfflineCopy/symbol``.
    public let symbol: String

    /// `macName`: the Mac's name as the tab shows it ("Your Mac" when it has none).
    /// `lastSeen`: the Mac's presence line ("Last seen 5m ago"), when known.
    /// `reason`: why the Mac said it went offline, when it said.
    public init(macName: String, shows: Shows, lastSeen: String? = nil, reason: MacOfflineReason? = nil) {
        let action: String
        switch reason {
        case nil:
            title = String(localized: "\(macName) is offline", bundle: .module)
            action = switch shows {
            case .conversations: String(localized: "Open cmux on it to see its conversations.", bundle: .module)
            case .workspaces: String(localized: "Open cmux on it to see its workspaces.", bundle: .module)
            }
        case .quit?:
            title = String(localized: "mobile.mac.offline.quit.title", defaultValue: "cmux isn't open on \(macName)", bundle: .module)
            action = String(localized: "mobile.mac.offline.quit.message", defaultValue: "Open cmux on \(macName) to use it from here.", bundle: .module)
        case .sleep?:
            // presence-ok: the Mac itself said it is going to sleep (PROTOCOL.md "Why a Mac is offline").
            title = String(localized: "mobile.mac.offline.sleep.title", defaultValue: "\(macName) is asleep", bundle: .module)
            action = String(localized: "mobile.mac.offline.sleep.message", defaultValue: "Wake it to use it.", bundle: .module)
        case .connectionsOff?:
            title = String(localized: "mobile.mac.offline.connectionsOff.title", defaultValue: "iPhone connections are off on \(macName)", bundle: .module)
            action = String(localized: "mobile.mac.offline.connectionsOff.message",
                            defaultValue: "Turn on Settings > Mobile > Allow iPhone Connections on \(macName).", bundle: .module)
        case .signedOut?:
            title = String(localized: "mobile.mac.offline.signedOut.title", defaultValue: "\(macName) is signed out of cmux", bundle: .module)
            action = String(localized: "mobile.mac.offline.signedOut.message", defaultValue: "Sign in on \(macName).", bundle: .module)
        }
        message = lastSeen.map { "\($0). \(action)" } ?? action
        symbol = reason?.symbol ?? Self.symbol
    }
}
