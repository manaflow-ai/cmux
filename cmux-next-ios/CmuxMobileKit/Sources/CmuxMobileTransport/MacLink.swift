import Foundation

/// Which transport carries the link. Users switch it in Settings → Connection.
public enum TransportKind: String, CaseIterable, Codable, Sendable {
    case webRTC = "webrtc"
    case wireGuard = "wireguard"
    /// Tailscale only: plain TCP over the person's tailnet, through the
    /// Tailscale app's VPN (PROTOCOL.md "Tailscale-only links"). The built-in
    /// WireGuard never runs.
    case tailnet = "tailnet"

    public var displayName: String {
        switch self {
        case .webRTC: "WebRTC"
        // As Settings > Connection names it (TransportKind.title in CmuxMobileModel).
        case .wireGuard: "Built-in"
        case .tailnet: "Tailscale"
        }
    }
}

/// How the bytes currently travel.
public enum LinkPathKind: String, Sendable {
    case direct, turn
    /// TURN whose leg to the server is TLS (a network that blocks UDP).
    case turnTLS
    /// cmux's own WebSocket relay over HTTPS (WireGuard): neither UDP nor
    /// the TURN host gets through (PROTOCOL.md "WebSocket relay").
    case httpsRelay
    /// No working route at the moment (WireGuard).
    case noPath
}

/// The WebRTC media session beside a WireGuard link, which carries browser
/// video while it works (verify/hybrid-link.md). Links over WebRTC, and Macs
/// without media sessions, stay `off`.
public enum VideoMediaState: Equatable, Sendable {
    /// No session: no browser tab is shown (or this link has none).
    case off
    case connecting
    /// Up over `path`; `rttMillis` is its ICE pair's round trip.
    case up(LinkPathKind, rttMillis: UInt32?)
    /// It failed or dropped: browser video rides the WireGuard tunnel until a retry works.
    case failed(reason: String)

    /// The status line's part ("video WebRTC (TURN)"), nil when there is
    /// nothing to add (video then rides the link itself).
    public var statusLabel: String? {
        switch self {
        case .off, .connecting: nil
        case .up(let path, _): "video WebRTC (\(path == .direct ? "direct" : path.shortName))"
        case .failed: "video on the link"
        }
    }
}

extension LinkPathKind {
    /// "TURN", "TURN over TLS" or "no path".
    var shortName: String {
        switch self {
        case .direct: "direct"
        case .turn: "TURN"
        case .turnTLS: "TURN over TLS"
        case .httpsRelay: "cmux relay"
        case .noPath: "no path"
        }
    }
}

/// Connection state shown in banners and Settings.
public enum LinkState: Equatable, Sendable {
    case idle
    case connecting(TransportKind)
    case connected(TransportKind, LinkPathKind, rttMillis: UInt32?)
    /// The media session beside a WireGuard link changed.
    case media(VideoMediaState)
    case disconnected(reason: String)
}

