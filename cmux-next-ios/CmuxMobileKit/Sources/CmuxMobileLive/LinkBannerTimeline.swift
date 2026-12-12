#if os(iOS)
import CmuxMobileTransport
import CmuxTelemetryUplink
import Foundation

/// Why the connection toast says what it says, for the session timeline: the link's phase when the toast was
/// decided, the dial attempt, and why the last dial or link ended (classified, never its text).
enum LinkBannerTimeline {
    static func cause(_ phase: LinkMachine.Phase, macID: String) -> [String: TimelineWord] {
        var codes: [String: TimelineWord] = ["mac": .hash(macID), "trigger": "link_phase"]
        switch phase {
        case .idle: codes["phase"] = "idle"
        case .macOffline: codes["phase"] = "mac_offline"
        case .signedOut: codes["phase"] = "signed_out"
        case .connected(let transport, let path, _):
            codes["phase"] = "connected"
            codes["transport"] = .id(transport.rawValue)
            codes["path"] = .id(path.rawValue)
        case .connecting(let transport, let attempt):
            codes["phase"] = "connecting"
            codes["transport"] = .id(transport.rawValue)
            codes["rule"] = attempt == 1 ? "first_dial" : "redial"
        case .waiting(let transport, let attempt, let reason, _):
            codes["phase"] = "waiting"
            codes["transport"] = .id(transport.rawValue)
            codes["rule"] = attempt <= LiveCoordinator.reconnectingAttempts ? "redial_backoff" : "redial_gave_up_quiet"
            codes["reason"] = .reason(reason)
        }
        return codes
    }
}
#endif
