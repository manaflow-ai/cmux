import CmuxEgress
import CmuxMobileTransport
import Foundation
import OSLog

@MainActor
protocol PresenceSocket: AnyObject {
    func resume()
    func receive() async throws -> URLSessionWebSocketTask.Message
    func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void)
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
}

extension URLSessionWebSocketTask: PresenceSocket {}

private let log = Logger(subsystem: "dev.cmux.mobile", category: "presence")

/// Holds the team's signaling WebSocket for Mac presence (`hello` then
/// `presence` frames) on the app's presence device id, and reconnects with
/// backoff on an injected clock. While the socket is down, `GET /macs`
/// polls keep the list fresh.
@MainActor
public final class PresenceListener {
    public enum Update: Sendable {
        case snapshot([LiveAPI.Mac])
        case mac(LiveAPI.Mac)
        case connected(Bool)
    }

    private let signalRequest: @MainActor () async throws -> URLRequest
    private let fetchMacs: @MainActor () async throws -> [LiveAPI.Mac]
    private let makeSocket: @MainActor (URLRequest) -> any PresenceSocket
    private let clock: any Clock<Duration>
    /// Settings → Transport → Align Keepalives: the ping waits for the 10 s
    /// keepalive beat instead of 15 s after the pong.
    private let beat: KeepaliveBeat
    private let onUpdate: @MainActor (Update) -> Void
    private var task: Task<Void, Never>?
    private var socket: (any PresenceSocket)?
    private var refreshTask: Task<Void, Never>?
    private var pingTimer: Task<Void, Never>?
    private var helloTimer: Task<Void, Never>?
    private var generation: UInt64 = 0
    /// Failed sockets in a row. A `hello` only shows the server answered, not that the socket
    /// holds: one that says hello and drops at once keeps counting, so a hello-then-drop loop
    /// backs off instead of dialing every 2 s for ever. Cleared by a socket that held
    /// ``heldAfter`` past its hello, and by `start` (launch, `kick` on foreground or network).
    private var failures = 0
    /// When the current socket's `hello` came (on `clock`; nil before it and once its end was read).
    private var helloAt: ContinuousClock.Instant?
    /// `clock`'s now as `ContinuousClock` instants.
    private let instants: ClockInstants
    private var active = false
    /// Between a failure and its retry: no socket, only the timer (``dialing()``).
    private var retryWaiting = false
    /// The app is in the background (set by the coordinator). The socket stays (iOS
    /// suspends the app within seconds anyway, which ends it; during a locked-phone
    /// Chief call, the audio background mode, its frames redial the call's Mac link),
    /// but a failed socket's retries skip the HTTP Mac-list refresh: nobody sees the
    /// list, and the foreground's `kick` reconnects and the socket's hello brings it.
    var backgrounded = false
    /// Poll interval while the socket is down.
    static let pollInterval: Duration = .seconds(20)
    static let pingInterval: Duration = .seconds(15)
    static let pingTimeout: Duration = .seconds(5)
    static let helloTimeout: Duration = .seconds(10)
    /// How long a socket stays open past its hello before its end retries from the backoff's start.
    static let heldAfter: Duration = .seconds(20)

    public convenience init(api: LiveAPI, teamID: String, deviceID: String, clock: any Clock<Duration> = ContinuousClock(),
                onUpdate: @escaping @MainActor (Update) -> Void) {
        self.init(clock: clock,
                  signalRequest: { try await api.signalRequest(teamID: teamID, deviceID: deviceID) },
                  fetchMacs: { try await api.macs(teamID: teamID) },
                  makeSocket: { CmuxEgress.websocket(CmuxEgress.shared(site: "CmuxMobileLive.PresenceListener"), with: $0, site: "CmuxMobileLive.PresenceListener") }, onUpdate: onUpdate)
    }

    init(clock: any Clock<Duration>,
         beat: KeepaliveBeat = .live,
         signalRequest: @escaping @MainActor () async throws -> URLRequest,
         fetchMacs: @escaping @MainActor () async throws -> [LiveAPI.Mac],
         makeSocket: @escaping @MainActor (URLRequest) -> any PresenceSocket,
         onUpdate: @escaping @MainActor (Update) -> Void) {
        self.signalRequest = signalRequest
        self.fetchMacs = fetchMacs
        self.makeSocket = makeSocket
        self.clock = clock
        instants = ClockInstants(clock)
        self.beat = beat
        self.onUpdate = onUpdate
    }

    isolated deinit {
        task?.cancel()
        refreshTask?.cancel()
        pingTimer?.cancel()
        helloTimer?.cancel()
        socket?.cancel(with: .goingAway, reason: nil)
    }

    public func start() {
        guard !active else { return }
        active = true
        failures = 0
        helloAt = nil
        connect()
    }

    public func stop() {
        active = false
        cancelAttempt()
    }

    /// A running URLSession task does not prove the peer is alive. Foreground
    /// and network changes replace it immediately, including any retry backoff.
    public func kick() {
        stop()
        onUpdate(.connected(false))
        start()
    }