/// A transport-agnostic connection to one Mac. Implementations: `FFIMacLink`
/// (Rust cmux-mobile-link over WebRTC or WireGuard) and `MockMacLink`.
public protocol MacLink: AnyObject, Sendable {
    var transport: TransportKind { get }
    var states: AsyncStream<LinkState> { get }
    /// Opens a named service channel (`daemon`, `acpmux`, `file`, `echo`).
    func openChannel(service: String, args: [String: String]) async throws -> any LinkChannel
    /// Opens a channel on the input lane (PROTOCOL.md "Lanes"): terminal
    /// keystrokes and their replies, which then never wait behind bulk
    /// output. A link without one opens an ordinary channel.
    func openInputChannel(service: String, args: [String: String]) async throws -> any LinkChannel
    /// Opens a channel on the Workspaces list's lane (PROTOCOL.md "Lanes", `list`): a list load
    /// then sits in front of no keystroke, and nothing a chat or a file sends in front of the
    /// list. A link or a Mac without that lane opens what ``openInputChannel(service:args:)``
    /// does, as the list's channel was before the lane.
    func openListChannel(service: String, args: [String: String]) async throws -> any LinkChannel
    /// Opens the chats' `acpmux` channel. The real link splits it by what is on screen
    /// (PROTOCOL.md "Lanes", `chat` and `body`; cmux-mobile-link `chat_split`): the chats on
    /// screen and a prompt's images each get an acpmux connection of their own, and the channel
    /// is then an ``OnScreenChats``. A link without that opens the ordinary channel.
    func openChatsChannel(args: [String: String]) async throws -> any LinkChannel
    /// Opens a channel on the open chat's lane (PROTOCOL.md "Lanes", `chat`) for a service
    /// other than the chats' own: a conversation on screen whose words must wait behind no
    /// background chat, list or file (Chief's). The lane is fixed for the channel's life. A
    /// link or a Mac without that lane opens an ordinary channel.
    func openChatChannel(service: String, args: [String: String]) async throws -> any LinkChannel
    /// Opens a channel on the lane for large bodies (PROTOCOL.md "Lanes", `body`): a file or a
    /// video, which then waits behind no chat and no chat behind it. A link without one opens an
    /// ordinary channel.
    func openBodyChannel(service: String, args: [String: String]) async throws -> any LinkChannel
    /// Whether ``openInputChannel(service:args:)`` reaches the same Mac on a lane of this link's own
    /// (the real link). A link without one (a mock, a preview) says no, and what would use a lane
    /// stays on the channels it has: the Workspaces list reads its pages on its bound channel.
    var hasInputLane: Bool { get }
    /// Whether the link has the open chat's own stream now (PROTOCOL.md "Lanes", `chat`).
    var hasChatLane: Bool { get }
    func ping() async throws -> UInt32
    /// Whether the link is alive within `timeout`: the round trip on the pong,
    /// nil when other frames from the Mac came first (the pong trails a busy
    /// queue: alive), a throw only when nothing came back at all.
    func probe(timeout: Duration) async throws -> UInt32?
    func close() async
    /// The path of a link that is already up when the dial returns (nil:
    /// unknown until its first `states` element). The controller then adopts
    /// it as connected at once instead of waiting a main-actor turn for the
    /// state stream (verify/perf-latency.md).
    var connectedPath: LinkPathKind? { get }
    /// Where a direct path's peer address is, as the Rust link names it
    /// (`cmux_mobile_link::dial::peer_scope`): `lan`, `tailnet` (a Tailscale or
    /// CGNAT address), `wan`, or empty on a relayed path, before a route, or
    /// when the link cannot say. The DEBUG hand-off receipt names it.
    var peerScope: String { get }
    /// How long ago the link last received any frame from the Mac (a pong,
    /// channel data, a control frame), measured where frames arrive, not where
    /// a channel's reader takes them; nil when the link cannot say. Any frame
    /// proves the link alive as a probe would, so the heartbeat probes only a
    /// link this long quiet.
    var receivedAgo: Duration? { get }
    /// How long ago the link last received a frame other than a ping or a
    /// pong; nil when the link cannot say. A link with no traffic for a beat
    /// is idle: with Align Keepalives on, the heartbeat probes it on the
    /// keepalive beat (``KeepaliveBeat``).
    var trafficAgo: Duration? { get }
    /// The Rust link's report now (path label, candidates, round trip, keystroke echo, throughput);
    /// nil when the link cannot say.
    var linkReading: LinkReading? { get }
    /// What the link measured since the last call, which takes it (``LinkProofSample``); nil when
    /// the link measures none of it. One caller: the link's controller, for its latency records.
    func takeLinkProof() -> LinkProofSample?
}

/// One reading of a link's report (`cmux_mobile_link::link_report::LinkReport`), as plain values.
public struct LinkReading: Equatable, Sendable {
    /// `webrtc`, `wireguard` or `tailnet`.
    public var transport: String
    /// The path label's stable name: `direct-lan`, `direct-internet`, `direct-tailnet`, `turn`,
    /// `turn-tls`, `https-relay` or `none`.
    public var path: String
    public var localCandidate: String?
    public var remoteCandidate: String?
    public var rttMillis: UInt32?
    public var rttP50Millis: UInt32?
    public var echoMillis: UInt32?
    public var echoP50Millis: UInt32?
    public var echoSamples: UInt64
    public var sendBytesPerSecond: UInt64
    public var receiveBytesPerSecond: UInt64
    /// What a transport change should move (``LinkProofReading``).
    public var proof: LinkProofReading

    public init(transport: String, path: String, localCandidate: String? = nil, remoteCandidate: String? = nil,
                rttMillis: UInt32? = nil, rttP50Millis: UInt32? = nil, echoMillis: UInt32? = nil,
                echoP50Millis: UInt32? = nil, echoSamples: UInt64 = 0, sendBytesPerSecond: UInt64 = 0,
                receiveBytesPerSecond: UInt64 = 0, proof: LinkProofReading = LinkProofReading()) {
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
}

/// What a transport change should move, as the Rust link measured it since the link came up
/// (`cmux_mobile_link::link_proof::ProofReading`): a timing is its latest sample, its median and how
/// many it has; everything is zero or nil until there is something to say.
public struct LinkProofReading: Equatable, Sendable {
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

