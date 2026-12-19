#if canImport(CmuxMobileLinkFFI)
import CmuxMobileLinkFFI
import CmuxTelemetryUplink
import Foundation

/// Dials Macs through the Rust cmux-mobile-link core (WebRTC or WireGuard).
public struct FFIMacLinkDialer: MacLinkDialer {
    /// A dev build's `X-Cmux-Build-Space` value (`dev:<slug>`), nil to send none, or the refusal of a
    /// misconfigured dev build (`CMUXBuildSpaceError`), which dials nothing. The Rust core puts the
    /// value on every cmux-mobile-api request and the signaling upgrade it makes.
    let buildSpace: Result<String?, any Error>

    public init(buildSpace: Result<String?, any Error>) {
        self.buildSpace = buildSpace
    }

    /// The build space is process state in the Rust core, set before each call that reaches the
    /// service, like the keepalive setting. Throws, setting nothing, for a misconfigured dev build.
    private func applyBuildSpaceToCore() throws {
        setBuildSpace(value: try buildSpace.get())
    }

    /// Settings → Transport → Ultra mode (`CmuxMobilePreferences.Key.ultra`, the same
    /// `UserDefaults` key; this module does not link CmuxMobileDesign): "off", "auto" or
    /// "always". Rust reads anything else as Auto, and caps Auto on cellular (`set_cellular_path`).
    static func ultra(_ defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: "cmuxMobile.settings.ultra") ?? "auto"
    }

    public func dial(_ endpoint: LinkEndpoint, transport: TransportKind, accessToken: String) async throws -> any MacLink {
        // The session timeline's words for this phone and Mac (hashed ids), on every event of this link.
        let tags = LinkTimelineTags(endpoint: endpoint, transport: transport)
        SessionTimeline.shared.setContext(["peer": .hash(endpoint.deviceID)])
        let observer = StateObserver(tags: tags)
        let began = ContinuousClock.now
        SessionTimeline.shared.emit(.dial, "start", codes: tags.codes)
        // Settings → Transport → Align Keepalives, read at each dial like Ultra mode.
        KeepaliveBeat.applySettingToCore()
        try applyBuildSpaceToCore()
        #if DEBUG
        // `CMUX_MOBILE_DEV_TAILSCALE=off`: act as an iPhone whose Tailscale app is off (the rig's
        // and the screenshots' "Tailscale not running"), whatever its interfaces say.
        if transport == .tailnet, ProcessInfo.processInfo.environment["CMUX_MOBILE_DEV_TAILSCALE"] == "off" {
            if TailscaleOnly.fallsBack() {
                return try await dial(endpoint, transport: .wireGuard, accessToken: accessToken)
            }
            throw LinkError(code: LinkError.tailscaleOffPhone, message: "Tailscale is off (CMUX_MOBILE_DEV_TAILSCALE=off)")
        }
        #endif
        // A Swift task's cancellation does not reach a Rust future: the caller dropping this dial
        // (another dial landed first, the link kept beside it answered) trips `cancel`, and the
        // Rust dial ends and tells the Mac, so no link comes up for it. Before this the Mac
        // brought the link up and the phone closed it when it landed.
        let cancel = DialCancel()
        do {
            let handle = try await withTaskCancellationHandler {
                try await connectCancellable(
                    baseUrl: endpoint.baseURL.absoluteString,
                    token: accessToken,
                    teamId: endpoint.teamID,
                    deviceId: endpoint.deviceID,
                    macDeviceId: endpoint.macDeviceID,
                    transport: transport.ffi,
                    options: ConnectOptions(relayOnly: endpoint.relayOnly, blockUdp: endpoint.blockUDP,
                                            proxyOnly: endpoint.proxyOnly, dropWireguard: endpoint.dropWireGuard,
                                            forceRelay: endpoint.forceRelay,
                                            noVideoLane: endpoint.browserVideoOnChannel,
                                            ultra: Self.ultra()),
                    observer: observer,
                    cancel: cancel
                )
            } onCancel: {
                cancel.cancel()
            }
            var codes = tags.codes
            codes["path"] = .id(handle.path().kind.rawValue)
            SessionTimeline.shared.emit(.dial, "ok", codes: codes, numbers: ["ms": (ContinuousClock.now - began).timelineMs])
            return FFIMacLink(handle: handle, transport: transport, observer: observer, tags: tags)
        } catch let error as CmuxMobileError {
            var codes = tags.codes
            if case .Refused(let code, _) = error, code == "cancelled" {
                // Given up, not failed: its own word in the timeline, and a cancellation to the
                // caller, which counts it as neither a failure nor a retry.
                SessionTimeline.shared.emit(.dial, "cancelled", codes: codes, numbers: ["ms": (ContinuousClock.now - began).timelineMs])
                throw CancellationError()
            }
            codes["error_code"] = .id(error.linkError.code)
            SessionTimeline.shared.emit(.dial, "failed", codes: codes, numbers: ["ms": (ContinuousClock.now - began).timelineMs])
            if transport == .tailnet, let tailnet = error.tailnetLinkError() {
                // Settings → Transport → Fall Back to WireGuard: Tailscale is not usable for this
                // dial, so reach the Mac the built-in way instead (the status line says WireGuard).
                if tailnet.isTailscaleUnavailable, TailscaleOnly.fallsBack() {
                    return try await dial(endpoint, transport: .wireGuard, accessToken: accessToken)
                }
                throw tailnet
            }
            throw error.linkError
        }
    }

    public func prewarm(baseURL: URL, teamID: String, deviceID: String, accessToken: String) async -> [(String, Double)] {
        // The signaling socket opened here reads the setting at its ticks.
        KeepaliveBeat.applySettingToCore()
        guard (try? applyBuildSpaceToCore()) != nil else { return [] }
        return await CmuxMobileLinkFFI.prewarm(baseUrl: baseURL.absoluteString, token: accessToken, teamId: teamID, deviceId: deviceID)
            .map { ($0.name, $0.millis) }
    }

    public func resetWarmState() async {
        await CmuxMobileLinkFFI.resetWarmState()
    }

    public func networkChanged(baseURL: URL, teamID: String, deviceID: String, accessToken: String) async -> [(String, Double)] {
        guard (try? applyBuildSpaceToCore()) != nil else { return [] }
        return await CmuxMobileLinkFFI.networkChanged(baseUrl: baseURL.absoluteString, token: accessToken, teamId: teamID, deviceId: deviceID)
            .map { ($0.name, $0.millis) }
    }
}

