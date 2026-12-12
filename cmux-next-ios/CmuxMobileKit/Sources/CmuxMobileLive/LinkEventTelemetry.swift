public import CmuxConnectivityTelemetry
public import CmuxTelemetryUplink
import Foundation

/// Turns the connectivity records the app keeps into `link_event` telemetry records
/// (contract/telemetry/link_event.json): one raw connection step worth keeping on its own.
///
/// Only the catalog's fixed-vocabulary keys go out, for the cmux team and everyone else alike: a
/// `text` field (an error message, an endpoint, a Mac or team id) and a record's `detail` are never
/// read. The sampling and budget are the ones ``ConnectivityPolicy`` already applied: a kept record
/// says how many it stands for (`sample_rate`) and how many the hourly budget dropped before it
/// (`dropped_before`).
public enum LinkEventTelemetry {
    /// The catalog's `area` values by the connectivity area.
    static func areaCode(_ area: ConnectivityEvent.Area) -> String {
        switch area {
        case .link: "link"
        case .hub: "hub"
        case .pairing: "pairing"
        case .phoneHost: "phone_host"
        case .cloudLink: "cloud_link"
        case .network: "network"
        }
    }

    /// Codes copied as they are when the app sent a fixed word (`safeCode` keeps one short snake_case word).
    private static let codeKeys = ["phase", "state", "error_code", "reason_code", "link_id"]
    private static let numberKeys = ["attempt", "rtt_ms", "retry_in_ms"]

    /// What the app calls each transport, path and network, as the catalog names it. Anything else is
    /// `unknown` (`other` for a network), so a new case in the app never reaches the service as a new word.
    private static let transports: [String: String] = [
        "wireguard": "wireguard", "webrtc": "webrtc", "tailscale": "tailscale", "tailnet": "tailscale", "websocket": "websocket",
    ]
    private static let paths: [String: String] = [
        "direct": "direct", "lan": "lan", "tailnet": "tailnet", "turn": "turn", "turntls": "turn_tls", "turn_tls": "turn_tls",
        "relay": "relay", "httpsrelay": "relay", "https_relay": "relay",
    ]
    private static let networks: [String: String] = ["wifi": "wifi", "cellular": "cellular", "other": "other", "none": "none"]

    /// The `link_event` for one kept connectivity record.
    public static func record(for kept: ConnectivityRecord) -> TelemetryRecord {
        var fields: [String: TelemetryRecord.Field] = [
            "area": .code(areaCode(kept.area)),
            "name": .safeCode(kept.name),
            "outcome": .code(kept.outcome.rawValue),
            "sample_rate": .number(Double(max(kept.sampleRate, 1))),
        ]
        if kept.droppedBefore > 0 { fields["dropped_before"] = .number(Double(kept.droppedBefore)) }
        for key in codeKeys {
            if case .code(let word)? = kept.fields[key] { fields[key] = .safeCode(word) }
        }
        for key in numberKeys {
            if case .number(let number)? = kept.fields[key], number.isFinite { fields[key] = .number(number) }
        }
        if case .code(let word)? = kept.fields["transport"] { fields["transport"] = .code(transports[word.lowercased()] ?? "unknown") }
        if case .code(let word)? = kept.fields["path"] { fields["path"] = .code(paths[word.lowercased()] ?? "unknown") }
        if case .code(let word)? = kept.fields["network"] { fields["network"] = .code(networks[word.lowercased()] ?? "other") }
        return TelemetryRecord(kind: .linkEvent, at: kept.date, fields: fields)
    }

    /// A sink for ``ConnectivityTelemetry/addSink(_:)`` that submits each kept record to `uplink`.
    public static func sink(into uplink: any TelemetrySubmitting) -> ConnectivityTelemetry.Sink {
        { kept in uplink.submit(record(for: kept)) }
    }
}
