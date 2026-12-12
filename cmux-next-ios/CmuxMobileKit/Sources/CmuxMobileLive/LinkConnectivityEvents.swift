import CmuxConnectivityTelemetry
import struct CmuxMobileModel.WorkspaceListLoad
import CmuxMobileTransport
import CmuxTelemetryUplink
import Foundation

/// What the phone's link to a Mac reports to connectivity telemetry
/// (``ConnectivityTelemetry``): one event per phase change, dial, probe, drop, roam and media
/// change. Fixed words and numbers go to everyone; the Mac id, error text and reasons are
/// ``ConnectivityEvent/Value/text`` and reach only the cmux team's records.
///
/// The link's numbers also go to ``LatencyRecorder`` (docs/OBSERVABILITY.md): `link_rtt` from the
/// round trip a connect and each probe measured, `dial` from each step of a dial and its total,
/// and what the Rust link measured about itself (``measured(_:transport:path:)``).
struct LinkConnectivityEvents: Sendable {
    let telemetry: ConnectivityTelemetry
    var latency: LatencyRecorder = .shared
    /// The session timeline's gate (``SessionTimeline/isOn``): what only the team sends (`wg_handshake`).
    var team: @Sendable () -> Bool = { SessionTimeline.shared.isOn }

    func phaseChanged(_ phase: LinkMachine.Phase, macID: String?) {
        var fields: [String: ConnectivityEvent.Value] = ["phase": .code(Self.name(phase))]
        if let macID { fields["mac_id"] = .text(macID) }
        var outcome = ConnectivityEvent.Outcome.info
        switch phase {
        case .idle, .macOffline:
            break
        case .signedOut:
            // The service refused even a fresh token: the session was revoked.
            outcome = .failure
        case .connecting(let transport, let attempt):
            fields["transport"] = .code(transport.rawValue)
            fields["attempt"] = .number(Double(attempt))
        case .connected(let transport, let path, let rtt):
            outcome = .success
            fields["transport"] = .code(transport.rawValue)
            fields["path"] = .code(path.rawValue)
            if let rtt { fields["rtt_ms"] = .number(Double(rtt)) }
        case .waiting(let transport, let attempt, let reason, let retryIn):
            outcome = .failure
            fields["transport"] = .code(transport.rawValue)
            fields["attempt"] = .number(Double(attempt))
            fields["retry_in_ms"] = .number(Double(retryIn.components.seconds * 1000 + retryIn.components.attoseconds / 1_000_000_000_000_000))
            fields["reason"] = .text(reason)
        }
        telemetry.record(.link, "phase", outcome: outcome, fields: fields)
    }

    func dialStarted(transport: TransportKind, endpoint: LinkEndpoint) {
        telemetry.record(.link, "dial_start", fields: [
            "transport": .code(transport.rawValue),
            "relay_only": .flag(endpoint.relayOnly),
            "block_udp": .flag(endpoint.blockUDP),
            "proxy_only": .flag(endpoint.proxyOnly),
            "drop_wireguard": .flag(endpoint.dropWireGuard),
            "mac_id": .text(endpoint.macDeviceID),
            "team_id": .text(endpoint.teamID),
        ], detail: endpoint.baseURL.absoluteString)
    }

    func dialSkipped(macID: String) {
        telemetry.record(.link, "dial_skipped", outcome: .failure, fields: [
            "cause": .code("not_registered"), "mac_id": .text(macID),
        ])
    }

    func connected(_ timings: [(String, Double)], transport: TransportKind? = nil) {
        var fields: [String: ConnectivityEvent.Value] = [:]
        for (step, ms) in timings {
            fields["ms_\(Self.word(step))"] = .number(ms.rounded())
            latency.record(surface: .dial, op: Self.word(step), ms: ms, context: .init(transport: transport.map(LatencyRecorder.Transport.init)))
        }
        // The marks count from the dial's start, so the WireGuard handshake is the time between its
        // initiation and the Mac's response: `dial` `wg_handshake` (OBSERVABILITY.md).
        // Team only (the session timeline's gate).
        if team(), let handshake = Self.handshakeMs(timings) {
            fields["ms_wg_handshake"] = .number(handshake.rounded())
            latency.record(surface: .dial, op: "wg_handshake", ms: handshake,
                           context: .init(transport: transport.map(LatencyRecorder.Transport.init)))
        }
        telemetry.record(.link, "dial_ok", outcome: .success, fields: fields)
    }