    /// A frame out on the input lane to the Mac's reply on it.
    public var inputRoundTrip: Timing
    /// A ping on the main stream while it carries a transfer.
    public var busyRoundTrip: Timing
    /// A path change to the next pong on the main stream.
    public var afterPathChange: Timing
    /// The app's probes: begun, late enough to ask on the input lane too, answered there, unanswered.
    public var probes: UInt64
    public var probesLate: UInt64
    public var probesOnInputLane: UInt64
    public var probesFailed: UInt64
    /// The rate of uploads the link held back; nil when none was.
    public var heldUploadBytesPerSecond: UInt64?
    public var peakSendBytesPerSecond: UInt64
    public var peakReceiveBytesPerSecond: UInt64
    /// The tunnel's loss repair (times Auto turned it on, datagrams rebuilt); nil off the tunnel.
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
}

/// What a link measured since it was last asked (`cmux_mobile_link::link_proof::ProofWindow`), for
/// the app's latency records: counts and durations only, zero or empty when there is nothing to say.
public struct LinkProofSample: Equatable, Sendable {
    /// The main stream's round trips while it carried a transfer (ms), and the pings given up at 30 s.
    public var busyRoundTripMillis: [UInt32]
    public var busyGivenUp: UInt64
    /// After each path change, until the main stream answered (ms), and those given up at 60 s.
    public var afterPathChangeMillis: [UInt32]
    public var afterPathChangeGivenUp: UInt64
    /// The app's probes: begun, late enough to ask on the input lane too, answered there.
    public var probes: UInt64
    public var probesLate: UInt64
    public var probesOnInputLane: UInt64
    /// How long the main stream wrote with a backlog behind it, and the bytes it took then.
    public var heldMillis: UInt64
    public var heldBytes: UInt64
    /// The best single second each way (bytes).
    public var peakSendBytes: UInt64
    public var peakReceiveBytes: UInt64
    /// The tunnel's loss repair: times it turned on, datagrams rebuilt.
    public var repairTurnOns: UInt64
    public var repairRebuilt: UInt64
    /// The link closed since the last sample; then whether a transfer was in flight, and whether a
    /// probe had failed in the 5 s before.
    public var closed: Bool
    public var closedBusy: Bool
    public var closedAfterProbe: Bool

    public init(busyRoundTripMillis: [UInt32] = [], busyGivenUp: UInt64 = 0, afterPathChangeMillis: [UInt32] = [],
                afterPathChangeGivenUp: UInt64 = 0, probes: UInt64 = 0, probesLate: UInt64 = 0, probesOnInputLane: UInt64 = 0,
                heldMillis: UInt64 = 0, heldBytes: UInt64 = 0, peakSendBytes: UInt64 = 0, peakReceiveBytes: UInt64 = 0,
                repairTurnOns: UInt64 = 0, repairRebuilt: UInt64 = 0, closed: Bool = false, closedBusy: Bool = false,
                closedAfterProbe: Bool = false) {
        self.busyRoundTripMillis = busyRoundTripMillis
        self.busyGivenUp = busyGivenUp
        self.afterPathChangeMillis = afterPathChangeMillis
        self.afterPathChangeGivenUp = afterPathChangeGivenUp
        self.probes = probes
        self.probesLate = probesLate
        self.probesOnInputLane = probesOnInputLane
        self.heldMillis = heldMillis
        self.heldBytes = heldBytes
        self.peakSendBytes = peakSendBytes
        self.peakReceiveBytes = peakReceiveBytes
        self.repairTurnOns = repairTurnOns
        self.repairRebuilt = repairRebuilt
        self.closed = closed
        self.closedBusy = closedBusy
        self.closedAfterProbe = closedAfterProbe
    }
}

extension MacLink {
    public var linkReading: LinkReading? { nil }
    public func takeLinkProof() -> LinkProofSample? { nil }
    public var connectedPath: LinkPathKind? { nil }
    public var peerScope: String { "" }
    public var receivedAgo: Duration? { nil }
    public var hasInputLane: Bool { false }
    public var hasChatLane: Bool { false }
    public var trafficAgo: Duration? { nil }

    /// A link that only pings: the pong or nothing.
    public func probe(timeout: Duration) async throws -> UInt32? {
        try await ping()
    }

