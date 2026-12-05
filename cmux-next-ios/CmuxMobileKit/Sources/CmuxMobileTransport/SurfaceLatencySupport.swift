public import CmuxSurfaceLatency
import Foundation

/// The link's side of surface latency (cmux-next-ios/docs/OBSERVABILITY.md): how an error reads
/// as an outcome, and how the current link reads as a sample's context.
extension LatencyOutcome {
    /// The `LinkError` codes of a request that ran out of time.
    static let timeoutCodes: Set<String> = [DaemonClient.replyTimeout, "timeout", "write_timeout"]

    /// How a request that ended with `error` is counted; nil for a cancellation (a person who left
    /// is not a failure of the link).
    public static func of(_ error: any Error) -> LatencyOutcome? {
        if error is CancellationError { return nil }
        if let link = error as? LinkError, timeoutCodes.contains(link.code) { return .timeout }
        return .fail
    }
}

extension LatencyContext {
    /// The catalog's `transport` and `path` codes for the link's report. Anything the catalog does
    /// not list is `unknown`; the report's candidate addresses are never read.
    public init(reading: LinkReading?, network: String? = nil) {
        guard let reading else {
            self.init(transport: "unknown", path: "unknown", network: network)
            return
        }
        let transport: String = switch reading.transport {
        case "webrtc": "webrtc"
        case "wireguard": "wireguard"
        case "tailnet": "tailscale"
        default: "unknown"
        }
        let path: String = switch reading.path {
        case "direct-lan": "lan"
        case "direct-internet": "direct"
        case "direct-tailnet": "tailnet"
        case "turn": "turn"
        case "turn-tls": "turn_tls"
        case "https-relay": "relay"
        default: "unknown"
        }
        self.init(transport: transport, path: path, network: network)
    }
}
