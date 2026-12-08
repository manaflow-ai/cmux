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

    public init(transport: String, path: Path, localCandidate: String? = nil, remoteCandidate: String? = nil,
                rttMillis: UInt32? = nil, rttP50Millis: UInt32? = nil, echoMillis: UInt32? = nil,
                echoP50Millis: UInt32? = nil, echoSamples: UInt64 = 0, sendBytesPerSecond: UInt64 = 0,
                receiveBytesPerSecond: UInt64 = 0) {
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
                          sendBytesPerSecond: 1_840, receiveBytesPerSecond: 96_000)
        case .directInternet:
            MacLinkReport(transport: "wireguard", path: path, localCandidate: "srflx", remoteCandidate: "srflx",
                          rttMillis: 23, rttP50Millis: 25, echoMillis: 31, echoP50Millis: 33, echoSamples: 120,
                          sendBytesPerSecond: 900, receiveBytesPerSecond: 54_000)
        case .directTailnet:
            MacLinkReport(transport: "tailnet", path: path, localCandidate: "tailnet", remoteCandidate: "tailnet",
                          rttMillis: 12, rttP50Millis: 13, echoMillis: 19, echoP50Millis: 21, echoSamples: 88,
                          sendBytesPerSecond: 700, receiveBytesPerSecond: 41_000)
        case .turn:
            MacLinkReport(transport: "wireguard", path: path, localCandidate: "relay", remoteCandidate: "srflx",
                          rttMillis: 61, rttP50Millis: 58, echoMillis: 72, echoP50Millis: 70, echoSamples: 64,
                          sendBytesPerSecond: 300, receiveBytesPerSecond: 12_000)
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
