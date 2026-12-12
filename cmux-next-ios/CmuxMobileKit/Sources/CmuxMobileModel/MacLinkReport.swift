import Foundation

/// What one Mac's link is doing now, as the Rust link reports it (`cmux_mobile_link::link_report`):
/// the path the session rides, the candidate types at each end, the round trip, keystroke-to-echo
/// latency and throughput. Settings → Transport → Connection and the DEV link overlay show it.
public struct MacLinkReport: Equatable, Sendable {
    /// Where the session's packets go (Rust `PathLabel`).
    public enum Path: String, Equatable, Sendable, CaseIterable {
        case directLAN = "direct-lan"
        case directInternet = "direct-internet"
        case directTailnet = "direct-tailnet"
        case turn
        case turnTLS = "turn-tls"
        case httpsRelay = "https-relay"
        case none

        /// Peer to peer, no relay in between.
        public var isDirect: Bool {
            switch self {
            case .directLAN, .directInternet, .directTailnet: true
            case .turn, .turnTLS, .httpsRelay, .none: false
            }
        }

        /// What Settings and the DEV overlay call the path.
        public var title: String {
            switch self {
            case .directLAN: String(localized: "mobile.link.path.directLAN", defaultValue: "Direct LAN", bundle: .module)
            case .directInternet: String(localized: "mobile.link.path.directInternet", defaultValue: "Direct internet", bundle: .module)
            case .directTailnet: String(localized: "mobile.link.path.directTailnet", defaultValue: "Tailnet", bundle: .module)
            case .turn: String(localized: "mobile.link.path.turn", defaultValue: "TURN relay", bundle: .module)
            case .turnTLS: String(localized: "mobile.link.path.turnTLS", defaultValue: "TURN over TLS", bundle: .module)
            case .httpsRelay: String(localized: "mobile.link.path.httpsRelay", defaultValue: "HTTPS relay", bundle: .module)
            case .none: String(localized: "mobile.link.path.none", defaultValue: "No path", bundle: .module)
            }
        }
    }

    /// The most Macs Settings → Transport → Connection and the DEV overlay list (a phone links a
    /// handful; the rest are left out, by name order).
    public static let shownMacsCap = 8

    /// The DEV switch that shows the link overlay over every screen (``DevSwitches``): `off` or `on`.
    public static let overlaySwitchName = "debug.linkOverlay"
    /// `devswitch.debug.linkOverlay`.
    public static var overlaySwitchKey: String { DevSwitches.key(overlaySwitchName) }

    /// `9 ms` in the reader's locale.
    public static func millis(_ value: UInt32) -> String {
        Duration.milliseconds(Int64(value)).formatted(.units(allowed: [.milliseconds], width: .abbreviated))
    }

    /// The transport's name: `Built-in` (WireGuard, named as Settings > Connection names it), `WebRTC` or `Tailnet`.
    public var transportTitle: String {
        switch transport {
        case "wireguard": String(localized: "mobile.transport.builtIn", defaultValue: "Built-in", bundle: .module)
        case "webrtc": "WebRTC"
        case "tailnet": "Tailnet"
        default: transport
        }
    }

    /// The overlay's one line: `RTT 4 ms · Echo 9 ms` (a dash for what is not measured yet).
    public var overlayLine: String {
        let rtt = rttMillis.map(Self.millis) ?? "–"
        let echo = echoSamples > 0 ? (echoMillis.map(Self.millis) ?? "–") : "–"
        let rttText = String(localized: "mobile.link.overlay.rtt", defaultValue: "RTT \(rtt)", bundle: .module)
        let echoText = String(localized: "mobile.link.overlay.echo", defaultValue: "Echo \(echo)", bundle: .module)
        return "\(rttText) · \(echoText)"
    }

    /// `webrtc`, `wireguard` or `tailnet`.
    public var transport: String
    public var path: Path
    /// Candidate types of the selected pair (`host`, `srflx`, `prflx`, `relay`, `tailnet`), nil when unknown.
    public var localCandidate: String?
    public var remoteCandidate: String?
    public var rttMillis: UInt32?
    public var rttP50Millis: UInt32?
    /// The last keystroke's echo: from the keystroke leaving to the Mac's next output.
    public var echoMillis: UInt32?
    public var echoP50Millis: UInt32?
    public var echoSamples: UInt64
    public var sendBytesPerSecond: UInt64
    public var receiveBytesPerSecond: UInt64
    /// What a transport change should move (``Proof``); empty until the link has something to say.
    public var proof: Proof