    public func openListChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
        try await openInputChannel(service: service, args: args)
    }

    public func openInputChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
        try await openChannel(service: service, args: args)
    }

    public func openChatsChannel(args: [String: String]) async throws -> any LinkChannel {
        try await openChannel(service: "acpmux", args: args)
    }

    public func openChatChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
        try await openChannel(service: service, args: args)
    }

    public func openBodyChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
        try await openChannel(service: service, args: args)
    }
}

/// Where a file's bytes travel (PROTOCOL.md "Lanes", `body`): an attachment on its way up and a
/// file preview on its way down. Their channels open on the lane for large bodies, the last in
/// the tunnel's order: behind keystrokes, the tab on screen, the Workspaces list and the other
/// chats, and never on the input lane or the tab on screen's. There is no switch: a link or a
/// Mac without the lane opens an ordinary channel on the main stream itself
/// (``MacLink/openBodyChannel(service:args:)``).
public enum BodyRouting {
    /// Opens `service`'s channel for a file's bytes on `link`.
    public static func open(on link: any MacLink, service: String, args: [String: String]) async throws -> any LinkChannel {
        try await link.openBodyChannel(service: service, args: args)
    }
}

/// A chats channel that gives the open chats an acpmux connection of their own
/// (``MacLink/openChatsChannel(args:)``). It reads which chats are open from the client's own
/// `_cmux/open_chats` as it passes.
public protocol OnScreenChats: AnyObject, Sendable {
    /// Once the connection for open chats is up (or will not be): the chats on the wrong
    /// connection, each named once (open but attached on the shared one, or closed and detached
    /// from the other). Each is attached again from its last record, which moves it. Asked
    /// after each `_cmux/open_chats`.
    func chatsToMove() async -> [String]
}

/// One multiplexed channel inside a link.
public protocol LinkChannel: AnyObject, Sendable {
    var id: UInt32 { get }
    func send(_ data: Data) async throws
    /// The next message, or nil once the channel is closed.
    func receive() async throws -> Data?
    func close(code: String, reason: String) async
    /// Why the Mac closed the channel, once `receive()` returned nil (nil: unknown).
    var closedBy: LinkError? { get }
}

public extension LinkChannel {
    var closedBy: LinkError? { nil }
}

public struct LinkError: Error, Equatable, Sendable {
    public var code: String
    public var message: String

    /// The code for the cmux service refusing the access token (a 401), as the
    /// Rust link sends it (`cmux_mobile_link_ffi::UNAUTHORIZED`).
    public static let unauthorized = "unauthorized"
    /// The code for a dial that found no way to the Mac, each way's failure
    /// known (`cmux_mobile_link_ffi::NETWORK_BLOCKED`); the message is the
    /// record as JSON (``NetworkBlock``).
    public static let networkBlocked = "network_blocked"
    /// Tailscale only: this iPhone has no tailnet address (the Tailscale app is off).
    public static let tailscaleOffPhone = "tailscale_off_phone"
    /// Tailscale only: the Mac has no tailnet address.
    public static let tailscaleOffMac = "tailscale_off_mac"
    /// Tailscale only: the Mac's tailnet addresses did not answer.
    public static let tailscaleUnreachable = "tailscale_unreachable"
    /// Tailscale only: the Mac never answered the dial (an older cmux, or it slept).
    public static let tailscaleNoAnswer = "tailscale_no_answer"
    /// Tailscale only: the cmux service does not relay the dial yet.
    public static let tailscaleUnsupported = "tailscale_unsupported"

    /// Whether this failure means Tailscale itself is not usable for this dial (the
    /// built-in transport may still reach the Mac): what the fallback switch acts on.
    public var isTailscaleUnavailable: Bool {
        [Self.tailscaleOffPhone, Self.tailscaleOffMac, Self.tailscaleNoAnswer, Self.tailscaleUnsupported,
         Self.tailscaleUnreachable].contains(code)
    }

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    /// Compatibility failures from the Mac's TrustBroker/legacy dialect path
    /// need a build requirement instead of an internal error name.
    public var isPairingCompatibilityFailure: Bool {
        let normalizedCode = code.lowercased()
        let normalizedMessage = message.lowercased()
        let compatibilityMarkers = [
            "trustbroker", "trust_broker", "trust-broker", "trust broker",
            "legacy-dialect", "legacy_dialect", "legacy dialect",
            "compatibility-start", "compatibility_start", "unsupported build",
            "unsupported_build", "unsupported-pairing", "unsupported_pairing",
            "pairing-unavailable", "pairing_unavailable", "build-required", "build_required",
        ]
        return compatibilityMarkers.contains { normalizedCode.contains($0) || normalizedMessage.contains($0) }
    }

