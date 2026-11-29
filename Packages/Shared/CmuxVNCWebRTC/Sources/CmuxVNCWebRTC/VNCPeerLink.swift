import CoreGraphics
import CoreVideo
import Foundation

/// One peer connection with one ordered, reliable data channel (`rfb`) that
/// carries the RFB byte stream. The viewer offers and opens the channel; the
/// host answers. Every callback lands on libwebrtc's threads; events are
/// surfaced through `events`.
///
/// libwebrtc itself lives in CmuxScreenEngine (``ScreenEngine``): the macOS
/// app loads it on first use instead of at launch (CMUX-631). This type
/// forwards to the engine's peer and turns its events and errors back into
/// this module's types.
// crash-allow: `peer` is a `let` engine object (thread-safe, libwebrtc's); the sink is a continuation.
final class VNCPeerLink: @unchecked Sendable {
    enum Event: Sendable {
        /// A local ICE candidate to send to the other side.
        case candidate(SignalMessage)
        case open
        case message(Data)
        /// One message on the `focus` channel (follow mode's focus signals, FocusSignals.swift).
        case focus(Data)
        case closed
        /// The ICE pair in use: each side's candidate type (host, srflx, prflx, relay).
        case path(local: String, remote: String)
        /// Viewer: the host's screen track arrived.
        case video(VideoTrackBox)
    }

    /// Largest data channel message (SCTP fragments larger ones less well).
    static let chunk = 16 * 1024
    /// Sends wait while the channel buffers more than this.
    static let highWater: UInt64 = 2 << 20
    /// The ordered, reliable channel the viewer opens for follow mode's focus signals (host → viewer).
    static let focusLabel = "focus"
    /// The viewer's channels that are never the primary one, whatever order they open in.
    static let extraLabels: Set<String> = ["pointer", focusLabel]

    let events: AsyncStream<Event>
    private let peer: any ScreenEnginePeer

    /// The connection stalled (ICE `disconnected`) or recovered. Any thread.
    var onStall: (@Sendable (Bool) -> Void)? {
        get { nil }
        set { peer.setStallHandler(newValue) }
    }
    /// A STUN or TURN server could not give a candidate (WebRTC's
    /// `icecandidateerror`): a TURN 401 is refused credentials, 701 an
    /// unreachable server. Any thread.
    var onCandidateError: (@Sendable (ICECandidateError) -> Void)? {
        get { nil }
        set {
            guard let newValue else { return peer.setCandidateErrorHandler(nil) }
            peer.setCandidateErrorHandler { code, url, text in newValue(ICECandidateError(code: code, url: url, text: text)) }
        }
    }

    /// `relayOnly` forces the TURN relay (measurements).
    /// `preferStreamRelays` (byte streams only) drops UDP TURN; video lets ICE choose.
    init(iceServers: [ICEServerConfig], relayOnly: Bool = false, preferStreamRelays: Bool = true) throws {
        let engine = try ScreenEngine.require()
        let (events, sink) = AsyncStream.makeStream(of: Event.self)
        self.events = events
        let servers = preferStreamRelays ? VNCPeerLink.preferringStreamRelays(iceServers) : iceServers
        do {
            peer = try engine.makePeer(iceServers: try JSONEncoder().encode(servers), relayOnly: relayOnly) { kind, a, b, number, data, object in
                switch kind {
                case ScreenEnginePeerEvent.candidate:
                    sink.yield(.candidate(SignalMessage(type: "candidate", candidate: a, sdpMid: b, sdpMLineIndex: number)))
                case ScreenEnginePeerEvent.open: sink.yield(.open)
                case ScreenEnginePeerEvent.message: sink.yield(.message(data ?? Data()))
                case ScreenEnginePeerEvent.focus: sink.yield(.focus(data ?? Data()))
                case ScreenEnginePeerEvent.closed:
                    sink.yield(.closed)
                    sink.finish()
                case ScreenEnginePeerEvent.path: sink.yield(.path(local: a ?? "unknown", remote: b ?? "unknown"))
                case ScreenEnginePeerEvent.video: if let object { sink.yield(.video(VideoTrackBox(handle: object))) }
                default: break
                }
            }
        } catch { throw Self.mapped(error) }
    }

