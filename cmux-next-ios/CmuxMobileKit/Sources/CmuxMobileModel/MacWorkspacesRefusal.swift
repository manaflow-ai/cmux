import Foundation

/// The Mac's host refused this phone's `daemon` channel (the workspace list) while the link itself stays up.
///
/// The link counts as connected, so before this the header said "Connected" and the toolbar "Online" while the
/// list never came and every row stayed dimmed, with nothing to say why and nothing trying again (Aziz's Mac,
/// 2026-11-18 to 12-07: hundreds of `channel refused or failed service="daemon" code="unpaired"` and some
/// `code="unavailable"` on hosts whose links were up). Each refusal says what it is and what happens next.
public enum MacWorkspacesRefusal: Equatable, Sendable {
    /// `unpaired`: the Mac no longer knows this iPhone. Only pairing again fixes it, so the list asks for that.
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
    public var statusLine: String {
        switch self {
        case .needsPairing: String(localized: "Pair this iPhone again")
        case .notAnswering: String(localized: "Waiting for cmux on this Mac…")
        }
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