final class FFIMacLink: TimedMacLink, @unchecked Sendable {
    let transport: TransportKind
    let states: AsyncStream<LinkState>
    private let handle: LinkHandle
    private let observer: StateObserver
    private let tags: LinkTimelineTags
    /// Writes the tunnel's repair notes to this phone's log (`LinkRepairLog`).
    private let repairLog: Task<Void, Never>?
    /// The link's bandwidth windows on the session timeline, for as long as this link lives.
    private let bandwidth: LinkBandwidthTimeline

    init(handle: LinkHandle, transport: TransportKind, observer: StateObserver, tags: LinkTimelineTags) {
        self.handle = handle
        self.repairLog = LinkRepairLog.follow(handle)
        self.tags = tags
        self.bandwidth = LinkBandwidthTimeline(handle: handle, tags: tags)
        self.transport = transport
        self.observer = observer
        self.states = observer.stream
        observer.yield(.connected(transport, handle.path().kind, rttMillis: nil))
    }

    func openChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)
        do {
            let began = ContinuousClock.now
            let channel = FFIChannel(handle: try await handle.openChannel(service: service, argsJson: json), tags: tags.channel(service: service, lane: "bulk"))
            channel.opened(since: began)
            return channel
        } catch let error as CmuxMobileError {
            tags.openFailed(service: service, lane: "bulk", code: error.linkError.code)
            throw error.linkError
        }
    }

    func openChannel(service: String, argsJSON: String) async throws -> any LinkChannel {
        do {
            return FFIChannel(handle: try await handle.openChannel(service: service, argsJson: argsJSON))
        } catch let error as CmuxMobileError {
            throw error.linkError
        }
    }

    func openInputChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)
        do {
            let began = ContinuousClock.now
            let channel = FFIChannel(handle: try await handle.openInputChannel(service: service, argsJson: json), tags: tags.channel(service: service, lane: "input"))
            channel.opened(since: began)
            return channel
        } catch let error as CmuxMobileError {
            tags.openFailed(service: service, lane: "input", code: error.linkError.code)
            throw error.linkError
        }
    }

    func openListChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)
        do {
            return FFIChannel(handle: try await handle.openListChannel(service: service, argsJson: json))
        } catch let error as CmuxMobileError {
            throw error.linkError
        }
    }

    func openChatsChannel(args: [String: String]) async throws -> any LinkChannel {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)
        do {
            return FFISplitChannel(handle: try await handle.openAcpmuxSplit(argsJson: json, secondOnMain: true))
        } catch let error as CmuxMobileError {
            throw error.linkError
        }
    }

    func openChatChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)
        do {
            return FFIChannel(handle: try await handle.openChatChannel(service: service, argsJson: json))
        } catch let error as CmuxMobileError {
            throw error.linkError
        }
    }

    func openBodyChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)
        do {
            return FFIChannel(handle: try await handle.openBodyChannel(service: service, argsJson: json))
        } catch let error as CmuxMobileError {
            throw error.linkError
        }
    }

    var hasInputLane: Bool { true }

    var hasChatLane: Bool { handle.hasChatLane() }

    var connectedPath: LinkPathKind? { handle.path().kind }

    var peerScope: String { handle.peerScope() }

    var receivedAgo: Duration? { .milliseconds(handle.receivedAgoMs()) }

    var trafficAgo: Duration? { .milliseconds(handle.trafficAgoMs()) }

    var timings: [(String, Double)] {
        handle.timings().map { ($0.name, $0.millis) }
    }

    var linkReading: LinkReading? { LinkReading(handle.report()) }
    func takeLinkProof() -> LinkProofSample? { LinkProofSample(handle.takeProof()) }

    func ping() async throws -> UInt32 {
        do { return try await handle.ping() } catch let error as CmuxMobileError { throw error.linkError }
    }

    func probe(timeout: Duration) async throws -> UInt32? {
        let millis = UInt32(clamping: timeout.components.seconds * 1000 + timeout.components.attoseconds / 1_000_000_000_000_000)
        do { return try await handle.probe(timeoutMs: millis) } catch let error as CmuxMobileError { throw error.linkError }
    }

    func close() async {
        repairLog?.cancel()
        handle.close()
    }
}

