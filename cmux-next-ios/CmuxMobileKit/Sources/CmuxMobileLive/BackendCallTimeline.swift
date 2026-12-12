import CmuxTelemetryUplink
import Foundation

/// The phone's calls to the cmux service on the session timeline: which route, how long, the status, the
/// service's error code (`membership_unavailable`) and its request id, so a failing service shows as itself
/// and not as a slow Mac.
enum BackendCallTimeline {
    /// Path segments that are the API's own words. Every other segment is an id (a team, a device, a
    /// mailbox) and is said as `id`, so the route never carries one.
    static let words: Set<String> = [
        "v1", "teams", "team", "macs", "me", "devices", "device", "push", "mailbox", "ice", "prefs", "invite", "invites",
        "bootstrap", "signal", "diagnostics", "incidents", "telemetry", "timeline", "health", "state", "register", "standby",
        "relay", "chunks", "netcheck", "users", "members", "account",
    ]

    /// `GET v1/teams/<uuid>/macs` as `get_v1_teams_id_macs`.
    static func route(_ method: String, _ path: String) -> TimelineWord {
        let segments = path.split(separator: "/").map { words.contains(String($0)) ? String($0) : "id" }
        return .id(([method.lowercased()] + segments).joined(separator: "_").prefix(40).description)
    }

    static func answered(_ method: String, _ path: String, since began: ContinuousClock.Instant, status: Int, bytes: Int,
                         code: String?, requestID: String?) {
        guard SessionTimeline.shared.isOn else { return }
        let ok = (200..<300).contains(status)
        var codes: [String: TimelineWord] = ["route": route(method, path), "outcome": ok ? "success" : "failure"]
        if let code { codes["error_code"] = .id(code) }
        // The service's own id for the request (X-Request-Id or CF-Ray): what its logs are searched by.
        if let requestID { codes["request_id"] = .id(requestID) }
        let ms = (ContinuousClock.now - began).timelineMs
        SessionTimeline.shared.emit(.backend, "call", codes: codes,
                                    numbers: ["status": Double(status), "ms": ms, "bytes": Double(bytes)], flags: ["ok": ok],
                                    volume: ok && ms < 500 ? .high : .normal)
    }

    static func failed(_ method: String, _ path: String, since began: ContinuousClock.Instant, error: any Error) {
        guard SessionTimeline.shared.isOn else { return }
        let code: TimelineWord = switch (error as? URLError)?.code {
        case .timedOut?: "timeout"
        case .notConnectedToInternet?: "offline"
        case .networkConnectionLost?: "connection_lost"
        case .cannotFindHost?, .dnsLookupFailed?: "dns"
        case .cannotConnectToHost?: "cannot_connect"
        case .secureConnectionFailed?: "tls"
        case .cancelled?: "cancelled"
        default: error is CancellationError ? "cancelled" : "other"
        }
        SessionTimeline.shared.emit(.backend, "call", codes: ["route": route(method, path), "outcome": "failure", "error_code": code],
                                    numbers: ["ms": (ContinuousClock.now - began).timelineMs, "status": 0], flags: ["ok": false])
    }
}
