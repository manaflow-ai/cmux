#if canImport(CmuxMobileLinkFFI)
import CmuxMobileLinkFFI
#endif
#if os(iOS) && canImport(CoreTelephony)
import CoreTelephony
#endif
import CmuxTelemetryUplink
import Foundation

/// One closed bandwidth window of a link (`cmux_mobile_link::bandwidth::Window`, the same numbers the
/// Mac's host computes for its own sending direction): rates in kilobits a second, the verdict and the
/// lanes as the link library's fixed words.
struct LinkBandwidthWindow: Sendable, Equatable {
    struct Lane: Sendable, Equatable {
        var lane: String
        var ownStream: Bool
        var bytesOut: UInt64
        var bytesIn: UInt64
        var queuedBytesMax: UInt64
        var queueAgeMaxMs: UInt64
        var blockedMs: UInt64
    }

    var ms: UInt64
    var bytesOut: UInt64
    var bytesIn: UInt64
    var txKbps: UInt64?
    var txKbpsP50: UInt64?
    var txKbpsPeak: UInt64?
    var txSamples: UInt32
    var txBusyMs: UInt64
    var txKbpsSeen: UInt64
    var rxKbpsPeak: UInt64
    var rxKbpsP50: UInt64?
    var rttMs: UInt32?
    var rttVarMs: UInt32?
    var rttMinMs: UInt32?
    var rttMaxMs: UInt32?
    var pings: UInt64
    var lost: UInt64
    var peerWaitMs: UInt32?
    var gaps: UInt32
    var verdict: String
    var waited: String?
    var behind: String?
    var lanes: [Lane]

    /// One step of the session timeline, before it is recorded.
    struct Step: Equatable {
        /// A window in which the link had room goes first when the day's budget runs low.
        var volume: SessionTimeline.Volume = .normal
        var name: TimelineWord
        var codes: [String: TimelineWord]
        var numbers: [String: Double]
        var flags: [String: Bool]
    }

    /// The window as `bandwidth` steps: one `link_window` with the link's words (`codes`: peer, mac,
    /// trace, transport), its path and the phone's network, then one `lane_window` per lane.
    func steps(codes: [String: TimelineWord], path: String, network: LinkNetworkWords.Words) -> [Step] {
        var base = codes
        base["path"] = .id(path)
        var link = base
        link["verdict"] = .id(verdict)
        if let waited { link["waited"] = .id(waited) }
        if let behind { link["behind"] = .id(behind) }
        link["network"] = network.network
        if let radio = network.radio { link["radio"] = radio }
        var numbers: [String: Double] = [
            "ms": Double(ms), "bytes_out": Double(bytesOut), "bytes_in": Double(bytesIn),
            "tx_samples": Double(txSamples), "tx_busy_ms": Double(txBusyMs), "tx_kbps_seen": Double(txKbpsSeen),
            "rx_kbps_peak": Double(rxKbpsPeak), "pings": Double(pings), "lost": Double(lost),
        ]
        let optional: [(String, Double?)] = [
            ("tx_kbps", txKbps.map { Double($0) }),
            ("tx_kbps_p50", txKbpsP50.map { Double($0) }), ("tx_kbps_peak", txKbpsPeak.map { Double($0) }),
            ("rx_kbps_p50", rxKbpsP50.map { Double($0) }), ("rtt_ms", rttMs.map { Double($0) }),
            ("rtt_var_ms", rttVarMs.map { Double($0) }), ("rtt_min_ms", rttMinMs.map { Double($0) }),
            ("rtt_max_ms", rttMaxMs.map { Double($0) }), ("peer_wait_ms", peerWaitMs.map { Double($0) }),
            ("gaps", gaps > 0 ? Double(gaps) : nil),
        ]
        for (key, value) in optional { if let value { numbers[key] = value } }
        var all = [Step(volume: verdict == "app_limited" ? .high : .normal, name: "link_window", codes: link, numbers: numbers,
                        flags: ["vpn": network.vpn, "expensive": network.expensive, "constrained": network.constrained])]
        // A lane gets a step of its own when it queued or held something, and every lane does when more
        // than one moved bytes (`Window::told_lanes`, the Mac's rule): one lane with an empty queue says
        // nothing the link's own bytes do not.
        let moved = lanes.count { $0.bytesOut + $0.bytesIn > 0 }
        for lane in lanes where moved > 1 || lane.queuedBytesMax > 0 || lane.blockedMs > 0 {
            var words = base
            words["lane"] = .id(lane.lane)
            all.append(Step(name: "lane_window", codes: words, numbers: [
                "ms": Double(ms), "bytes_out": Double(lane.bytesOut), "bytes_in": Double(lane.bytesIn),
                "queued_bytes": Double(lane.queuedBytesMax), "queue_age_ms": Double(lane.queueAgeMaxMs),
                "blocked_ms": Double(lane.blockedMs),
            ], flags: ["own_stream": lane.ownStream]))
        }
        return all
    }

    func record(codes: [String: TimelineWord], path: String) {
        for step in steps(codes: codes, path: path, network: LinkNetworkWords.shared.words) {
            SessionTimeline.shared.emit(.bandwidth, step.name, codes: step.codes, numbers: step.numbers, flags: step.flags,
                                        volume: step.volume)
        }
    }
}