extension FFIMacLink: NetworkChangeProbing {
    func networkChangeProbe(roam: Bool, windowMillis: UInt32) async -> String {
        await handle.debugNetworkChangeProbe(roam: roam, windowMs: windowMillis)
    }
}

extension FFIMacLink: BrowserStreamOpening {
    func openBrowser(tab: String, url: String?, sink: any BrowserStreamSink) async throws -> any BrowserStreamConnection {
        var args = ["tab": tab]
        if let url { args["url"] = url }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)
        do {
            return FFIBrowserStream(
                handle: try await handle.openBrowser(argsJson: json, observer: BrowserObserverBridge(sink: sink)),
                transport: transport
            )
        } catch let error as CmuxMobileError {
            throw error.linkError
        }
    }

    func openBrowserPreview(tab: String, sink: any BrowserStreamSink) async throws -> any BrowserStreamConnection {
        // `preview`: the Mac starts the host only when it stops no other, and stops it with this
        // channel (`browser-preview-v1`; the caller asks only a Mac that says it).
        // `video` named: the library asks for the media lane only when the open names none, and
        // the Mac gives the lane only to `track`. The preview's frames stay on its channel.
        let args: [String: Any] = ["tab": tab, "video": "channel", "preview": true]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)
        do {
            return FFIBrowserStream(
                handle: try await handle.openBrowser(argsJson: json, observer: BrowserObserverBridge(sink: sink)),
                transport: transport
            )
        } catch let error as CmuxMobileError {
            throw error.linkError
        }
    }

    func warmMedia() {
        handle.warmMedia()
    }

    func openLocalhost(port: UInt16) async throws -> any LinkChannel {
        try await openChannel(service: "localhost", args: ["port": String(port)])
    }

    func openSiteData(tab: String, url: String, trigger: String) async throws -> any LinkChannel {
        try await openChannel(service: "site-data", args: ["surface": tab, "url": url, "trigger": trigger])
    }

    func openSurface(tab: String, sink: any BrowserStreamSink) async throws -> any BrowserStreamConnection {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: ["tab": tab]), as: UTF8.self)
        do {
            return FFIBrowserStream(
                handle: try await handle.openSurface(argsJson: json, observer: BrowserObserverBridge(sink: sink)),
                transport: transport
            )
        } catch let error as CmuxMobileError {
            throw error.linkError
        }
    }
}