    public init(transport: String, path: Path, localCandidate: String? = nil, remoteCandidate: String? = nil,
                rttMillis: UInt32? = nil, rttP50Millis: UInt32? = nil, echoMillis: UInt32? = nil,
                echoP50Millis: UInt32? = nil, echoSamples: UInt64 = 0, sendBytesPerSecond: UInt64 = 0,
                receiveBytesPerSecond: UInt64 = 0, proof: Proof = Proof()) {
        self.proof = proof
        self.transport = transport
        self.path = path
        self.localCandidate = localCandidate
        self.remoteCandidate = remoteCandidate
        self.rttMillis = rttMillis
        self.rttP50Millis = rttP50Millis
        self.echoMillis = echoMillis
        self.echoP50Millis = echoP50Millis
        self.echoSamples = echoSamples
        self.sendBytesPerSecond = sendBytesPerSecond
        self.receiveBytesPerSecond = receiveBytesPerSecond
    }

    /// What a transport change should move, measured by the Rust link since the link came up
    /// (`cmux_mobile_link::link_proof`): the same numbers the phone's path report carries per
    /// build, so a person can read on their own phone what a build did to their link. Each line
    /// below is nil until there is something to show.
    public struct Proof: Equatable, Sendable {
        /// One series: the latest sample, the median, and how many were taken.
        public struct Timing: Equatable, Sendable {
            public var millis: UInt32?
            public var p50Millis: UInt32?
            public var samples: UInt64

            public init(millis: UInt32? = nil, p50Millis: UInt32? = nil, samples: UInt64 = 0) {
                self.millis = millis
                self.p50Millis = p50Millis
                self.samples = samples
            }
        }

        /// A frame out on the input lane (a keystroke) to the Mac's reply on it.
        public var inputRoundTrip: Timing
        /// A ping on the main stream while it carries a transfer.
        public var busyRoundTrip: Timing
        /// A network or path change to the next pong on the main stream.
        public var afterPathChange: Timing
        /// The app's link checks: run, slow enough to ask on the input lane too, answered there, unanswered.
        public var probes: UInt64
        public var probesLate: UInt64
        public var probesOnInputLane: UInt64
        public var probesFailed: UInt64
        /// The rate of uploads the link held back; nil when none was.
        public var heldUploadBytesPerSecond: UInt64?
        public var peakSendBytesPerSecond: UInt64
        public var peakReceiveBytesPerSecond: UInt64
        /// The tunnel's loss repair (times it turned on by itself, packets rebuilt); nil off the tunnel.
        public var repairTurnOns: UInt64?
        public var repairRebuilt: UInt64?

        public init(inputRoundTrip: Timing = Timing(), busyRoundTrip: Timing = Timing(), afterPathChange: Timing = Timing(),
                    probes: UInt64 = 0, probesLate: UInt64 = 0, probesOnInputLane: UInt64 = 0, probesFailed: UInt64 = 0,
                    heldUploadBytesPerSecond: UInt64? = nil, peakSendBytesPerSecond: UInt64 = 0,
                    peakReceiveBytesPerSecond: UInt64 = 0, repairTurnOns: UInt64? = nil, repairRebuilt: UInt64? = nil) {
            self.inputRoundTrip = inputRoundTrip
            self.busyRoundTrip = busyRoundTrip
            self.afterPathChange = afterPathChange
            self.probes = probes
            self.probesLate = probesLate
            self.probesOnInputLane = probesOnInputLane
            self.probesFailed = probesFailed
            self.heldUploadBytesPerSecond = heldUploadBytesPerSecond
            self.peakSendBytesPerSecond = peakSendBytesPerSecond
            self.peakReceiveBytesPerSecond = peakReceiveBytesPerSecond
            self.repairTurnOns = repairTurnOns
            self.repairRebuilt = repairRebuilt
        }

        /// `1.2 MB/s` in the reader's locale.
        public static func rate(_ bytesPerSecond: UInt64) -> String {
            let amount = Int64(clamping: bytesPerSecond).formatted(.byteCount(style: .binary))
            return String(localized: "mobile.link.rate", defaultValue: "\(amount)/s", bundle: .module)
        }

        /// `24 · 3 slow · 2 on input · 1 failed`, nil before the first check.
        public var checksLine: String? {
            guard probes > 0 else { return nil }
            return String(localized: "mobile.link.checks",
                          defaultValue: "\(probes.formatted()) · \(probesLate.formatted()) slow · \(probesOnInputLane.formatted()) on input · \(probesFailed.formatted()) failed",
                          bundle: .module)
        }

        /// The rate of an upload the link held back, nil when none was.
        public var heldUploadLine: String? { heldUploadBytesPerSecond.map(Self.rate) }

        /// `1.2 MB/s up · 4.8 MB/s down`: the best second each way, nil before any traffic.
        public var peakLine: String? {
            guard peakSendBytesPerSecond > 0 || peakReceiveBytesPerSecond > 0 else { return nil }
            let up = Self.rate(peakSendBytesPerSecond)
            let down = Self.rate(peakReceiveBytesPerSecond)
            return String(localized: "mobile.link.peak", defaultValue: "\(up) up · \(down) down", bundle: .module)
        }

