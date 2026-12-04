public import Foundation
import CmuxNextWakeups
import CmuxNextCompat
import os

/// The in-app `cmux.rd/1` transport over the stream carrier: one ordered
/// byte path (`RemoteRdByteCarrier`: loopback TCP, or a daemon
/// `loopback-forward-v1` stream to another machine) carries control JSON and datagrams as `u8 type, u32 len`
/// frames (until the overlay datagram service carries media). The shared Rust
/// core does reassembly, FEC, per-stream feedback (`RemoteRdSession`: the
/// page on stream 0, rb/1 popup surfaces on their own streams) and input redundancy
/// (`RemoteRdInput`); this type only moves bytes, runs the handshake
/// (`RemoteRdHandshake`) and arms one deadline timer (`DemandTimer`, never a
/// poll). Everything that touches the core runs on one serial queue.
/// Upstream media (C4b): the queue also owns the session's
/// `RemoteUpstreamConsent`, the single place that enforces the consent
/// contract; the pane drives it through `RemoteUpstreamControl`.
public nonisolated final class RemoteRdStreamTransport: RemoteViewStreamSource, RemoteUpstreamControl {
    private let carrier: any RemoteRdByteCarrier
    // internal for the +Service extension file
    let hello: RemoteRdHello
    private let startKey: String
    private let control: Bool
    /// Whether this viewer offered `clipboard.text` in its hello (the caller's decision).
    private let offersClipboard: Bool
    private let nowMicros: @Sendable () -> UInt64
    /// Where this session's report goes when it ends (the builder's choice; the default drops it).
    private let reports: RemoteRdSessionReports
    // internal for the +Service extension file
    let queue = DispatchQueue(label: "cmux.remote-view.rd-transport")
    private let timer = DemandTimer(owner: "RemoteRdStreamTransport.deadline")
    // internal for the +Service extension file
    let state: Mutex<Continuations>
    // internal for the +Service extension file; held only for in-memory Rust input ops (never across I/O or `state`)
    // so `sendServiceInput` can return the exact assigned sequence without `queue.sync`.
    let input: Mutex<InputState>
    // internal for the +Service extension file
    // crash-allow: confined to the serial `queue`; every access runs in a queue block or a carrier event, which runs on it.
    nonisolated(unsafe) let engine: Engine

    // internal for the +Service extension file
    struct InputState {
        let channel: RemoteRdInput
        var acceptsService = false
        var stopped = false
        var ended = false
    }

    // internal for the +Service extension file
    struct Continuations {
        var units: AsyncStream<RemoteAccessUnit>.Continuation?
        var statuses: AsyncStream<RemoteViewStatus>.Continuation?
        var cursors: AsyncStream<RemoteCursorState>.Continuation?
        var services: AsyncStream<RemoteRdJSON>.Continuation?
        var hostStats: AsyncStream<RemoteRdHostStats>.Continuation?
        var clipboardItems: AsyncStream<RemoteClipboardItem>.Continuation?
        /// The session's clipboard carries images and files (welcome listed `clipboard.media`).
        var clipboardMedia = false
        /// Host stats reports seen (one in five is logged).
        var statsReports = 0
        /// rb/1 popup surface streams and their buffered units.
        var surfaces = RemoteRdSurfaceStreams()
        /// The remote cursor as metadata (cap `cursor`).
        var cursorFeed = RemoteCursorFeed()
        var status = RemoteViewStatus(state: .connecting)
    }

    /// Queue-confined session state: the Rust core, the input channel, the
    /// handshake and whether the carrier started.
    // internal for the +Service extension file
    nonisolated final class Engine {
        let core: RemoteRdSession
        var handshake: RemoteRdHandshake
        var started = false
        /// Cuts received bytes after control frames (surface streams open in between).
        var splitter = RemoteRdStreamSplitter()
        /// Created from the welcome's caps; ends with the session.
        var upstream: RemoteUpstreamConsent?
        /// Clipboard text sync: created at the welcome when this viewer offered `clipboard.text`
        /// and the host listed it; freed with the session.
        var clipboard: RemoteRdClipboard?
        /// Why the path closed (the carrier's reason, or rejected bytes); nil until it did.
        var endReason: String?
        /// The carrier's latest progress text while the path opens; cleared once it is ready.
        var connectingReason: String?
        /// Whether this session's report went to `reports` (once, at the end).
        var reported = false

        init(core: RemoteRdSession, service: String) {
            self.core = core
            handshake = RemoteRdHandshake(service: service)
        }
    }

    /// A transport to a host on this Mac's loopback.
    public convenience init?(
        endpoint: RemoteRdLoopbackEndpoint, hello: RemoteRdHello, startKey: String, control: Bool = false,
        clipboard: Bool = false,
        nowMicros: @escaping @Sendable () -> UInt64 = RemoteRdStreamTransport.monotonicMicros
    ) {
        self.init(carrier: RemoteRdLoopbackCarrier(endpoint: endpoint), hello: hello, startKey: startKey, control: control,
                  clipboard: clipboard, nowMicros: nowMicros)
    }

    /// `startKey` and `control` form the start message (`mode` view or
    /// control); `clipboard` adds `clipboard.text` to the hello (the caller decided the setting and
    /// the own-device rule allow it); `nowMicros` is a monotonic clock (injected for tests);
    /// `reports` takes the session report at the end. Nil only when the Rust core cannot allocate
    /// its state.
    public init?(
        carrier: any RemoteRdByteCarrier, hello: RemoteRdHello, startKey: String, control: Bool = false,
        clipboard: Bool = false,
        nowMicros: @escaping @Sendable () -> UInt64 = RemoteRdStreamTransport.monotonicMicros,
        reports: RemoteRdSessionReports = RemoteRdSessionReports()
    ) {
        guard let core = RemoteRdSession(carrier: .stream), let inputChannel = RemoteRdInput(carrier: .stream) else { return nil }
        var streamHello = hello
        streamHello.udpPort = nil
        if clipboard {
            for cap in [RemoteRdHello.clipboardTextCap, RemoteRdHello.clipboardMediaCap] where !streamHello.caps.contains(cap) {
                streamHello.caps.append(cap)
            }
        }
        offersClipboard = clipboard
        self.carrier = carrier
        self.hello = streamHello
        self.startKey = startKey
        self.control = control
        self.nowMicros = nowMicros
        self.reports = reports
        engine = Engine(core: core, service: hello.service)
        input = Mutex(InputState(channel: inputChannel))
        state = Mutex(Continuations())
    }

    deinit {
        // A transport freed without stop (a pane replaced on reconnect or mode switch) cuts the carrier.
        Self.logger.notice("rd transport freed: carrier cancelled (session \(self.startKey, privacy: .public))")
        timer.cancel()
        carrier.cancel()
    }

    /// Monotonic microseconds (the core's clock).
    public static let monotonicMicros: @Sendable () -> UInt64 = {
        DispatchTime.now().uptimeNanoseconds / 1_000
    }

    /// Opens the carrier and sends hello and start.
    public func connect() {
        queue.async { [self] in
            guard !engine.started, !engine.handshake.isEnded else { return }
            engine.started = true
            engine.core.noteConnectStarted(atMicros: nowMicros())
            carrier.start(queue: queue) { [weak self] event in
                self?.carrierEvent(event)
            }
        }
    }

    /// Asks the host to end the session; the host answers ended and closes. `reason` names the caller in the log.
    public func stop(reason: String = "unnamed") {
        input.withLock {
            $0.stopped = true
            $0.acceptsService = false
        }
        queue.async { [self] in
            Self.logger.notice("rd transport stop: \(reason, privacy: .public) (session \(self.startKey, privacy: .public), ended \(self.engine.handshake.isEnded))")
            guard !engine.handshake.isEnded else { return }
            // Revoke upstream media first: nothing goes out after the user's stop.
            for stream in engine.upstream?.endSession() ?? [] {
                sendControl(.streamClose(stream: stream))
            }
            engine.handshake.viewerStopped()
            syncServiceInputGate()
            sendControl(.stop)
            publishStatus()
        }
    }

    /// Queues one input event (long text is split on character boundaries).
    public func send(_ event: RemoteInputEvent) {
        let events: [RemoteInputEvent] = if case let .text(text) = event { RemoteInputEvent.textEvents(text) } else { [event] }
        let queued = input.withLock { state -> Bool in
            guard !state.stopped, !state.ended else { return false }
            for event in events {
                _ = try? state.channel.send(event)
            }
            return true
        }
        guard queued else { return }
        queue.async { [self] in
            guard !engine.handshake.isEnded else { return }
            pump()
        }
    }

    // MARK: RemoteUpstreamControl

    public func requestUpstream(_ kind: RemoteUpstreamKind, permissionGranted: Bool) {
        queue.async { [self] in
            guard case .streaming = engine.handshake.phase, let consent = engine.upstream else { return }
            // A refusal (no cap, permission denied, ended) opens nothing.
            guard let open = try? consent.request(kind, permissionGranted: permissionGranted) else { return }
            sendControl(.streamOpen(open))
            publishStatus()
        }
    }

    public func stopUpstream(_ kind: RemoteUpstreamKind) {
        queue.async { [self] in
            guard let stream = engine.upstream?.stop(kind) else { return }
            sendControl(.streamClose(stream: stream))
            publishStatus()
        }
    }

    public func stopAllUpstreams() {
        queue.async { [self] in
            guard let consent = engine.upstream else { return }
            for kind in RemoteUpstreamKind.allCases {
                if let stream = consent.stop(kind) { sendControl(.streamClose(stream: stream)) }
            }
            publishStatus()
        }
    }

    /// Sends one encoded frame of an active kind (a capture pipeline's
    /// output); dropped when the kind has no consent.
    public func sendUpstream(_ kind: RemoteUpstreamKind, frame: Data, captureMicros: UInt64, independent: Bool) {
        queue.async { [self] in
            guard let sender = engine.upstream?.sender(kind) else { return }
            _ = try? sender.send(frame: frame, captureMicros: captureMicros, independent: independent, nowMicros: nowMicros())
            pump()
        }
    }

    public func requestKeyframe() {
        requestKeyframe(stream: 0)
    }

    /// The decode time rides the next feedback to the host (its median, `decode_us`) and
    /// fills the stage ledger's Decode.
    public func noteDecoded(frame: UInt32, decodeMicros: UInt32, decodedAtMicros: UInt64) {
        queue.async { [self] in
            _ = try? engine.core.noteFrameDecoded(stream: 0, frame: frame, decodeMicros: decodeMicros, decodedAtMicros: decodedAtMicros)
        }
    }

    /// The picture reached the glass: the stage ledger's Present and Total.
    public func notePresented(frame: UInt32, presentedAtMicros: UInt64) {
        queue.async { [self] in
            _ = try? engine.core.noteFramePresented(stream: 0, frame: frame, presentedAtMicros: presentedAtMicros)
        }
    }

    // MARK: Queue-confined work

    private func carrierEvent(_ event: RemoteRdCarrierEvent) {
        switch event {
        case .ready:
            engine.connectingReason = nil
            sendControl(.hello(hello))
            sendControl(.start(key: startKey, mode: control ? "control" : "view"))
        case let .data(data):
            guard !engine.handshake.isEnded else { return }
            ingest(data)
        case let .closed(reason):
            closed(reason: reason)
        case let .progress(text):
            guard !engine.handshake.isEnded else { return }
            engine.connectingReason = text
            publishStatus()
        }
    }

    private func ingest(_ data: Data) {
        for segment in engine.splitter.split(data) {
            do {
                try engine.core.push(streamBytes: segment.bytes, nowMicros: nowMicros())
            } catch {
                // The stream broke, the host flooded the queues or sent a non-frame refusal line: log it, end the session.
                let reason = "rd stream bytes rejected: \(String(describing: error))"
                Self.logger.error("\(reason, privacy: .public)")
                closed(reason: reason)
                return
            }
            // A surface's frames follow its show in the same read: open its
            // stream before they are pushed.
            if segment.endsControlFrame { drainMessages(now: nowMicros()) }
        }
        pump()
    }

    /// Hands out ready frames and messages, sends due feedback and input, and
    /// arms the one timer for the next deadline.
    // internal for the +Service extension file
    func pump() {
        let now = nowMicros()
        _ = try? engine.core.tick(nowMicros: now)
        while var popped = try? engine.core.popAccessUnit(codec: .h264) {
            // The viewer's Decode stage starts here (the decoder's clock, not the injected one).
            popped.unit.releasedAtNanos = DispatchTime.now().uptimeNanoseconds
            state.withLock { state in
                if popped.stream == 0 {
                    state.units?.yield(popped.unit)
                } else {
                    state.surfaces.yield(popped.unit, stream: popped.stream)
                }
            }
        }
        drainMessages(now: now)
        publishStatus()
        if engine.handshake.isEnded {
            finish()
            return
        }
        var out: [Data] = (try? engine.core.feedback(nowMicros: now)) ?? []
        out += input.withLock { (try? $0.channel.packets(nowMicros: now)) ?? [] }
        for sender in engine.upstream?.activeSenders ?? [] {
            out += (try? sender.datagrams()) ?? []
        }
        while let frame = engine.clipboard?.popFrame(nowMicros: now) {
            out.append(frame)
        }
        for bytes in out {
            sendRaw(bytes)
        }
        armTimer(now: now)
    }

    /// The host's counters, every fifth report (5 s): what a slow session spends its time on.
    private func logHostStats(_ stats: RemoteRdHostStats) {
        let report = state.withLock { state -> Bool in
            state.statsReports += 1
            return state.statsReports % 5 == 1
        }
        guard report else { return }
        Self.logger.info(
            "host: \(stats.kbps, privacy: .public) kbps, encode p50 \(stats.encodeMsP50, format: .fixed(precision: 1), privacy: .public) ms, cpu \(stats.cpuPercent, format: .fixed(precision: 0), privacy: .public)%, loss \(stats.lossPercent, format: .fixed(precision: 1), privacy: .public)%, frames \(stats.frames, privacy: .public), keyframes \(stats.keyframes, privacy: .public)"
        )
        // The per-stage table (cmux.rd-stage-ledger/1), on the same 5 s cadence.
        if let ledger = engine.core.stageLedger() {
            Self.logger.info("stage ledger: \(ledger, privacy: .public)")
        }
    }

    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "remote-view-rd")

    /// Hands out queued control messages and datagrams.
    private func drainMessages(now: UInt64) {
        while let message = try? engine.core.popMessage() {
            switch message {
            case let .control(json):
                if let item = engine.clipboard?.receiveItem(control: json) { _ = state.withLock { $0.clipboardItems?.yield(item) } }
                guard let control = try? RemoteRdControl.parse(json) else { continue }
                if let line = Self.noteHost(control), !engine.handshake.isEnded { engine.endReason = line }
                if case let .service(service, body) = control, service == hello.service, !engine.handshake.isEnded {
                    applySurfaceStreams(body)
                    _ = state.withLock { $0.services?.yield(body) }
                }
                if case let .stats(stats) = control {
                    logHostStats(stats)
                    _ = state.withLock { $0.hostStats?.yield(stats) }
                }
                if case let .cursorShape(message) = control, let shape = message.cursorShape {
                    state.withLock { state in
                        if let cursor = state.cursorFeed.receive(shape: shape) { state.cursors?.yield(cursor) }
                    }
                }
                // Clock probes only when the host lists `clock` (an older host refuses them).
                if case let .welcome(welcome) = control, welcome.caps?.contains(RemoteRdHello.clockCap) == true {
                    _ = try? engine.core.enableClock()
                }
                engine.handshake.receive(json)
                syncServiceInputGate()
                handleUpstream(control)
            case let .datagram(datagram):
                // Cursor positions to the pane (latest wins); upstream feedback goes to its
                // sender; InputAck datagrams to the input channel; any other datagram is
                // refused without a state change.
                let cursor = state.withLock { state -> Bool in
                    switch state.cursorFeed.receive(datagram: datagram) {
                    case .notCursor: return false
                    case .dropped: return true
                    case let .state(cursor):
                        state.cursors?.yield(cursor)
                        return true
                    }
                }
                if cursor { continue }
                let senders = engine.upstream?.activeSenders ?? []
                if senders.contains(where: { (try? $0.receive(datagram: datagram, nowMicros: now)) == true }) { continue }
                input.withLock { _ = try? $0.channel.acknowledge(datagram: datagram) }
            case .bulk:
                // Transfers belong to the service (rb/1 uploads and downloads); the desktop has none.
                break
            }
        }
    }

    /// The welcome creates the session's consent; stream answers update it.
    private func handleUpstream(_ control: RemoteRdControl) {
        if engine.upstream == nil, let welcome = engine.handshake.welcome {
            engine.upstream = RemoteUpstreamConsent(welcomeCaps: welcome.caps ?? [])
        }
        if engine.clipboard == nil, offersClipboard, let caps = engine.handshake.welcome?.caps, caps.contains(RemoteRdHello.clipboardTextCap) {
            let clipboard = RemoteRdClipboard()
            let media = caps.contains(RemoteRdHello.clipboardMediaCap)
            clipboard?.setMedia(media)
            engine.clipboard = clipboard
            state.withLock { $0.clipboardMedia = media && clipboard != nil }
        }
        guard let consent = engine.upstream else { return }
        switch control {
        case let .streamOpened(stream):
            let maxDatagram = UInt32(clamping: engine.handshake.welcome?.maxDatagram ?? 1152)
            let result = consent.opened(stream: stream) { kind, stream in
                RemoteRdUpstream(carrier: .stream, stream: stream, kind: kind, maxDatagram: maxDatagram, path: RemoteRdUpstream.directLANPath)
            }
            if case let .failed(stream) = result { sendControl(.streamClose(stream: stream)) }
        case let .streamRefused(stream, _):
            consent.refused(stream: stream)
        case let .streamClose(stream):
            consent.closedByHost(stream: stream)
        default:
            break
        }
    }

    private func armTimer(now: UInt64) {
        let inputDeadline = input.withLock { $0.channel.nextDeadlineMicros }
        let deadlines = [engine.core.nextDeadlineMicros, inputDeadline, engine.clipboard?.nextDeadlineMicros].compactMap { $0 }
        guard let next = deadlines.min() else {
            timer.cancel()
            return
        }
        let delay = next > now ? next - now : 0
        timer.schedule(after: .microseconds(Int64(clamping: delay))) { [weak self] in
            guard let self else { return }
            queue.async { self.pump() }
        }
    }

    // internal for the +Service extension file
    func sendControl(_ control: RemoteRdControl) {
        guard let json = try? control.json(), let frame = try? RemoteRdCore.streamFrame(json, control: true) else { return }
        sendRaw(frame)
    }

    private func sendRaw(_ bytes: Data) {
        guard engine.started else { return }
        carrier.send(bytes)
    }

    /// Only the close that ends a live session records its reason: a later one, or one after the
    /// host ended the session, says nothing new.
    private func closed(reason: String) {
        Self.logger.notice("rd transport closed: \(reason, privacy: .public) (session \(self.startKey, privacy: .public), ended \(self.engine.handshake.isEnded))")
        if !engine.handshake.isEnded { engine.endReason = reason }
        engine.handshake.connectionClosed()
        syncServiceInputGate()
        publishStatus()
        finish()
    }

    private func publishStatus() {
        var upstream = RemoteUpstreamStatus()
        if let consent = engine.upstream, case .streaming = engine.handshake.phase {
            upstream = RemoteUpstreamStatus(offered: consent.isOffered, requested: consent.requested, active: consent.active)
        }
        let endReason = engine.handshake.isEnded ? engine.endReason : nil
        let welcome = engine.handshake.welcome
        let status = RemoteViewStatus(path: .direct, state: engine.handshake.sessionState, upstream: upstream, endReason: endReason,
                                      connectingReason: engine.connectingReason,
                                      streamWidth: welcome.map { Int($0.width) }, streamHeight: welcome.map { Int($0.height) })
        state.withLock { state in
            guard state.status != status else { return }
            state.status = status
            state.statuses?.yield(status)
        }
    }

    private func syncServiceInputGate() {
        let ended = engine.handshake.isEnded
        let allows = !ended
            && engine.handshake.welcome?.caps?.contains(Self.inputServiceCap) == true
        input.withLock {
            $0.ended = ended
            $0.acceptsService = allows && !$0.stopped
        }
    }

    private func finish() {
        input.withLock { $0.acceptsService = false }
        // Session end, host stop or disconnect: revoke and free every sender.
        engine.upstream?.endSession()
        engine.clipboard = nil
        timer.cancel()
        carrier.cancel()
        if !engine.reported {
            engine.reported = true
            if let report = engine.core.sessionReport() { reports.send(report) }
        }
        state.withLock { state in
            state.units?.finish()
            state.cursors?.finish()
            state.services?.finish()
            state.hostStats?.finish()
            state.clipboardItems?.finish()
            state.surfaces.endAll()
            state.statuses?.finish()
        }
    }
}