    /// The WireGuard handshake's duration from a dial's cumulative marks (the list load's own
    /// measure, ``WorkspaceListLoad/handshakeMs(_:)``).
    static func handshakeMs(_ timings: [(String, Double)]) -> Double? { WorkspaceListLoad.handshakeMs(timings) }

    /// The failure's code for telemetry: the Rust link's own code when it is one short word, else a fixed word.
    static func errorCode(_ error: any Error) -> String {
        if let error = error as? LinkError {
            let isWord = (1...40).contains(error.code.utf8.count) && error.code.utf8.allSatisfy { byte in
                (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x30 && byte <= 0x39) || byte == 0x5F || byte == 0x2D
            }
            return isWord ? error.code : "other"
        }
        return error is any LinkServiceFailure ? "service_refused" : "other"
    }

    /// How long one dial took end to end (the token excluded), and how it ended. A dial a newer
    /// one cancelled is not an outcome and is not reported.
    func dialTimed(since start: TimeInterval, outcome: LatencyRecorder.Outcome, transport: TransportKind) {
        latency.record(surface: .dial, op: "total", since: start, outcome: outcome,
                       context: .init(transport: LatencyRecorder.Transport(transport)))
    }

    /// The link is back after it dropped under the phone, `start` being when it dropped
    /// (``LatencyRecorder/now()``): time to usable by `reconnect`, never mixed with a launch's.
    func reconnected(since start: TimeInterval, transport: TransportKind, path: LinkPathKind) {
        latency.record(surface: .ttu, op: "link", since: start,
                       context: .init(transport: .init(transport), path: .init(path), population: .reconnect))
    }

    /// The link came up with `rtt` (the round trip the dial measured; nil when it measured none).
    func linkUp(transport: TransportKind, path: LinkPathKind, rtt: UInt32?) {
        guard let rtt else { return }
        latency.record(surface: .linkRTT, op: "connect", ms: Double(rtt),
                       context: .init(transport: .init(transport), path: .init(path)))
    }

    func dialFailed(_ error: any Error, transport: TransportKind) {
        var fields: [String: ConnectivityEvent.Value] = ["transport": .code(transport.rawValue)]
        if let error = error as? LinkError {
            fields["error_code"] = .safeCode(error.code)
            if !error.message.isEmpty { fields["error_message"] = .text(error.message) }
        } else {
            fields["error_code"] = .code(error is any LinkServiceFailure ? "service_refused" : "other")
            fields["error_type"] = .code(Self.word(String(describing: type(of: error))))
        }
        telemetry.record(.link, "dial_failed", outcome: .failure, fields: fields, detail: String(describing: error))
    }

    func probed(_ result: Result<UInt32?, any Error>, transport: TransportKind? = nil, path: LinkPathKind? = nil) {
        let context = LatencyRecorder.Context(transport: transport.map(LatencyRecorder.Transport.init), path: path.map(LatencyRecorder.Path.init))
        switch result {
        case .success(let rtt):
            var fields: [String: ConnectivityEvent.Value] = ["answered_by": .code(rtt == nil ? "traffic" : "pong")]
            if let rtt {
                fields["rtt_ms"] = .number(Double(rtt))
                latency.record(surface: .linkRTT, op: "probe", ms: Double(rtt), context: context)
            }
            telemetry.record(.link, "probe_ok", outcome: .success, fields: fields)
        case .failure(let error):
            let code = (error as? LinkError).map { ConnectivityEvent.Value.safeCode($0.code) } ?? .code("other")
            // The probe's duration is its timeout, not a round trip: only the failure is counted.
            latency.record(surface: .linkRTT, op: "probe", ms: 0, outcome: (error as? LinkError)?.isTimeout == true ? .timeout : .fail, context: context)
            telemetry.record(.link, "probe_failed", outcome: .failure, fields: ["error_code": code],
                             detail: String(describing: error))
        }
    }

