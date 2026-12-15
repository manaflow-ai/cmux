import CmuxTelemetryUplink
import Foundation

extension ConnectionLedger {
    /// One Mac link's ledger over a window of foreground time: the `connection_window` record
    /// (`cmux-next-ios/contract/telemetry/connection_window.json`). Fixed vocabulary only; `linkID` is
    /// random per link session, never the Mac's id or name.
    public struct Window: Sendable, Equatable {
        public enum DownCause: String, Sendable, Equatable {
            case service
            case dialFailed = "dial_failed"
            case dropped
            case unknown
        }

        public var linkID: String
        public var foregroundMs: Int
        public var upMs: Int
        public var downServiceMs: Int
        public var downDialFailedMs: Int
        public var downDroppedMs: Int
        public var downUnknownMs: Int
        public var excusedPhoneNetworkMs: Int
        public var excusedMacAsleepMs: Int
        public var excusedMacOfflineMs: Int
        public var excusedGraceMs: Int
        public var reconnects: Int
        public var drops: Int
        public var longestExpectedDownMs: Int
        public var longestExpectedDownCause: DownCause?
        public var dialErrorCode: String?
        public var ttu: LogHistogram
        public var transport: String
        public var path: String
        public var network: String
        public var constrained: Bool
        public var expensive: Bool
        public var vpn: Bool
        public var relayOnly: Bool
        public var blockUDP: Bool

        /// Every down bucket: the time the link should have been up and was not, and it counts against us.
        public var downMs: Int { downServiceMs + downDialFailedMs + downDroppedMs + downUnknownMs }
        /// Every excused bucket.
        public var excusedMs: Int { excusedPhoneNetworkMs + excusedMacAsleepMs + excusedMacOfflineMs + excusedGraceMs }
        /// Time the link should have been up (docs/OBSERVABILITY.md: `up_ms + Σ down_*`).
        public var expectedUpMs: Int { upMs + downMs }
        /// `up_ms / expected_up_ms`; nil when no time was expected up.
        public var availability: Double? { expectedUpMs > 0 ? Double(upMs) / Double(expectedUpMs) : nil }
        /// The ledger's one invariant.
        public var isBalanced: Bool { foregroundMs == upMs + downMs + excusedMs }

        init(link: Link, ledger: ConnectionLedger) {
            let totals = link.totals
            func bucket(_ bucket: Bucket) -> Int { totals.buckets[bucket.rawValue] }
            linkID = link.id
            foregroundMs = totals.foregroundMs
            upMs = bucket(.up)
            downServiceMs = bucket(.downService)
            downDialFailedMs = bucket(.downDialFailed)
            downDroppedMs = bucket(.downDropped)
            downUnknownMs = bucket(.downUnknown)
            excusedPhoneNetworkMs = bucket(.excusedPhoneNetwork)
            excusedMacAsleepMs = bucket(.excusedMacAsleep)
            excusedMacOfflineMs = bucket(.excusedMacOffline)
            excusedGraceMs = bucket(.excusedGrace)
            reconnects = totals.reconnects
            drops = totals.drops
            longestExpectedDownMs = totals.longestDownMs
            longestExpectedDownCause = totals.longestDownMs > 0 ? totals.longestDownCause : nil
            dialErrorCode = totals.dialCode
            ttu = totals.ttu
            transport = Self.transportCode(link.transport)
            path = Self.pathCode(link.path, transport: link.transport)
            network = ledger.hasNetwork ? (ledger.networkKind ?? "other") : "none"
            constrained = ledger.pathFlags.constrained
            expensive = ledger.pathFlags.expensive
            vpn = ledger.pathFlags.vpn
            relayOnly = ledger.relayOnly
            blockUDP = ledger.blockUDP
        }

        /// The catalog's transport words, from `TransportKind` raw values.
        static func transportCode(_ raw: String?) -> String {
            switch raw {
            case "wireguard", "webrtc", "websocket": raw ?? "unknown"
            case "tailnet": "tailscale"
            default: "unknown"
            }
        }

        /// The catalog's path words, from `LinkPathKind` raw values.
        static func pathCode(_ raw: String?, transport: String?) -> String {
            if transport == "tailnet" { return "tailnet" }
            switch raw {
            case "direct": return "direct"
            case "turn": return "turn"
            case "turnTLS": return "turn_tls"
            case "httpsRelay": return "relay"
            default: return "unknown"
            }
        }

        /// The record to submit, ended at `date` (the phone's clock; the service's `received_at` is the one to trust).
        public func record(at date: Date, id: UUID = UUID()) -> TelemetryRecord {
            var fields: [String: TelemetryRecord.Field] = [
                "link_id": .safeCode(linkID),
                "classifier_version": .number(Double(ConnectionLedger.classifierVersion)),
                "foreground_ms": .number(Double(foregroundMs)),
                "expected_up_ms": .number(Double(expectedUpMs)),
                "up_ms": .number(Double(upMs)),
                "down_service_ms": .number(Double(downServiceMs)),
                "down_dial_failed_ms": .number(Double(downDialFailedMs)),
                "down_dropped_ms": .number(Double(downDroppedMs)),
                "down_unknown_ms": .number(Double(downUnknownMs)),
                "excused_phone_network_ms": .number(Double(excusedPhoneNetworkMs)),
                "excused_mac_asleep_ms": .number(Double(excusedMacAsleepMs)),
                "excused_mac_offline_ms": .number(Double(excusedMacOfflineMs)),
                "excused_grace_ms": .number(Double(excusedGraceMs)),
                "reconnects": .number(Double(reconnects)),
                "drops": .number(Double(drops)),
                "longest_expected_down_ms": .number(Double(longestExpectedDownMs)),
                "transport": .code(transport),
                "path": .code(path),
                "network": .code(network),
                "constrained": .flag(constrained),
                "expensive": .flag(expensive),
                "vpn": .flag(vpn),
                "relay_only": .flag(relayOnly),
                "block_udp": .flag(blockUDP),
            ]
            if let longestExpectedDownCause { fields["longest_expected_down_cause"] = .code(longestExpectedDownCause.rawValue) }
            if let dialErrorCode { fields["dial_error_code"] = .safeCode(dialErrorCode) }
            if !ttu.isEmpty { fields["ttu_ms"] = .histogram(ttu) }
            return TelemetryRecord(id: id, kind: .connectionWindow, at: date, windowMs: foregroundMs, fields: fields)
        }
    }
}