    /// Plan restrictions are recognized only from an explicit plan/entitlement
    /// signal. The pairing URL never infers a plan from account state.
    public var isPairingPlanFailure: Bool {
        let normalizedCode = code.lowercased()
        let normalizedMessage = message.lowercased()
        let explicitCodes = [
            "plan_required", "plan-required", "pairing_plan_required",
            "unsupported_plan", "unsupported-plan", "plan_restricted", "plan-restricted",
            "pairing_plan_restricted", "founders_required", "pro_required",
            "subscription_required", "entitlement_required",
        ]
        if explicitCodes.contains(where: { normalizedCode.contains($0) }) { return true }
        guard normalizedMessage.contains("plan") else { return false }
        return ["required", "unavailable", "not included", "upgrade", "founders", "pro"]
            .contains { normalizedMessage.contains($0) }
    }

    /// User-facing copy for an explicitly reported pairing availability gate.
    public var pairingAvailabilitySentence: String? {
        if isPairingPlanFailure {
            return "iOS pairing requires a supported cmux plan. Check your plan and try again."
        }
        if isPairingCompatibilityFailure {
            return "This Mac needs a supported cmux build to pair. Update cmux on your Mac and try again."
        }
        return nil
    }
}

/// What a person reads for a link error: never the code or the type.
extension LinkError: LocalizedError {
    /// The codes with fixed copy: a fragment for status lines ("WebRTC failed: …")
    /// and a sentence for alerts and failure states.
    private var known: (reason: String, sentence: String)? {
        switch code {
        case _ where isPairingPlanFailure:
            return (reason: "iOS pairing needs a supported cmux plan",
                    sentence: pairingAvailabilitySentence ?? "iOS pairing requires a supported cmux plan. Check your plan and try again.")
        case _ where isPairingCompatibilityFailure:
            return (reason: "the Mac needs a supported cmux build",
                    sentence: pairingAvailabilitySentence ?? "This Mac needs a supported cmux build to pair. Update cmux on your Mac and try again.")
        case _ where isTimeout:
            return (reason: LinkError.timeoutReason, sentence: LinkError.timeoutSentence)
        case "not_admitted":
            return (reason: "the Mac refused this phone",
                    sentence: "Your Mac didn't allow this iPhone. Allow it on your Mac, then try again.")
        case "offline":
            return (reason: "the Mac is offline", sentence: "Your Mac isn't connected. Open cmux on your Mac, then try again.")
        case LinkError.unauthorized:
            return (reason: "the cmux service refused the request", sentence: "Your session expired. Sign in again.")
        case LinkError.networkBlocked:
            let block = NetworkBlock(json: message)
            return (reason: block.reason, sentence: block.sentence)
        case LinkError.tailscaleOffPhone:
            return (reason: "Tailscale is off on this iPhone",
                    sentence: "Tailscale isn't connected on this iPhone. Open the Tailscale app and connect, or turn off Tailscale Only in Settings → Transport.")
        case LinkError.tailscaleOffMac:
            return (reason: "Tailscale is off on the Mac",
                    sentence: "Tailscale isn't running on your Mac. Connect Tailscale on the Mac, or turn off Tailscale Only in Settings → Transport.")
        case LinkError.tailscaleUnreachable:
            return (reason: "the Mac isn't reachable on your tailnet",
                    sentence: "Your Mac isn't reachable on your tailnet. Make sure both devices are on the same tailnet and the Mac is awake.")
        case LinkError.tailscaleNoAnswer:
            return (reason: "the Mac's cmux can't take Tailscale Only yet",
                    sentence: "Your Mac can't take a Tailscale Only connection yet. Update cmux on your Mac and make sure it's awake.")
        case LinkError.tailscaleUnsupported:
            return (reason: "Tailscale Only isn't available yet",
                    sentence: "The cmux service doesn't support Tailscale Only yet. Turn it off in Settings → Transport for now.")
        default:
            return nil
        }
    }