    /// A link started a dial to a Mac. Presence frames are how the phone hears that a Mac is back on
    /// signaling, and a dial whose offer went out before that is never answered: it runs to its 25 s
    /// timeout and a backoff step follows (a 70 s cut, 2026-12-12: connected 43 s after the network
    /// was back, the Mac reachable for 37 of them). So a socket waiting out a retry after a failure
    /// opens now instead: the Mac's return then arrives as a frame, and the link dials at once
    /// (``LinkMachine/Event/macSignaled``).
    ///
    /// Nothing else changes: a socket that is open or opening is left alone (a launch and a
    /// foreground start the socket and a dial together), a backgrounded listener stays quiet, and a
    /// retry that fails again goes on with the backoff it had. The extra attempts are one per dial
    /// start, so they follow the link's own backoff (1, 2, 4, 8, 15, 30 s) and stop when it connects.
    public func dialing() {
        guard active, !backgrounded, retryWaiting else { return }
        log.info("presence socket: retry now, a dial started")
        connect()
    }

    private func isCurrent(_ generation: UInt64) -> Bool {
        active && self.generation == generation
    }

    /// Invalidate first: canceled requests, receives and ping callbacks may still
    /// finish later. They must neither publish nor cancel the replacement socket.
    private func cancelAttempt() {
        generation &+= 1
        retryWaiting = false
        task?.cancel()
        task = nil
        refreshTask?.cancel()
        refreshTask = nil
        pingTimer?.cancel()
        pingTimer = nil
        helloTimer?.cancel()
        helloTimer = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
    }

    private func connect() {
        cancelAttempt()
        let generation = generation
        // Bounds opening the socket through its first presence snapshot, even
        // when the peer answers pings but never sends hello. Cleared by hello.
        helloTimer = timer(after: Self.helloTimeout, generation: generation) { listener in
            listener.failed(generation, reason: "hello timed out")
        }
        task = Task { [weak self, signalRequest] in
            do {
                let request = try await signalRequest()
                guard let self, self.isCurrent(generation) else { return }
                let socket = self.makeSocket(request)
                self.socket = socket
                socket.resume()
                self.ping(generation)
                self.receive(socket, generation: generation)
            } catch {
                self?.failed(generation, reason: String(describing: error))
            }
        }
    }

    private func receive(_ socket: any PresenceSocket, generation: UInt64) {
        task = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    let message = try await socket.receive()
                    guard let self, self.isCurrent(generation) else { return }
                    let data: Data = switch message {
                    case .string(let text): Data(text.utf8)
                    case .data(let bytes): bytes
                    @unknown default: Data()
                    }
                    switch SignalFrame.parse(data) {
                    case .hello(_, let macs):
                        self.helloTimer?.cancel()
                        self.helloTimer = nil
                        // Not `failures = 0`: the socket's end reads how long it held (`failed`).
                        if self.helloAt == nil { self.helloAt = self.instants.now() }
                        self.onUpdate(.connected(true))
                        guard self.isCurrent(generation) else { return }
                        self.onUpdate(.snapshot(macs))
                    case .presence(let mac):
                        self.onUpdate(.mac(mac))
                    case .error(let code, let message):
                        log.error("signal error \(code, privacy: .public): \(message, privacy: .public)")
                    case .other, nil:
                        break
                    }
                }
            } catch {
                self?.failed(generation, reason: String(describing: error))
            }
        }
    }

    private func ping(_ generation: UInt64) {
        guard isCurrent(generation), let socket else { return }
        // Only one ping is outstanding. Its deadline is replaced by the next
        // interval on pong; both are canceled by stop, kick or failure.
        pingTimer = timer(after: Self.pingTimeout, generation: generation) { listener in
            listener.failed(generation, reason: "ping timed out")
        }
        socket.sendPing { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.isCurrent(generation) else { return }
                self.pingTimer?.cancel()
                if let error {
                    self.failed(generation, reason: String(describing: error))
                } else {
                    let next = self.beat.delay(toNextBeatOf: KeepaliveBeat.period) ?? Self.pingInterval
                    self.pingTimer = self.timer(after: next, generation: generation) { listener in
                        listener.ping(generation)
                    }
                }
            }
        }
    }

    private func timer(after delay: Duration, generation: UInt64,
                       action: @escaping @MainActor (PresenceListener) -> Void) -> Task<Void, Never> {
        Task { [weak self, clock] in
            do { try await clock.sleep(for: delay) } catch { return }
            guard !Task.isCancelled, let self, self.isCurrent(generation) else { return }
            action(self)
        }
    }

    private func failed(_ generation: UInt64, reason: String) {
        guard isCurrent(generation) else { return }
        log.error("presence socket: \(reason, privacy: .public)")
        cancelAttempt()
        let recoveryGeneration = self.generation
        onUpdate(.connected(false))
        guard isCurrent(recoveryGeneration) else { return }
        // A socket that held past its hello proved the server: the backoff starts over.
        if let hello = helloAt, instants.now() - hello >= Self.heldAfter { failures = 0 }
        helloAt = nil
        failures += 1
        let delay: Duration = failures < 4 ? .seconds(1 << failures) : Self.pollInterval
        if backgrounded {
            task = timer(after: delay, generation: recoveryGeneration) { listener in
                listener.connect()
            }
            return
        }
        // Refresh and retry are independent: a slow HTTP response cannot hold
        // the socket in backoff. Both are canceled on stop/kick/next attempt.
        refreshTask = Task { [weak self, fetchMacs] in
            if let macs = try? await fetchMacs() {
                guard let self, self.isCurrent(recoveryGeneration) else { return }
                self.onUpdate(.snapshot(macs))
            }
        }
        retryWaiting = true
        task = timer(after: delay, generation: recoveryGeneration) { listener in
            listener.connect()
        }
    }
}
