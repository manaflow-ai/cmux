public import AppKit
public import OSLog

/// A Cloud machine's desktop stream, watching only: the same `cmux-rd` session Open Desktop's viewer
/// runs, with no chrome and no input. The Chief's computer shows it (the App makes it a
/// `HomeChiefComputerLiveFeed`); the person's input while they hold control still goes through the
/// screen's own route.
public final class RemoteDesktopWatchFeed {
    public static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "chief.computer")
    private let pane: RemoteDesktopPane
    private let source: RemoteRdDebugSource
    private let connect: @MainActor () -> RemoteRdStreamTransport?
    private let agentActs: () -> Bool
    private var stopped = false
    private var cursor: RemoteCursorState?
    private var lastStatus = ""
    public var onChange: (() -> Void)?

    /// `agentActs` says whether an agent drives the machine now: only then is its pointer drawn.
    public init(name: String, transport: RemoteRdStreamTransport, agentActs: @escaping () -> Bool) {
        self.connect = { transport }
        self.source = RemoteRdDebugSource(transport)
        self.agentActs = agentActs
        pane = RemoteDesktopPane(hostName: name, source: source, inputSink: nil, initialMode: .view, scaling: .fit,
                                 viaCloudTunnel: true, modeControl: .takeOver)
        pane.view.showsChrome = false
        pane.onStateChange = { [weak self] in
            guard let self else { return }
            let line = debugStatus
            if line != lastStatus {
                lastStatus = line
                Self.logger.notice("computer live: \(line, privacy: .public)")
            }
            onChange?()
        }
        pane.onCursor = { [weak self] in
            self?.cursor = $0
            self?.onChange?()
        }
        pane.start()
        source.transport.connect()
    }

    /// `connect` makes a fresh watching transport for each session. A transport is one-shot, so
    /// reconnecting after a machine update must replace it before the pane starts again.
    public init?(name: String, agentActs: @escaping () -> Bool,
                 connect: @escaping @MainActor () -> RemoteRdStreamTransport?) {
        guard let first = connect() else {
            Self.logger.error("computer live: no transport")
            return nil
        }
        self.connect = connect
        self.source = RemoteRdDebugSource(first)
        self.agentActs = agentActs
        pane = RemoteDesktopPane(hostName: name, source: source, inputSink: nil, initialMode: .view, scaling: .fit,
                                 viaCloudTunnel: true, modeControl: .takeOver)
        pane.view.showsChrome = false
        pane.handlers.reconnect = { [weak self] in self?.reconnect() }
        pane.onStateChange = { [weak self] in
            guard let self else { return }
            let line = debugStatus
            if line != lastStatus {
                lastStatus = line
                Self.logger.notice("computer live: \(line, privacy: .public)")
            }
            onChange?()
        }
        pane.onCursor = { [weak self] in
            self?.cursor = $0
            self?.onChange?()
        }
        pane.start()
        source.transport.connect()
    }

    public var debugStatus: String { "\(String(describing: pane.state.status)) hasFrame=\(pane.state.hasFrame) overlay=\(String(describing: pane.state.overlay))" }
    public var view: NSView { pane.view }
    public var isLive: Bool { pane.isShowingFrames }
    public var pixels: CGSize { pane.framePixels }
    /// The agent's pointer in stream pixels; nil while no agent acts or the host hides it.
    public var pointer: CGPoint? {
        guard agentActs(), let cursor, cursor.visible else { return nil }
        return cursor.position
    }

    public func stop() {
        guard !stopped else { return }
        stopped = true
        pane.stop()
        source.transport.stop(reason: "chief live feed stopped")
    }

    /// The pane's automatic retry calls this after a lost carrier. A new transport is required
    /// because each carrier and rd session can connect only once.
    private func reconnect() {
        guard !stopped, let next = connect() else { return }
        pane.stop()
        source.replace(with: next)
        pane.apply(.reconnect)
        pane.start()
        source.transport.connect()
    }
}