    /// What the Rust link measured since it was last asked (``MacLink/takeLinkProof()``), as
    /// `latency_window` records keyed by how the link travels now: the wait after a path change
    /// (`link_rtt` `path_change`) and the round trip under a transfer (`link_rtt` `busy`) as
    /// durations, a ping given up counted as a timeout; the rest as `link_quality` counts. Nothing
    /// here is sent to connectivity telemetry: there is no event, only numbers.
    func measured(_ proof: LinkProofSample, transport: TransportKind?, path: LinkPathKind?) {
        let context = LatencyRecorder.Context(transport: transport.map(LatencyRecorder.Transport.init), path: path.map(LatencyRecorder.Path.init))
        func series(_ op: String, _ millis: [UInt32], givenUp: UInt64) {
            for ms in millis { latency.record(surface: .linkRTT, op: op, ms: Double(ms), context: context) }
            // A ping given up has no round trip: only the timeout is counted.
            for _ in 0..<min(givenUp, 64) { latency.record(surface: .linkRTT, op: op, ms: 0, outcome: .timeout, context: context) }
        }
        series("path_change", proof.afterPathChangeMillis, givenUp: proof.afterPathChangeGivenUp)
        series("busy", proof.busyRoundTripMillis, givenUp: proof.busyGivenUp)
        let quality = LatencyRecorder.LinkQuality(
            probeCount: Double(proof.probes), probeLateCount: Double(proof.probesLate), probeLaneCount: Double(proof.probesOnInputLane),
            repairOnCount: Double(proof.repairTurnOns), repairRebuiltCount: Double(proof.repairRebuilt),
            heldMs: Double(proof.heldMillis), heldBytes: Double(proof.heldBytes),
            peakUpBytes: Double(proof.peakSendBytes), peakDownBytes: Double(proof.peakReceiveBytes),
            dropCount: proof.closed ? 1 : 0, dropBusyCount: proof.closed && proof.closedBusy ? 1 : 0,
            dropProbeCount: proof.closed && proof.closedAfterProbe ? 1 : 0)
        if !quality.isEmpty {
            latency.record(surface: .linkQuality, op: "link", context: context, counters: .init(link: quality))
        }
    }

    func dropped(reason: String) {
        telemetry.record(.link, "dropped", outcome: .failure, fields: ["reason": .text(reason)])
    }

    func roamed(_ steps: [(String, Double)]) {
        var fields: [String: ConnectivityEvent.Value] = ["steps": .number(Double(steps.count))]
        for (step, ms) in steps {
            fields["ms_\(Self.word(step))"] = .number(ms.rounded())
            let word = Self.word(step)
            latency.record(surface: .dial, op: word.hasPrefix("roam_") ? word : "roam_" + String(word.prefix(30)), ms: ms)
        }
        telemetry.record(.network, "roamed", outcome: steps.isEmpty ? .failure : .success, fields: fields)
    }

    func media(_ state: VideoMediaState) {
        switch state {
        case .off: telemetry.record(.link, "media", fields: ["state": .code("off")])
        case .connecting: telemetry.record(.link, "media", fields: ["state": .code("connecting")])
        case .up(let path, let rtt):
            var fields: [String: ConnectivityEvent.Value] = ["state": .code("up"), "path": .code(path.rawValue)]
            if let rtt { fields["rtt_ms"] = .number(Double(rtt)) }
            telemetry.record(.link, "media", outcome: .success, fields: fields)
        case .failed(let reason):
            telemetry.record(.link, "media", outcome: .failure, fields: ["state": .code("failed"), "reason": .text(reason)])
        }
    }

    static func name(_ phase: LinkMachine.Phase) -> String {
        switch phase {
        case .idle: "idle"
        case .macOffline: "mac_offline"
        case .connecting: "connecting"
        case .connected: "connected"
        case .waiting: "waiting"
        case .signedOut: "signed_out"
        }
    }

    /// A step or type name as one snake_case word (a timing step from the link, a Swift type).
    static func word(_ raw: String) -> String {
        let mapped = raw.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "_" }
        let word = String(mapped.prefix(36))
        return word.isEmpty ? "unknown" : word
    }
}

extension LatencyRecorder.Transport {
    init(_ kind: TransportKind) {
        switch kind {
        case .webRTC: self = .webrtc
        case .wireGuard: self = .wireguard
        case .tailnet: self = .tailscale
        }
    }
}

extension LatencyRecorder.Path {
    init(_ kind: LinkPathKind) {
        switch kind {
        case .direct: self = .direct
        case .turn: self = .turn
        case .turnTLS: self = .turnTLS
        case .httpsRelay: self = .relay
        case .noPath: self = .unknown
        }
    }
}