    /// A request or write that ran out of time (the link's, the daemon's or acpmux's deadline).
    /// Its raw message is a diagnostic; a person reads only the fixed, calm copy below, which
    /// says what to do (Leo 2026-11-21: no "didn't answer in time").
    public var isTimeout: Bool { ["timeout", "reply_timeout", "write_timeout"].contains(code) }
    /// A status line's fragment for a timeout: the connection is being re-established. Said on
    /// its own it is ``reconnectingLine(macName:)``.
    public static let timeoutReason = "reconnecting to the Mac"
    /// A failure state's sentence for a timeout that outlasted the quiet retries.
    public static let timeoutSentence = "Can't reach your Mac right now. Make sure it's awake and cmux is open, then try again."

    /// The Mac's or the link's own message, when it reads as a sentence for a person (never
    /// for a timeout: that message is a diagnostic).
    private var proseMessage: String? {
        guard !isTimeout else { return nil }
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count <= 240, text.contains(" "), let first = text.unicodeScalars.first,
              CharacterSet.uppercaseLetters.contains(first) else { return nil }
        let markers = ["{", "}", "<", ">", "_", "://", "Error(", "(code:", "couldn’t be completed", "couldn't be completed"]
        return markers.contains(where: { text.contains($0) }) ? nil : text
    }

    /// A short, display-safe fragment for a status line (lower case, no period). It follows the
    /// line's own words ("WebRTC failed: …", "Workspaces: …"); said on its own, use ``displayLine(macName:)``.
    public var displayReason: String {
        if let known { return known.reason }
        return proseMessage.map { String($0.prefix(80)) } ?? "the connection to the Mac failed"
    }

    /// The same table said on its own: the chat's top notice, a send that came back, a toast or an
    /// alert. Sentence case, naming the Mac when the caller knows it, else "your Mac". The
    /// fragment read as a slip there (Aziz, 2026-12-05, on "reconnecting to the Mac" under a chat's
    /// title: "reconnecting to mac should start with capital R").
    public func displayLine(macName: String? = nil) -> String {
        let mac = Self.named(macName)
        if isTimeout { return Self.reconnectingLine(macName: mac) }
        switch code {
        case "not_admitted":
            return mac.map { String(localized: "mobile.link.line.notAdmitted.mac", defaultValue: "\($0) refused this iPhone", bundle: .module) }
                ?? String(localized: "mobile.link.line.notAdmitted", defaultValue: "Your Mac refused this iPhone", bundle: .module)
        case "offline":
            return mac.map { String(localized: "mobile.link.line.offline.mac", defaultValue: "\($0) is offline", bundle: .module) }
                ?? String(localized: "mobile.link.line.offline", defaultValue: "Your Mac is offline", bundle: .module)
        case LinkError.unauthorized:
            return String(localized: "mobile.link.line.unauthorized", defaultValue: "The cmux service refused the request", bundle: .module)
        case LinkError.networkBlocked:
            return NetworkBlock(json: message).statusLine
        case LinkError.tailscaleOffPhone:
            return String(localized: "mobile.link.line.tailscaleOffPhone", defaultValue: "Tailscale is off on this iPhone", bundle: .module)
        case LinkError.tailscaleOffMac:
            return mac.map { String(localized: "mobile.link.line.tailscaleOffMac.mac", defaultValue: "Tailscale is off on \($0)", bundle: .module) }
                ?? String(localized: "mobile.link.line.tailscaleOffMac", defaultValue: "Tailscale is off on your Mac", bundle: .module)
        case LinkError.tailscaleUnreachable:
            return mac.map { String(localized: "mobile.link.line.tailscaleUnreachable.mac", defaultValue: "\($0) isn't reachable on your tailnet", bundle: .module) }
                ?? String(localized: "mobile.link.line.tailscaleUnreachable", defaultValue: "Your Mac isn't reachable on your tailnet", bundle: .module)
        case LinkError.tailscaleNoAnswer:
            return mac.map { String(localized: "mobile.link.line.tailscaleNoAnswer.mac", defaultValue: "\($0) can't take Tailscale Only yet", bundle: .module) }
                ?? String(localized: "mobile.link.line.tailscaleNoAnswer", defaultValue: "Your Mac can't take Tailscale Only yet", bundle: .module)
        case LinkError.tailscaleUnsupported:
            return String(localized: "mobile.link.line.tailscaleUnsupported", defaultValue: "Tailscale Only isn't available yet", bundle: .module)
        default:
            return proseMessage.map { String($0.prefix(80)) } ?? Self.failedLine(macName: mac)
        }
    }

    /// A timeout said on its own, and every other "the link is coming back" line: "Reconnecting to
    /// Studio Mac…", or "Reconnecting to your Mac…" when the Mac's name isn't known.
    public static func reconnectingLine(macName: String? = nil) -> String {
        named(macName).map { String(localized: "mobile.link.line.reconnecting.mac", defaultValue: "Reconnecting to \($0)…", bundle: .module) }
            ?? String(localized: "mobile.link.line.reconnecting", defaultValue: "Reconnecting to your Mac…", bundle: .module)
    }

