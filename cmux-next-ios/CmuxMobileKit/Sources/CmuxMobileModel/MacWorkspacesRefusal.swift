import Foundation

/// The Mac's host refused this phone's `daemon` channel (the workspace list) while the link itself stays up.
///
/// The link counts as connected, so before this the header said "Connected" and the toolbar "Online" while the
/// list never came and every row stayed dimmed, with nothing to say why and nothing trying again (Aziz's Mac,
/// 2026-11-18 to 12-07: hundreds of `channel refused or failed service="daemon" code="unpaired"` and some
/// `code="unavailable"` on hosts whose links were up). Each refusal says what it is and what happens next.
public enum MacWorkspacesRefusal: Equatable, Sendable {
    /// `unpaired`: the Mac has not approved this iPhone (it no longer knows it, its person denied it, the approval
    /// timed out, or its signature failed). Only pairing again fixes it, so the list asks for that.
    case needsPairing
    /// `unavailable`: the Mac's host has no terminal service to hand the channel to (cmux on it is stopped or
    /// restarting). It comes back on its own, so the phone keeps trying, with backoff, until it binds.
    case notAnswering

    /// The refusal for a channel-open error's `code`; nil for any other failure.
    public init?(code: String) {
        switch code {
        case "unpaired": self = .needsPairing
        case "unavailable": self = .notAnswering
        default: return nil
        }
    }

    /// The Mac's header line (``AppStore/macLinkStatus``) and status line in its place of "Connected" / "Online".
    /// `unpaired` is also the host's answer to Deny, an approval that timed out, or a signature it could not check,
    /// so the words say only that the Mac has not approved this iPhone, never why.
    public var statusLine: String {
        switch self {
        case .needsPairing:
            String(localized: "mobile.mac.workspacesRefusal.needsPairing.status", defaultValue: "Not approved on this Mac", bundle: .module)
        case .notAnswering:
            String(localized: "mobile.mac.workspacesRefusal.notAnswering.status", defaultValue: "Waiting for cmux on this Mac…", bundle: .module)
        }
    }

    /// The Mac's status line while its link is up: "Online · <statusLine>".
    public var onlineLine: String {
        String(localized: "mobile.mac.workspacesRefusal.online", defaultValue: "Online · \(statusLine)", bundle: .module)
    }

    /// The Workspaces subtitle for the Mac named `name`: "<Mac> · <statusLine>".
    public func subtitle(macName name: String) -> String {
        String(localized: "mobile.mac.workspacesRefusal.subtitle", defaultValue: "\(name) · \(statusLine)", bundle: .module)
    }

    /// The Mac's empty state title.
    public func title(macName name: String) -> String {
        switch self {
        case .needsPairing:
            String(localized: "mobile.mac.workspacesRefusal.needsPairing.title", defaultValue: "\(name) hasn't approved this iPhone", bundle: .module)
        case .notAnswering:
            String(localized: "mobile.mac.workspacesRefusal.notAnswering.title", defaultValue: "Waiting for cmux on \(name)", bundle: .module)
        }
    }

    /// The Mac's empty state message.
    public func message(macName name: String) -> String {
        switch self {
        case .needsPairing:
            String(localized: "mobile.mac.workspacesRefusal.needsPairing.message",
                   defaultValue: "\(name) is online, but it hasn't approved this iPhone. Pair again, then click Allow on the Mac.", bundle: .module)
        case .notAnswering:
            String(localized: "mobile.mac.workspacesRefusal.notAnswering.message",
                   defaultValue: "\(name) is online, but cmux on it isn't answering yet. Workspaces load when it is.", bundle: .module)
        }
    }

    /// The empty state's action for a Mac that has not approved this iPhone (none for the other refusal: it retries itself).
    public static var pairAgain: String {
        String(localized: "mobile.mac.workspacesRefusal.needsPairing.action", defaultValue: "Pair Again", bundle: .module)
    }
}

extension AppStore {
    /// `macID`'s host refused its workspace list (nil: it did not, or no longer).
    public func setWorkspacesRefusal(_ refusal: MacWorkspacesRefusal?, macID: String) {
        guard macWorkspacesRefusal[macID] != refusal else { return }
        macWorkspacesRefusal[macID] = refusal
    }

    /// What the screens say for `macID`'s refused list: only while its link is connected and its list is not live,
    /// so a refusal left from an earlier link never shows over a live list, a redial or an offline Mac.
    public func workspacesRefusalNow(_ macID: String) -> MacWorkspacesRefusal? {
        guard let refusal = macWorkspacesRefusal[macID], macConnection[macID] == .connected else { return nil }
        switch macDataPhase(macID) {
        case .live, .empty: return nil
        default: return refusal
        }
    }
}