        /// `Turned on: 2 · Rebuilt: 40`, nil off the tunnel and while repair never ran.
        public var repairLine: String? {
            guard let turnOns = repairTurnOns, let rebuilt = repairRebuilt, turnOns > 0 || rebuilt > 0 else { return nil }
            return String(localized: "mobile.link.repair",
                          defaultValue: "Turned on: \(turnOns.formatted()) · Rebuilt: \(rebuilt.formatted())", bundle: .module)
        }
    }

    /// `host → srflx`, nil when neither end is known.
    public var candidates: String? {
        guard localCandidate != nil || remoteCandidate != nil else { return nil }
        return "\(localCandidate ?? "?") → \(remoteCandidate ?? "?")"
    }

    /// One fixed report per path, for DEBUG captures (`-cmux-mobile-link-report-demo <path>`); never a real link.
    public static func demo(_ path: Path) -> MacLinkReport {
        switch path {
        case .directLAN:
            MacLinkReport(transport: "wireguard", path: path, localCandidate: "host", remoteCandidate: "host",
                          rttMillis: 4, rttP50Millis: 5, echoMillis: 9, echoP50Millis: 11, echoSamples: 214,
                          sendBytesPerSecond: 1_840, receiveBytesPerSecond: 96_000,
                          // A quiet link on the LAN: keys and checks only, nothing moved, held back or repaired.
                          proof: Proof(inputRoundTrip: .init(millis: 6, p50Millis: 7, samples: 214),
                                       probes: 12, peakSendBytesPerSecond: 4_100, peakReceiveBytesPerSecond: 310_000,
                                       repairTurnOns: 0, repairRebuilt: 0))
        case .directInternet:
            MacLinkReport(transport: "wireguard", path: path, localCandidate: "srflx", remoteCandidate: "srflx",
                          rttMillis: 23, rttP50Millis: 25, echoMillis: 31, echoP50Millis: 33, echoSamples: 120,
                          sendBytesPerSecond: 900, receiveBytesPerSecond: 54_000)
        case .directTailnet:
            MacLinkReport(transport: "tailnet", path: path, localCandidate: "tailnet", remoteCandidate: "tailnet",
                          rttMillis: 12, rttP50Millis: 13, echoMillis: 19, echoP50Millis: 21, echoSamples: 88,
                          sendBytesPerSecond: 700, receiveBytesPerSecond: 41_000)
        case .turn:
            // A relayed link that moved networks, carried an upload and had its repair turn on: every proof row.
            MacLinkReport(transport: "wireguard", path: path, localCandidate: "relay", remoteCandidate: "srflx",
                          rttMillis: 61, rttP50Millis: 58, echoMillis: 72, echoP50Millis: 70, echoSamples: 64,
                          sendBytesPerSecond: 300, receiveBytesPerSecond: 12_000,
                          proof: Proof(inputRoundTrip: .init(millis: 66, p50Millis: 63, samples: 64),
                                       busyRoundTrip: .init(millis: 118, p50Millis: 110, samples: 31),
                                       afterPathChange: .init(millis: 81, p50Millis: 92, samples: 3),
                                       probes: 24, probesLate: 3, probesOnInputLane: 2, probesFailed: 1,
                                       heldUploadBytesPerSecond: 2_267_000, peakSendBytesPerSecond: 2_300_000,
                                       peakReceiveBytesPerSecond: 9_318_000, repairTurnOns: 2, repairRebuilt: 40))
        case .turnTLS:
            MacLinkReport(transport: "wireguard", path: path, localCandidate: "relay", remoteCandidate: "relay",
                          rttMillis: 88, rttP50Millis: 90, echoMillis: 104, echoP50Millis: 101, echoSamples: 40,
                          sendBytesPerSecond: 250, receiveBytesPerSecond: 9_000)
        case .httpsRelay:
            MacLinkReport(transport: "wireguard", path: path, rttMillis: 140, rttP50Millis: 136,
                          echoMillis: 162, echoP50Millis: 158, echoSamples: 22,
                          sendBytesPerSecond: 200, receiveBytesPerSecond: 6_000)
        case .none:
            MacLinkReport(transport: "wireguard", path: path)
        }
    }
}

extension AppStore {
    /// Keeps ``macLinkReport`` current about once a second until the calling task ends: a view that
    /// shows the reports runs it from its `.task`, so no report is read while none is on screen.
    public func followLinkReports(every interval: Duration = .seconds(1)) async {
        while !Task.isCancelled {
            readLinkReports?()
            do { try await Task.sleep(for: interval) } catch { return }
        }
    }
}