    /// A link failure with no words of its own, said on its own.
    public static func failedLine(macName: String? = nil) -> String {
        named(macName).map { String(localized: "mobile.link.line.failed.mac", defaultValue: "Couldn't connect to \($0)", bundle: .module) }
            ?? String(localized: "mobile.link.line.failed", defaultValue: "Couldn't connect to your Mac", bundle: .module)
    }

    /// The Mac's name to say, or nil for "your Mac" (none, or only spaces).
    private static func named(_ macName: String?) -> String? {
        guard let name = macName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        return name
    }

    /// A sentence: the Mac's own message when it is prose, else the code's copy.
    public var errorDescription: String? {
        if code == LinkError.unauthorized { return known?.sentence }
        return proseMessage ?? known?.sentence ?? "Something went wrong talking to your Mac. Try again."
    }
}

/// Why a WireGuard dial found no way to the Mac (PROTOCOL.md "When no path
/// works"): what plain UDP, TURN and cmux's relay each did, from the record
/// the Rust link returns (`network_blocked`). The person reads one line
/// they can act on: another network, an update on the Mac, or what IT must
/// allow, with the hosts named.
public struct NetworkBlock: Equatable, Sendable, Decodable {
    public var udp: String?
    public var turn: String?
    public var turnHost: String?
    public var relay: String?
    public var relayHost: String?
    public var relayStatus: Int?
    public var relayDetail: String?

    public init(udp: String? = nil, turn: String? = nil, turnHost: String? = nil, relay: String? = nil,
                relayHost: String? = nil, relayStatus: Int? = nil, relayDetail: String? = nil) {
        self.udp = udp
        self.turn = turn
        self.turnHost = turnHost
        self.relay = relay
        self.relayHost = relayHost
        self.relayStatus = relayStatus
        self.relayDetail = relayDetail
    }

    /// The record in `json`; an unreadable one reads as "everything blocked".
    public init(json: String) {
        self = (try? JSONDecoder().decode(NetworkBlock.self, from: Data(json.utf8))) ?? NetworkBlock()
    }

    /// What blocks the link, which decides what the person can do.
    public enum Cause: Equatable, Sendable {
        /// The Mac's cmux has no relay: update it.
        case macNeedsUpdate
        /// A proxy re-signs TLS (inspection): IT must exempt cmux's hosts.
        case tlsInspection
        /// The relay is turned off for now: another network.
        case relayPaused
        /// Something on the network refused the relay's request (an HTTP status).
        case refused(status: Int?)
        /// Nothing answered at all: another network, or IT allows the hosts.
        case blocked
    }

    public var cause: Cause {
        switch relay {
        case "peer_cannot": .macNeedsUpdate
        case "tls_rejected": .tlsInspection
        case "off": .relayPaused
        case "refused": .refused(status: relayStatus)
        default: .blocked
        }
    }

    private var hosts: String {
        let names = [relayHost ?? "mobile-api.cmux.dev", turnHost ?? "turn.cloudflare.com"]
        return names.joined(separator: " and ")
    }

    /// A status-line fragment (lower case, no period).
    public var reason: String {
        switch cause {
        case .macNeedsUpdate: "this network needs a newer cmux on your Mac"
        case .tlsInspection: "this network's proxy blocks cmux"
        case .relayPaused, .refused, .blocked: "this network blocks cmux"
        }
    }

    /// The section header's line: what blocks it and the one thing to do.
    public var statusLine: String {
        switch cause {
        case .macNeedsUpdate: "Update cmux on your Mac to connect on this network"
        case .tlsInspection: "This network's proxy blocks cmux · Ask IT to allow it"
        case .relayPaused, .refused, .blocked: "This network blocks cmux · Try another network"
        }
    }