final class BrowserObserverBridge: BrowserObserver, @unchecked Sendable {
    private let sink: any BrowserStreamSink

    init(sink: any BrowserStreamSink) { self.sink = sink }

    func onFrame(frame: BrowserFrame) {
        sink.browserFrame(BrowserStreamFrame(
            stream: frame.stream, frame: frame.frame, keyframe: frame.keyframe, accessUnit: frame.accessUnit,
            captureMicros: frame.captureUs, receivedMicros: frame.receivedUs, ageMicros: frame.ageUs))
    }

    func onMessage(json: String) { sink.browserMessage(Data(json.utf8)) }

    func onClosed(code: String, reason: String) { sink.browserClosed(code: code, reason: reason) }
}

final class FFIBrowserStream: BrowserStreamConnection, @unchecked Sendable {
    private let handle: BrowserStream
    /// The link's transport, which names the media lane's carrier.
    private let transport: TransportKind

    init(handle: BrowserStream, transport: TransportKind) {
        self.handle = handle
        self.transport = transport
    }

    func send(message: Data) throws {
        do { try handle.sendMessage(json: String(decoding: message, as: UTF8.self)) } catch let error as CmuxMobileError { throw error.linkError }
    }

    func send(input: Data, mustDeliver: Bool) throws {
        do {
            try handle.sendInput(json: String(decoding: input, as: UTF8.self), mustDeliver: mustDeliver)
        } catch let error as CmuxMobileError { throw error.linkError }
    }

    func requestKeyframe() { handle.requestKeyframe() }
    func setVisible(_ visible: Bool) { handle.setVisible(visible: visible) }
    func noteDecode(micros: UInt32) { handle.noteDecode(decodeUs: micros) }
    func nowMicros() -> UInt64 { handle.nowUs() }
    func close() { handle.close() }

    func stats() -> BrowserStreamStats {
        let raw = handle.stats()
        var stats = BrowserStreamStats()
        stats.frames = raw.frames
        stats.keyframes = raw.keyframes
        stats.bytes = raw.bytes
        stats.framesLost = raw.framesLost
        stats.clockOffsetMicros = raw.clockOffsetUs
        stats.clockRTTMicros = raw.clockRttUs
        stats.videoTrack = raw.videoTrack
        stats.videoCarrier = BrowserStreamStats.carrier(library: raw.videoCarrier, videoTrack: raw.videoTrack,
                                                        transport: transport)
        stats.trackFramesDropped = raw.trackFramesDropped
        stats.trackPacketsRecovered = raw.trackPacketsRecovered
        return stats
    }
}

final class FFIChannel: LinkChannel, TimelineTagged, @unchecked Sendable {
    private let handle: ChannelHandle
    let id: UInt32
    private let closeLock = NSLock()
    private var closeInfo: LinkError?
    var closedBy: LinkError? { closeLock.withLock { closeInfo } }
    /// The session timeline's words for this channel: the link's, its service and lane.
    let timelineCodes: [String: TimelineWord]
    private let service: TimelineWord