/// The phone's network as the session timeline names it, kept so each bandwidth window can say what it
/// travelled on: the kind, whether a VPN carries it, the system's expensive and constrained flags, and on
/// cellular the radio generation. Set by ``NetworkPathMonitor`` on every path update; words and flags only.
final class LinkNetworkWords: @unchecked Sendable {
    struct Words: Sendable, Equatable {
        var network: TimelineWord = "other"
        var vpn = false
        var expensive = false
        var constrained = false
        /// `5g`, `5g_nsa`, `lte`, `3g`, `2g` or `unknown`; nil off cellular.
        var radio: TimelineWord?
    }

    static let shared = LinkNetworkWords()
    private let lock = NSLock()
    private var current = Words()

    var words: Words {
        var words = lock.withLock { current }
        if words.network == "cellular" { words.radio = Self.radio() }
        return words
    }

    func set(network: TimelineWord, vpn: Bool, expensive: Bool, constrained: Bool) {
        lock.withLock { current = Words(network: network, vpn: vpn, expensive: expensive, constrained: constrained) }
    }

    #if os(iOS) && canImport(CoreTelephony)
    nonisolated(unsafe) private static let telephony = CTTelephonyNetworkInfo()

    /// The data line's radio generation, where the system says.
    static func radio() -> TimelineWord {
        let all = telephony.serviceCurrentRadioAccessTechnology ?? [:]
        guard let technology = telephony.dataServiceIdentifier.flatMap({ all[$0] }) ?? all.values.first else { return "unknown" }
        switch technology {
        case CTRadioAccessTechnologyNR: return "5g"
        case CTRadioAccessTechnologyNRNSA: return "5g_nsa"
        case CTRadioAccessTechnologyLTE: return "lte"
        case CTRadioAccessTechnologyWCDMA, CTRadioAccessTechnologyHSDPA, CTRadioAccessTechnologyHSUPA,
             CTRadioAccessTechnologyeHRPD, CTRadioAccessTechnologyCDMAEVDORev0, CTRadioAccessTechnologyCDMAEVDORevA,
             CTRadioAccessTechnologyCDMAEVDORevB:
            return "3g"
        case CTRadioAccessTechnologyGPRS, CTRadioAccessTechnologyEdge, CTRadioAccessTechnologyCDMA1x: return "2g"
        default: return "unknown"
        }
    }
    #else
    static func radio() -> TimelineWord { "unknown" }
    #endif
}

#if canImport(CmuxMobileLinkFFI)
extension LinkBandwidthWindow {
    init(_ window: BandwidthWindow) {
        self.init(
            ms: window.ms, bytesOut: window.bytesOut, bytesIn: window.bytesIn, txKbps: window.txKbps,
            txKbpsP50: window.txKbpsP50,
            txKbpsPeak: window.txKbpsPeak, txSamples: window.txSamples, txBusyMs: window.txBusyMs,
            txKbpsSeen: window.txKbpsSeen, rxKbpsPeak: window.rxKbpsPeak, rxKbpsP50: window.rxKbpsP50,
            rttMs: window.rttMs, rttVarMs: window.rttVarMs, rttMinMs: window.rttMinMs, rttMaxMs: window.rttMaxMs,
            pings: window.pings, lost: window.lost, peerWaitMs: window.peerWaitMs, gaps: window.gaps,
            verdict: window.verdict, waited: window.waited, behind: window.behind,
            lanes: window.lanes.map {
                Lane(lane: $0.lane, ownStream: $0.ownStream, bytesOut: $0.bytesOut, bytesIn: $0.bytesIn,
                     queuedBytesMax: $0.queuedBytesMax, queueAgeMaxMs: $0.queueAgeMaxMs, blockedMs: $0.blockedMs)
            }
        )
    }
}

/// Reads one link once a second while the session timeline is on and records each bandwidth window the
/// link library closes (`LinkHandle.bandwidthTick`). While the timeline is off it reads nothing: it wakes
/// every five seconds only to see whether that changed. A path change and the link's end close the window
/// in progress, so a window never spans two paths.
///
/// The first look is at link up, not a wait later: the library's meter counts from link up, so with the
/// timeline on a launch's first reads are in the first window, and with it off the meter is forgotten at
/// once and nothing from before the timeline came on is ever told.
final class LinkBandwidthTimeline: Sendable {
    private let task: Task<Void, Never>

    init(handle: LinkHandle, tags: LinkTimelineTags) {
        task = Task.detached(priority: .utility) { [weak handle] in
            var on = false
            var first = true
            var path = ""
            while !Task.isCancelled {
                if !first { try? await Task.sleep(for: on ? .seconds(1) : .seconds(5)) }
                guard let handle else { return }
                let now = SessionTimeline.shared.isOn
                if !now {
                    // Off: nothing of the window in progress, or of the link so far, is kept.
                    if on || first { handle.bandwidthReset() }
                    on = false
                    first = false
                    if handle.isClosed() { return }
                    continue
                }
                let current = handle.path().kind.rawValue
                if !on { path = current }
                on = true
                first = false
                let ended = handle.isClosed() || Task.isCancelled
                // The window so far belongs to the path it travelled.
                let closed = ended || current != path ? handle.bandwidthFlush() : handle.bandwidthTick()
                if let closed { LinkBandwidthWindow(closed).record(codes: tags.codes, path: path) }
                path = current
                if ended { return }
            }
        }
    }

    func cancel() {
        task.cancel()
    }

    deinit {
        task.cancel()
    }
}
#endif