    /// The full sentence for alerts and the connection details, with the hosts.
    public var sentence: String {
        switch cause {
        case .macNeedsUpdate:
            "This network blocks direct and TURN connections to your Mac. Update cmux on your Mac so it can use the cmux relay, or try another network."
        case .tlsInspection:
            "A proxy on this network intercepts cmux's secure connections. Ask your IT team to exempt \(hosts) from TLS inspection, or try another network."
        case .relayPaused:
            "This network blocks direct and TURN connections, and the cmux relay is paused right now. Try another network, such as cellular."
        case .refused(let status):
            "This network refused the cmux relay\(status.map { " (HTTP \($0))" } ?? ""). Ask your IT team to allow \(relayHost ?? "mobile-api.cmux.dev") on port 443, or try another network."
        case .blocked:
            "This network blocks every way cmux reaches your Mac: UDP, \(turnHost ?? "turn.cloudflare.com") and \(relayHost ?? "mobile-api.cmux.dev"). Try another network, or ask your IT team to allow them (cmux.com/docs/nightly/next/network-requirements)."
        }
    }
}

/// Everything needed to dial a Mac.
public struct LinkEndpoint: Sendable, Hashable {
    public var baseURL: URL
    public var teamID: String
    public var deviceID: String
    public var macDeviceID: String
    /// Debug "simulate distant network": no direct path. WebRTC and
    /// WireGuard use only TURN (path `turn`, or `turnTLS` when WireGuard's
    /// allocation had to use TLS).
    public var relayOnly: Bool
    /// Debug "simulate a network that blocks UDP": WireGuard rides TURN over
    /// TLS (path `turnTLS`). WebRTC ignores it.
    public var blockUDP: Bool
    /// Debug "Relay via cmux (HTTPS) only": WireGuard rides cmux's WebSocket
    /// relay alone (path `httpsRelay`). WebRTC ignores it.
    public var forceRelay: Bool = false
    /// Debug "simulate a network whose only way out is its proxy": WireGuard
    /// rides TURN over TLS through the system's proxy, or fails saying there
    /// is none. WebRTC ignores it.
    public var proxyOnly: Bool
    /// Debug "simulate a firewall that drops WireGuard": WireGuard falls
    /// through to TURN over TLS (path `turnTLS`). WebRTC ignores it.
    public var dropWireGuard: Bool
    /// Debug baseline: do not offer the media lane, so browser video rides
    /// its reliable channel even over WebRTC (verify/browser-video-track.md).
    public var browserVideoOnChannel: Bool

    public init(baseURL: URL, teamID: String, deviceID: String, macDeviceID: String, relayOnly: Bool = false,
                blockUDP: Bool = false, proxyOnly: Bool = false, dropWireGuard: Bool = false,
                browserVideoOnChannel: Bool = false) {
        self.baseURL = baseURL
        self.teamID = teamID
        self.deviceID = deviceID
        self.macDeviceID = macDeviceID
        self.relayOnly = relayOnly
        self.blockUDP = blockUDP
        self.proxyOnly = proxyOnly
        self.dropWireGuard = dropWireGuard
        self.browserVideoOnChannel = browserVideoOnChannel
    }
}

/// Dials a link with a fresh access token for the chosen transport.
public protocol MacLinkDialer: Sendable {
    func dial(_ endpoint: LinkEndpoint, transport: TransportKind, accessToken: String) async throws -> any MacLink
    /// Warms what the next dial in this team needs (signaling socket, ICE
    /// servers) before any Mac is asked for. Returns the steps as
    /// `name=ms` pairs for the timing log.
    func prewarm(baseURL: URL, teamID: String, deviceID: String, accessToken: String) async -> [(String, Double)]
    /// Forgets warm sockets and cached servers (sign-out).
    func resetWarmState() async
    /// The phone's network changed or came back: live links move onto it
    /// without a redial (WireGuard roams; the signaling socket is checked
    /// and replaced when dead). Returns the steps as `name=ms` pairs.
    func networkChanged(baseURL: URL, teamID: String, deviceID: String, accessToken: String) async -> [(String, Double)]
}

extension MacLinkDialer {
    public func prewarm(baseURL: URL, teamID: String, deviceID: String, accessToken: String) async -> [(String, Double)] { [] }
    public func resetWarmState() async {}
    public func networkChanged(baseURL: URL, teamID: String, deviceID: String, accessToken: String) async -> [(String, Double)] { [] }
}

/// A link that can measure a simulated network change (DEBUG builds).
public protocol NetworkChangeProbing: MacLink {
    /// Pings for 1 s, takes the network away (and roams at once when
    /// `roam`), keeps pinging for `windowMillis`; returns JSON with the
    /// longest wait for a pong (`stall_ms`) and the roam steps.
    func networkChangeProbe(roam: Bool, windowMillis: UInt32) async -> String
}

/// A dialed link that can say how its dial went (`name`, ms since the dial began).
public protocol TimedMacLink: MacLink {
    var timings: [(String, Double)] { get }
}