    init(handle: ChannelHandle, tags: [String: TimelineWord] = [:]) {
        self.handle = handle
        self.id = handle.id()
        self.timelineCodes = tags
        self.service = tags["service"] ?? "unknown"
    }

    /// Says the channel opened, and how long the open took.
    func opened(since began: ContinuousClock.Instant) {
        SessionTimeline.shared.emit(.channel, "open", codes: timelineCodes,
                                    numbers: ["ms": (ContinuousClock.now - began).timelineMs, "channel": Double(id)])
    }

    func send(_ data: Data) async throws {
        do { try await handle.send(data: data) } catch let error as CmuxMobileError { throw error.linkError }
        SessionTimeline.shared.count(service: service, bytesOut: data.count, codes: timelineCodes)
    }

    func receive() async throws -> Data? {
        switch await handle.recv() {
        case .data(let bytes):
            SessionTimeline.shared.count(service: service, bytesIn: bytes.count, codes: timelineCodes)
            return bytes
        case .closed(let code, let reason):
            closeLock.withLock { closeInfo = LinkError(code: code, message: reason) }
            var codes = timelineCodes
            codes["trigger"] = "mac"
            codes["reason_code"] = .id(code)
            codes["reason"] = .reason(reason)
            SessionTimeline.shared.emit(.channel, "close", codes: codes, numbers: ["channel": Double(id)])
            return nil
        }
    }

    func close(code: String, reason: String) async {
        var codes = timelineCodes
        codes["trigger"] = "phone"
        codes["reason_code"] = .id(code)
        codes["reason"] = .reason(reason)
        SessionTimeline.shared.emit(.channel, "close", codes: codes, numbers: ["channel": Double(id)])
        await handle.close(code: code, reason: reason)
    }
}

/// The chats' channel as the Rust link splits it (cmux-mobile-link-ffi `chat_split.rs`).
final class FFISplitChannel: LinkChannel, OnScreenChats, @unchecked Sendable {
    private let handle: AcpmuxSplitHandle
    let id: UInt32
    private let closeLock = NSLock()
    private var closeInfo: LinkError?
    var closedBy: LinkError? { closeLock.withLock { closeInfo } }

    init(handle: AcpmuxSplitHandle) {
        self.handle = handle
        self.id = handle.id()
    }

    func send(_ data: Data) async throws {
        do { try await handle.send(data: data) } catch let error as CmuxMobileError { throw error.linkError }
    }

    func receive() async throws -> Data? {
        switch await handle.recv() {
        case .data(let bytes): return bytes
        case .closed(let code, let reason):
            closeLock.withLock { closeInfo = LinkError(code: code, message: reason) }
            return nil
        }
    }

    func close(code: String, reason: String) async {
        await handle.close(code: code, reason: reason)
    }

    func chatsToMove() async -> [String] {
        await handle.chatsToMove()
    }
}

/// The session timeline's words for one link: the phone and the Mac as hashes, and the join key of the two
/// (the Mac's phone host computes the same three, `cmux-mobile-host` `timeline.rs`).
struct LinkTimelineTags: Sendable {
    let codes: [String: TimelineWord]

    init(endpoint: LinkEndpoint, transport: TransportKind) {
        codes = [
            "peer": .hash(endpoint.deviceID), "mac": .hash(endpoint.macDeviceID),
            "trace": .hash("\(endpoint.deviceID)|\(endpoint.macDeviceID)"), "transport": .id(transport.rawValue),
        ]
    }

    func channel(service: String, lane: TimelineWord) -> [String: TimelineWord] {
        var codes = codes
        codes["service"] = .id(service)
        codes["lane"] = lane
        return codes
    }

    func openFailed(service: String, lane: TimelineWord, code: String) {
        var codes = channel(service: service, lane: lane)
        codes["error_code"] = .id(code)
        SessionTimeline.shared.emit(.channel, "open_failed", codes: codes)
    }
}