    /// Drops UDP TURN when a TCP or TLS relay is offered. Measured on
    /// cmux-vnc-signal's Cloudflare TURN (two peers forced through the relay,
    /// 20 MB): UDP 1.8 MB/s or no path, TCP 3.1 MB/s, TLS 5.4-5.9 MB/s; relay
    /// loss on UDP collapses the data channel's SCTP congestion window.
    /// Direct paths (host and STUN candidates) are unaffected.
    static func preferringStreamRelays(_ servers: [ICEServerConfig]) -> [ICEServerConfig] {
        let hasStreamRelay = servers.contains { $0.urls.contains { $0.hasPrefix("turns:") || ($0.hasPrefix("turn:") && $0.contains("transport=tcp")) } }
        guard hasStreamRelay else { return servers }
        return servers.compactMap { server in
            var copy = server
            copy.urls = server.urls.filter { !($0.hasPrefix("turn:") && !$0.contains("transport=tcp")) }
            return copy.urls.isEmpty ? nil : copy
        }
    }

    /// The engine's NSError as this module's error.
    static func mapped(_ error: any Error) -> any Error {
        let ns = error as NSError
        guard ns.domain == ScreenEngineErrorCode.domain else { return error }
        return ns.code == ScreenEngineErrorCode.closed ? VNCWebRTCError.closed : VNCWebRTCError.peer(ns.localizedDescription)
    }

    private func mapping<T>(_ body: () async throws -> T) async throws -> T {
        do { return try await body() } catch { throw Self.mapped(error) }
    }

    // MARK: Negotiation

    /// Viewer: opens the data channel (`rfb` bytes, or `input` for a screen
    /// stream that also receives the host's video) and returns the offer SDP.
    /// `focusLabel` also opens an ordered, reliable channel for the host's focus signals.
    func offer(label: String = "rfb", receiveVideo: Bool = false, unorderedLabel: String? = nil,
               focusLabel: String? = nil) async throws -> String {
        try await mapping { try await peer.offer(label: label, receiveVideo: receiveVideo, unorderedLabel: unorderedLabel, focusLabel: focusLabel) }
    }

    /// Host: answers a viewer's offer; `video` (a screen source) is sent on
    /// the viewer's receive-only video transceiver, with `encoding`'s sender
    /// parameters when there is one (Auto's for a display of unknown size).
    func answer(offer sdp: String, video: ScreenVideoSource? = nil, encoding: ScreenQuality.Settings? = nil) async throws -> String {
        let encoded = encoding.flatMap { try? JSONEncoder().encode($0.engineEncoding) }
        return try await mapping { try await peer.answer(offer: sdp, video: video?.engine, encoding: encoded) }
    }

    /// Host: the screen sender's encoding (``ScreenQuality/encoding(sourceWidth:sourceHeight:hostMaximum:viewerMaximum:rules:)``).
    /// These are WebRTC's own sender parameters; its congestion control keeps running.
    func applyVideo(_ settings: ScreenQuality.Settings) {
        guard let encoded = try? JSONEncoder().encode(settings.engineEncoding) else { return }
        peer.applyVideo(encoded)
    }

    /// Viewer: applies the host's answer.
    func accept(answer sdp: String) async throws {
        try await mapping { try await peer.accept(answer: sdp) }
    }

    /// A remote candidate; held until the remote description is set.
    func add(candidate message: SignalMessage) async {
        guard let sdp = message.candidate else { return }
        await peer.addCandidate(sdp: sdp, sdpMid: message.sdpMid, sdpMLineIndex: message.sdpMLineIndex ?? 0)
    }

    // MARK: Data

    /// Sends `data` in order, waiting while the channel's buffer is full.
    func send(_ data: Data) async throws {
        try await mapping { try await peer.send(data) }
    }

    /// A snapshot of the transport: the selected pair's RTT, the estimated
    /// send bandwidth, bytes each way, and the data channel's send backlog.
    struct Metrics: Sendable {
        var rttMs: Double?
        var availableOutgoingKbps: Double?
        var bytesSent: Double = 0
        var bytesReceived: Double = 0
        var backlogBytes: UInt64 = 0
    }

    func metrics() async -> Metrics {
        let m = (try? JSONDecoder().decode(ScreenEngineMetrics.self, from: await peer.metrics())) ?? ScreenEngineMetrics()
        return Metrics(rttMs: m.rttMs, availableOutgoingKbps: m.availableOutgoingKbps, bytesSent: m.bytesSent,
                       bytesReceived: m.bytesReceived, backlogBytes: m.backlogBytes)
    }

