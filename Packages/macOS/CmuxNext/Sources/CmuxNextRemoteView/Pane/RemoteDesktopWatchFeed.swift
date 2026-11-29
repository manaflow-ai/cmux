public import AppKit
public import OSLog

/// A Cloud machine's desktop stream, watching only: the same `cmux-rd` session Open Desktop's viewer
/// runs, with no chrome and no input. The Chief's computer shows it (the App makes it a
/// `HomeChiefComputerLiveFeed`); the person's input while they hold control still goes through the
/// screen's own route.
///
/// It streams only while it holds the machine's host (``RemoteDesktopHostLeases``: the host serves one
/// viewer at a time, and an open desktop tab or a newer watcher comes first); otherwise it is not live
/// and the screen shows its polled stills. A lost path or a host's end reconnects by itself on a new
/// transport (each serves one session), and every drop is logged with its reason (cmux issue 66880).
public final class RemoteDesktopWatchFeed {
    public static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "chief.computer")
    /// Waits before each retry of a session the host ended (a lost path has the pane's own backoff).
    static let hostEndBackoff: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15)]

    private let pane: RemoteDesktopPane
    private let source: RemoteRdDebugSource
    private let connect: @MainActor () -> RemoteRdStreamTransport?
    private let agentActs: () -> Bool
    private let leases: RemoteDesktopHostLeases
    private var lease: RemoteDesktopHostLeases.Watcher?
    private var cursor: RemoteCursorState?
    private var lastStatus = ""
    /// The feed holds the machine's host now (its lease's answer).
    public private(set) var holdsHost = false
    /// The current transport already connected once (it cannot connect again).
    private var used = false
    private var stopped = false
    /// When the current session showed its first frame; nil while none shows.
    private var liveSince: ContinuousClock.Instant?
    /// When the last drop happened, until the stream is back.
    private var droppedAt: ContinuousClock.Instant?
    private var hostEndRetries = 0
    private var retry: Task<Void, Never>?
    /// Drops since the feed started (diagnostics, tests).
    public private(set) var drops = 0
    public var onChange: (() -> Void)?

    /// `connect` makes one watching transport to `machine`'s desktop (nil: it serves none now); the
    /// feed asks it again for every session. `agentActs` says whether an agent drives the machine now:
    /// only then is its pointer drawn. Nil when no transport can be made.
    public init?(name: String, machine: String, hosts leases: RemoteDesktopHostLeases, agentActs: @escaping () -> Bool,
                 connect: @escaping @MainActor () -> RemoteRdStreamTransport?) {
        guard let first = connect() else {
            Self.logger.error("computer live: no transport")
            return nil
        }
        self.connect = connect
        self.agentActs = agentActs
        self.leases = leases
        source = RemoteRdDebugSource(first)
        pane = RemoteDesktopPane(hostName: name, source: source, inputSink: nil, initialMode: .view, scaling: .fit,
                                 viaCloudTunnel: true, modeControl: .takeOver)
        pane.view.showsChrome = false
        pane.handlers.reconnect = { [weak self] in self?.reconnect(after: "the path was lost") }
        pane.onStateChange = { [weak self] in self?.stateChanged() }
        pane.onSessionEnd = { [weak self] end, reason in self?.dropped(end, reason: reason) }
        pane.onCursor = { [weak self] in
            self?.cursor = $0
            self?.onChange?()
        }
        lease = leases.add(machine: machine) { [weak self] holds in self?.hold(holds) }
    }

    public var debugStatus: String {
        "\(String(describing: pane.state.status?.state ?? .connecting)) hasFrame=\(pane.state.hasFrame) overlay=\(String(describing: pane.state.overlay)) holds=\(holdsHost) drops=\(drops)"
    }
    public var view: NSView { pane.view }
    /// Frames show now, from a session that holds the host (a let-go session's last frame is not live).
    public var isLive: Bool { holdsHost && pane.isShowingFrames }
    public var pixels: CGSize { pane.framePixels }
    /// The agent's pointer in stream pixels; nil while no agent acts or the host hides it.
    public var pointer: CGPoint? {
        guard agentActs(), let cursor, cursor.visible else { return nil }
        return cursor.position
    }

    public func stop() {
        guard !stopped else { return }
        stopped = true
        retry?.cancel()
        retry = nil
        endSession()
        if let lease { leases.remove(lease) }
        lease = nil
    }

    /// The lease's answer: stream while holding, else end the session so the holder gets the host.
    private func hold(_ holds: Bool) {
        guard !stopped, holds != holdsHost else { return }
        holdsHost = holds
        if holds {
            startSession()
        } else {
            retry?.cancel()
            retry = nil
            endSession()
        }
        onChange?()
    }

    private func startSession() {
        if used, let next = connect() { source.replace(with: next) }
        used = true
        if pane.state.isEnded { pane.apply(.reconnect) }
        pane.start()
        source.transport.connect()
    }

    private func endSession() {
        pane.stop()
        pane.apply(.stop)
        source.transport.stop()
        liveSince = nil
    }

    /// A new session on a new transport: the pane's retry of a lost path, or this feed's of a host's end.
    private func reconnect(after reason: String) {
        guard !stopped, holdsHost else { return }
        Self.logger.notice("computer live: reconnecting (\(reason, privacy: .public))")
        pane.stop()
        startSession()
    }

    private func stateChanged() {
        let line = debugStatus
        if line != lastStatus {
            lastStatus = line
            Self.logger.notice("computer live: \(line, privacy: .public)")
        }
        if pane.isShowingFrames, liveSince == nil {
            liveSince = .now
            hostEndRetries = 0
            if let droppedAt {
                Self.logger.notice("computer live: back after \(Self.seconds(.now - droppedAt), privacy: .public) s")
                self.droppedAt = nil
            }
        }
        onChange?()
    }

    /// One session ended without this feed asking: logged with why, then retried while it holds the host.
    private func dropped(_ end: RemoteSessionEnd, reason: String?) {
        guard holdsHost, !stopped else { return }
        let lived = liveSince.map { Self.seconds(.now - $0) } ?? "0"
        liveSince = nil
        drops += 1
        droppedAt = droppedAt ?? .now
        Self.logger.error("computer live: dropped #\(self.drops, privacy: .public) after \(lived, privacy: .public) s live: \(String(describing: end), privacy: .public) (\(reason ?? "no reason given", privacy: .public))")
        // A lost path comes back through the pane's own backoff (`handlers.reconnect`).
        guard end != .connectionLost else { return }
        let delay = Self.hostEndBackoff[min(hostEndRetries, Self.hostEndBackoff.count - 1)]
        hostEndRetries += 1
        retry?.cancel()
        retry = Task { [weak self] in
            // wakeup-allow: one cancellable backoff step per host end; stop() or letting go of the host cancels it.
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            retry = nil
            reconnect(after: "the host ended the session")
        }
    }

    private static func seconds(_ duration: Duration) -> String {
        String(format: "%.1f", Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18)
    }
}