/// Bridges Rust link events into `LinkState`.
final class StateObserver: LinkObserver, @unchecked Sendable {
    let stream: AsyncStream<LinkState>
    private let continuation: AsyncStream<LinkState>.Continuation
    private let lock = NSLock()
    private var current: (TransportKind, LinkPathKind)?
    private let tags: LinkTimelineTags?
    private var upSince: ContinuousClock.Instant?

    init(tags: LinkTimelineTags? = nil) {
        self.tags = tags
        (stream, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(8))
    }

    /// One link step on the session timeline, with this link's words.
    private func timeline(_ name: TimelineWord, _ more: [String: TimelineWord] = [:], numbers: [String: Double] = [:],
                          volume: SessionTimeline.Volume = .normal) {
        guard let tags else { return }
        SessionTimeline.shared.emit(.link, name, codes: tags.codes.merging(more) { $1 }, numbers: numbers, volume: volume)
    }

    func yield(_ state: LinkState) {
        continuation.yield(state)
    }

    func onEvent(event: LinkEvent) {
        lock.withLock {
            switch event {
            case .connecting(let transport):
                timeline("connecting")
                continuation.yield(.connecting(transport.kind))
            case .connected(let transport, let path):
                timeline("up", ["path": .id(path.kind.rawValue)])
                upSince = .now
                current = (transport.kind, path.kind)
                continuation.yield(.connected(transport.kind, path.kind, rttMillis: nil))
            case .pathChanged(let path):
                timeline("path", ["to": .id(path.kind.rawValue), "path": .id(path.kind.rawValue), "from": current.map { TimelineWord.id($0.1.rawValue) } ?? "unknown"])
                if let (transport, _) = current {
                    current = (transport, path.kind)
                    continuation.yield(.connected(transport, path.kind, rttMillis: nil))
                }
            case .rtt(let millis):
                timeline("rtt", current.map { ["path": TimelineWord.id($0.1.rawValue)] } ?? [:], numbers: ["rtt_ms": Double(millis)], volume: .high)
                if let (transport, path) = current {
                    continuation.yield(.connected(transport, path, rttMillis: millis))
                }
            case .media(let state):
                continuation.yield(.media(state.videoMedia))
            case .disconnected(let reason):
                timeline("down", ["reason": .reason(reason)], numbers: upSince.map { ["ms": (ContinuousClock.now - $0).timelineMs] } ?? [:])
                upSince = nil
                continuation.yield(.disconnected(reason: reason))
            }
        }
    }
}

extension LinkReading {
    init(_ report: LinkReport) {
        self.init(
            transport: report.transport.name, path: report.path.name,
            localCandidate: report.localCandidate?.name, remoteCandidate: report.remoteCandidate?.name,
            rttMillis: report.rttMillis, rttP50Millis: report.rttP50Millis,
            echoMillis: report.echoMillis, echoP50Millis: report.echoP50Millis, echoSamples: report.echoSamples,
            sendBytesPerSecond: report.sendBytesPerSecond, receiveBytesPerSecond: report.receiveBytesPerSecond,
            proof: LinkProofReading(report.proof))
    }
}

extension LinkProofSample {
    init(_ window: LinkProofWindow) {
        self.init(
            busyRoundTripMillis: window.busyRttMillis, busyGivenUp: window.busyGivenUp,
            afterPathChangeMillis: window.movedMillis, afterPathChangeGivenUp: window.movedGivenUp,
            probes: window.probes, probesLate: window.probesLate, probesOnInputLane: window.probesLane,
            heldMillis: window.heldMillis, heldBytes: window.heldBytes,
            peakSendBytes: window.peakSendBytes, peakReceiveBytes: window.peakReceiveBytes,
            repairTurnOns: window.repairTurnOns, repairRebuilt: window.repairRebuilt,
            closed: window.closed, closedBusy: window.closedBusy, closedAfterProbe: window.closedAfterProbe)
    }
}