    func close() { peer.close() }

    /// One text message on the ordered channel, waiting first while its
    /// buffer is full (a long run of messages, such as a pasted image's
    /// chunks, never overflows it).
    func sendTextPaced(_ text: String) async throws {
        try await mapping { try await peer.sendTextPaced(text) }
    }

    /// Text messages on the data channel (screen stream control and input).
    func sendText(_ text: String, on label: String? = nil) -> Bool { peer.sendText(text, on: label) }

    /// A text message on the `label` channel only, never the primary one
    /// (an older viewer that did not open it gets nothing); false when it is not open.
    func sendText(_ text: String, onlyOn label: String) -> Bool { peer.sendText(text, onlyOn: label) }

    /// Whether the other side opened the `label` channel and it is open.
    func hasOpenChannel(_ label: String) -> Bool { peer.hasOpenChannel(label) }

    /// `typ host|srflx|prflx|relay` from a candidate line.
    static func type(of sdp: String) -> String {
        let parts = sdp.split(separator: " ")
        guard let index = parts.firstIndex(of: "typ"), index + 1 < parts.count else { return "unknown" }
        return String(parts[index + 1])
    }

    /// Receive codec names, in the factory's order (diagnostics); empty without the engine.
    static func receiveCodecNames() -> [String] { (try? ScreenEngine.require())?.receiveCodecNames() ?? [] }

    /// Inbound video numbers for the viewer's overlay.
    func videoStats() async -> ScreenStreamViewer.VideoStats {
        let e = (try? JSONDecoder().decode(ScreenEngineVideoStats.self, from: await peer.videoStats())) ?? ScreenEngineVideoStats()
        var stats = ScreenStreamViewer.VideoStats()
        stats.fps = e.fps
        stats.rttMs = e.rttMs
        stats.jitterBufferMs = e.jitterBufferMs
        stats.codec = e.codec
        stats.decoder = e.decoder
        stats.bytesReceived = e.bytesReceived
        stats.framesDecoded = e.framesDecoded
        stats.framesReceived = e.framesReceived
        stats.framesDropped = e.framesDropped
        stats.totalDecodeTime = e.totalDecodeTime
        stats.freezeCount = e.freezeCount
        stats.packetsLost = e.packetsLost
        stats.qpSum = e.qpSum
        stats.transportBytesReceived = e.transportBytesReceived
        return stats
    }

    /// The keyframes the viewer asked for so far (outbound video's PLI and
    /// FIR counts); nil before video is sent.
    func keyframeRequests() async -> Int? {
        let count = await peer.keyframeRequests()
        return count < 0 ? nil : count
    }

    /// Outbound video, one line (host diagnostics).
    func outboundVideoSummary() async -> String { await peer.outboundVideoSummary() }
}

/// The host's screen as a WebRTC video source. Frames are pushed by
/// `ScreenStreamHost`; libwebrtc encodes (hardware H.264), paces and adapts.
// crash-allow: one `let` engine source; libwebrtc's video source and capturer are thread-safe.
public final class ScreenVideoSource: @unchecked Sendable {
    /// Nil only without the engine, which a host's peer link already required.
    let engine: (any ScreenEngineVideoSource)?

    init() { engine = (try? ScreenEngine.require())?.makeScreenSource() }

    /// Sends `crop` of `pixelBuffer` (32BGRA or NV12) as the next frame.
    func push(_ pixelBuffer: CVPixelBuffer, crop: CGRect, timestampNs: Int64) {
        engine?.push(pixelBuffer, crop: crop, timestampNs: timestampNs)
    }
}

/// A received video track: an opaque libwebrtc `RTCVideoTrack` (CmuxScreenEngine's
/// `ScreenVideoView.attach(_:)` takes `handle`). libwebrtc objects are thread-safe.
// crash-allow: one `let` libwebrtc track; libwebrtc objects are thread-safe.
public struct VideoTrackBox: @unchecked Sendable {
    public let handle: AnyObject
    public init(handle: AnyObject) { self.handle = handle }
}

extension ScreenQuality.Settings {
    /// The engine's form of these sender parameters.
    var engineEncoding: ScreenEngineEncoding {
        ScreenEngineEncoding(degradation: degradation.rawValue, maxBitrate: maxBitrate, minBitrate: minBitrate,
                             maxFramerate: maxFramerate, scaleDown: scaleDown)
    }
}