extension LinkProofReading {
    init(_ proof: LinkProof) {
        self.init(
            inputRoundTrip: Timing(millis: proof.ackMillis, p50Millis: proof.ackP50Millis, samples: proof.ackSamples),
            busyRoundTrip: Timing(millis: proof.busyRttMillis, p50Millis: proof.busyRttP50Millis, samples: proof.busyRttSamples),
            afterPathChange: Timing(millis: proof.movedMillis, p50Millis: proof.movedP50Millis, samples: proof.movedSamples),
            probes: proof.probes, probesLate: proof.probesLate, probesOnInputLane: proof.probesLane,
            probesFailed: proof.probesFailed, heldUploadBytesPerSecond: proof.uploadBusyBytesPerSecond,
            peakSendBytesPerSecond: proof.peakSendBytesPerSecond, peakReceiveBytesPerSecond: proof.peakReceiveBytesPerSecond,
            repairTurnOns: proof.repairTurnOns, repairRebuilt: proof.repairRebuilt)
    }
}

/// The Rust side's stable names (`PathLabel::as_str`, `CandidateKind::as_str`, `transport_name`).
extension LinkPathLabel {
    var name: String {
        switch self {
        case .directLan: "direct-lan"
        case .directInternet: "direct-internet"
        case .directTailnet: "direct-tailnet"
        case .turn: "turn"
        case .turnTls: "turn-tls"
        case .httpsRelay: "https-relay"
        case .noPath: "none"
        }
    }
}

extension LinkCandidateKind {
    var name: String {
        switch self {
        case .host: "host"
        case .serverReflexive: "srflx"
        case .peerReflexive: "prflx"
        case .relay: "relay"
        case .tailnet: "tailnet"
        }
    }
}

extension Transport {
    var name: String {
        switch self {
        case .webRtc: "webrtc"
        case .wireGuard: "wireguard"
        case .tailnet: "tailnet"
        }
    }
}

extension TransportKind {
    var ffi: Transport {
        switch self {
        case .webRTC: .webRtc
        case .wireGuard: .wireGuard
        case .tailnet: .tailnet
        }
    }
}

extension Transport {
    var kind: TransportKind {
        switch self {
        case .webRtc: .webRTC
        case .wireGuard: .wireGuard
        case .tailnet: .tailnet
        }
    }
}

extension TailnetFailure {
    var code: String {
        switch self {
        case .phoneOff: LinkError.tailscaleOffPhone
        case .macOff: LinkError.tailscaleOffMac
        case .unreachable: LinkError.tailscaleUnreachable
        case .noAnswer: LinkError.tailscaleNoAnswer
        case .serviceTooOld: LinkError.tailscaleUnsupported
        }
    }
}

extension LinkPath {
    var kind: LinkPathKind {
        switch self {
        case .direct: .direct
        case .turn: .turn
        case .turnTls: .turnTLS
        case .httpsRelay: .httpsRelay
        case .noPath: .noPath
        }
    }
}

extension MediaState {
    var videoMedia: VideoMediaState {
        switch self {
        case .off: .off
        case .connecting: .connecting
        case .up(let path, let rtt): .up(path.kind, rttMillis: rtt)
        case .failed(let reason, _): .failed(reason: reason)
        }
    }
}

extension CmuxMobileError {
    /// A Tailscale-only dial's own failure, from the Rust error's text (`tailnet_failure`).
    func tailnetLinkError() -> LinkError? {
        let message: String
        switch self {
        case .Refused(_, let text), .Transport(let text), .Signaling(let text): message = text
        default: return nil
        }
        return tailnetFailure(message: message).map { LinkError(code: $0.code, message: message) }
    }

    var linkError: LinkError {
        switch self {
        case .InvalidArgument(let message): LinkError(code: "invalid_argument", message: message)
        case .Signaling(let message): LinkError(code: "signaling", message: message)
        case .Refused(let code, let message): LinkError(code: code, message: message)
        case .Timeout: LinkError(code: "timeout", message: "link request timed out")
        case .Transport(let message): LinkError(code: "transport", message: message)
        case .Closed(let message): LinkError(code: "closed", message: message)
        }
    }
}
#endif
