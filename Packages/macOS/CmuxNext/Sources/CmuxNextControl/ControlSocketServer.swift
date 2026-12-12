public import Foundation
import CmuxNextSettings
import Darwin
import CmuxNextWakeups
import CmuxNextCompat
import os

/// The app control socket: a Unix stream socket speaking the old app's
/// line protocol (one v2 JSON request per line, one JSON response line per
/// request, plus the v1 `ping` and `auth <password>` lines the CLI sends).
///
/// All socket IO runs on private dispatch queues and never on the main
/// thread. Each connection handles its requests in order on one task;
/// reads answer from the published snapshot and mutations go through the
/// router's bounded main-actor work queue. Per-connection inbound and
/// outbound buffers are capped, so a slow client only stalls itself.
///
/// Authorization follows the old `SocketControlMode` model: `cmuxOnly`
/// admits processes started inside this cmux (descended from this app or
/// from a process running one of `trustedExecutables`, the bundled cmux
/// binary that hosts every terminal) but not from `untrustedProcesses`, and
/// `automation` admits the same user. The socket file is always 0600.
public final class ControlSocketServer: Sendable {
    public struct Configuration: Sendable {
        public var path: String
        public var accessMode: ControlAccessMode
        /// Tightens and validates an existing parent as cmux's canonical state directory.
        public var protectStateDirectory: Bool
        /// Process whose descendants `.cmuxOnly` admits (default: this app).
        public var trustedAncestor: pid_t
        /// Executables whose processes' descendants `.cmuxOnly` also admits:
        /// the bundled `bin/cmux`, which runs the daemon and the terminal
        /// hosts that survive app and daemon restarts (real paths).
        public var trustedExecutables: Set<String>
        /// Processes the app started that `.cmuxOnly` refuses with all they start (the remote-layer helpers): asked
        /// on each check, so a pid the system hands out again after one exits is not refused.
        public var untrustedProcesses: @Sendable () -> Set<pid_t>
        /// Longest accepted request line.
        public var maxLineBytes: Int
        /// Parsed request lines that may wait per connection before reading pauses.
        public var maxQueuedLinesPerConnection: Int
        /// Unsent response bytes per connection before the client is dropped. One reply
        /// longer than this is answered with a `response_too_large` error instead.
        public var maxOutboxBytesPerConnection: Int
        /// A symlink to `path` kept at the socket's old name, for tools that
        /// still use it; made only where nothing is, removed on stop.
        public var compatibilityLink: String?

        public init(
            path: String,
            accessMode: ControlAccessMode,
            protectStateDirectory: Bool = false,
            trustedAncestor: pid_t = getpid(),
            trustedExecutables: Set<String> = [],
            untrustedProcesses: @escaping @Sendable () -> Set<pid_t> = { [] },
            maxLineBytes: Int = 4 << 20,
            maxQueuedLinesPerConnection: Int = 64,
            maxOutboxBytesPerConnection: Int = 8 << 20,
            compatibilityLink: String? = nil
        ) {
            self.path = path
            self.accessMode = accessMode
            self.protectStateDirectory = protectStateDirectory
            self.trustedAncestor = trustedAncestor
            self.trustedExecutables = trustedExecutables
            self.untrustedProcesses = untrustedProcesses
            self.maxLineBytes = maxLineBytes
            self.maxQueuedLinesPerConnection = maxQueuedLinesPerConnection
            self.maxOutboxBytesPerConnection = maxOutboxBytesPerConnection
            self.compatibilityLink = compatibilityLink
        }
    }

    public enum StartError: Error, Sendable, Equatable, CustomStringConvertible {
        case disabled
        case pathTooLong(String)
        /// Another live process owns the path. The server never steals it.
        case addressInUse(String)
        /// Something other than a socket, or another user's socket, is there.
        case pathOccupied(String)
        case system(call: String, errno: Int32)

        public var description: String {
            switch self {
            case .disabled: "the control socket is disabled (access mode off)"
            case .pathTooLong(let path): "socket path is too long: \(path)"
            case .addressInUse(let path): "another process is listening on \(path)"
            case .pathOccupied(let path): "\(path) exists and is not a stale socket owned by this user"
            case .system(let call, let code): "\(call) failed: \(String(cString: strerror(code)))"
            }
        }
    }

    private let baseConfiguration: Configuration
    public var configuration: Configuration {
        var configuration = baseConfiguration
        configuration.accessMode = state.withLock { $0.accessMode }
        return configuration
    }
    public let router: ControlRouter
    let acceptQueue = DispatchQueue(label: "com.cmuxterm.next.control.accept")
    let state: Mutex<ServerState>

    struct ServerState {
        var accessMode: ControlAccessMode
        var listener: (any DispatchSourceRead)?
        /// The listening socket that `listener` and `acceptWatch` read.
        var listenerHandle: ListenerDescriptor?
        /// The stall watch on the listening socket (``acceptWatchFired(_:)``), on its own queue; it never accepts.
        var acceptWatch: (any DispatchSourceRead)?
        var acceptWatchSuspended = false
        var socketIdentity: (dev: dev_t, ino: ino_t)?
        /// The `flock`ed owner lock beside the socket (``ownerLockPath(for:)``), held from start to stop.
        var ownerLock: Int32?
        /// Another live server's socket found at the path and left there (logged once, probed once).
        var leftAlone: (dev: dev_t, ino: ino_t)?
        /// Runs of the accept handler so far; the stall check compares two readings.
        var acceptRuns: UInt64 = 0
        /// While the listener is paused on an accept failure: when its retry is due (uptime nanoseconds).
        var retryDue: UInt64?
        /// A stall recovery queued on the accept queue that has not run yet (a blocked accept queue keeps it set).
        var recoveryQueued = false
        /// Stall faults seen; logged at 1, 2, 4, 8, ... so a stall that persists does not flood the log.
        var stallFaults: UInt64 = 0
        var connections: [ControlConnectionID: ControlConnection] = [:]
        var nextConnection: UInt64 = 1
        /// Spacing of accept retries while descriptors are exhausted.
        var acceptBackoff = Backoff(initial: .milliseconds(50), maximum: .seconds(2))
        var acceptSuspended = false
        /// Answers `auth.session.request` (cmux NIGHTLY only; ``setSessionConsent(_:)``).
        var sessionConsent: SessionConsentResponder?
    }

    /// `accept(2)`, replaceable in tests.
    typealias AcceptCall = @Sendable (Int32) -> Int32
    /// `bind(2)`; tests wrap it to act while the socket file is created.
    typealias BindCall = @Sendable (Int32, UnsafePointer<sockaddr>, socklen_t) -> Int32
    private let acceptCall: AcceptCall
    let bindCall: BindCall
    let acceptRetry = DemandTimer(owner: "ControlSocketServer.acceptRetry")
    /// The stall watch's queue: never the accept queue, so a blocked accept queue is still seen.
    let watchQueue = DispatchQueue(label: "com.cmuxterm.next.control.accept-watch")
    /// The stall watch's confirmation deadline (``acceptWatchFired(_:)``).
    let stallCheck = DemandTimer(owner: "ControlSocketServer.stallCheck")
    /// How long a waiting connection may see no run of the accept handler before the listener counts as stalled.
    let stallConfirmation: Duration
    /// Puts the socket file back when something deletes it (``ControlSocketPathWatch``).
    private let pathWatch = Mutex<[ControlSocketPathWatch]>([])

    public convenience init(configuration: Configuration, router: ControlRouter) {
        self.init(configuration: configuration, router: router, accept: { accept($0, nil, nil) })
    }

    init(configuration: Configuration, router: ControlRouter, accept: @escaping AcceptCall,
         bind: @escaping BindCall = { Darwin.bind($0, $1, $2) }, stallConfirmation: Duration = .seconds(1)) {
        self.baseConfiguration = configuration
        self.state = Mutex(ServerState(accessMode: configuration.accessMode))
        self.router = router
        self.acceptCall = accept
        self.bindCall = bind
        self.stallConfirmation = stallConfirmation
    }

    deinit {
        stop()
    }

    public var isRunning: Bool { state.withLock { $0.listener != nil } }

    /// Makes this socket answer `auth.session.request` with `responder`, ahead of the access mode, for
    /// connections accepted from now on (nil: the method is an unknown one again). Only cmux NIGHTLY sets
    /// one; ``SessionConsentResponder`` says who it asks the person about.
    public func setSessionConsent(_ responder: SessionConsentResponder?) {
        state.withLock { $0.sessionConsent = responder }
    }

    /// Open client connections.
    public var connectionCount: Int { state.withLock { $0.connections.count } }

    /// Binds and starts accepting. Throws instead of replacing a live socket: one that accepts, or one whose owner
    /// lock a live server holds (its backlog may be full, which a connect cannot tell from a dead socket).
    public func start() throws {
        guard configuration.accessMode != .off else { throw StartError.disabled }
        guard !isRunning else { return }
        let path = configuration.path
        try Self.makeStateDirectory(for: path, protectExisting: configuration.protectStateDirectory)
        let lock = try Self.takeOwnerLock(for: path)
        let listener: (source: any DispatchSourceRead, identity: (dev: dev_t, ino: ino_t)?, handle: ListenerDescriptor)
        do {
            // Holding the lock, no other server of this build serves the path: a refused socket there is stale.
            try Self.reclaimStalePath(path, ownerLockHeld: lock != nil)
            listener = try makeListener()
        } catch {
            if let lock { Self.releaseOwnerLock(lock, for: path) }
            throw error
        }
        let source = listener.source
        let watch = makeAcceptWatch(listener.handle)
        state.withLock {
            // Resumed before they are published: stop() may cancel them from another thread, and an inactive
            // source must never be cancelled or released.
            source.resume()
            watch.resume()
            $0.listener = source
            $0.listenerHandle = listener.handle
            $0.acceptWatch = watch
            $0.acceptWatchSuspended = false
            $0.socketIdentity = listener.identity
            $0.ownerLock = lock
            $0.leftAlone = nil
            $0.retryDue = nil
            $0.recoveryQueued = false
        }
        router.setTransportInfo(socketPath: path, accessMode: configuration.accessMode.rawValue)
        var watches = [
            ControlSocketPathWatch(path: path, queue: acceptQueue, isCurrent: { [weak self] info in self?.isCurrentEntry(info) ?? true }) { [weak self] in
                self?.restoreSocket() ?? true
            },
        ]
        if lock != nil {
            // A regular file: the watch follows the entry itself, so it costs nothing until the file goes.
            watches.append(ControlSocketPathWatch(path: Self.ownerLockPath(for: path), queue: acceptQueue,
                                                  isCurrent: { [weak self] info in self?.isOwnLockFile(info) ?? true }) { [weak self] in
                self?.renewOwnerLock() ?? true
            })
        }
        if let link = configuration.compatibilityLink {
            Self.makeLink(link, to: path)
            // The link yields to another app's live socket at its path: no /tmp watch for it.
            watches.append(ControlSocketPathWatch(path: link, queue: acceptQueue, yieldsToHeldPath: true) { Self.makeLink(link, to: path) })
        }
        // A stop() that ran meanwhile already emptied the watches: none is installed for a stopped server.
        let installed = pathWatch.withLock { current -> Bool in
            guard isRunning else { return false }
            current = watches
            return true
        }
        if installed { watches.forEach { $0.start() } }
    }

    /// A listening socket bound at the configured path, its read source not yet resumed, the
    /// socket file's identity, and the listening descriptor.
    func makeListener() throws -> (source: any DispatchSourceRead, identity: (dev: dev_t, ino: ino_t)?, handle: ListenerDescriptor) {
        let path = configuration.path
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw StartError.system(call: "socket", errno: errno) }
        var shouldClose = true
        defer { if shouldClose { close(descriptor) } }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)

        let capacity = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        guard path.utf8.count < capacity else { throw StartError.pathTooLong(path) }
        try bindSocket(descriptor, at: path, mode: configuration.accessMode.filePermissions, capacity: capacity)
        guard listen(descriptor, 64) == 0 else {
            let code = errno
            unlink(path)
            throw StartError.system(call: "listen", errno: code)
        }
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)

        var info = stat()
        let identity = lstat(path, &info) == 0 ? (dev: info.st_dev, ino: info.st_ino) : nil
        let handle = ListenerDescriptor(descriptor)
        let source = makeReadSource(handle)
        shouldClose = false
        return (source, identity, handle)
    }

    /// Closes the listener and every connection, then binds the socket again
    /// at the same path and mode (Restart CLI Listener). Throws what
    /// ``start()`` throws, leaving the server stopped.
    public func restart() throws {
        stop()
        try start()
    }

    /// Rebinds with the newly selected access mode. Turning it off only closes the listener.
    func restart(accessMode: ControlAccessMode) throws {
        stop()
        state.withLock { $0.accessMode = accessMode }
        if accessMode != .off { try start() }
    }

    /// Stops accepting, closes every connection, and removes the socket file
    /// if it is still the one this server created.
    public func stop() {
        acceptRetry.cancel()
        stallCheck.cancel()
        pathWatch.withLock { watches in
            watches.forEach { $0.stop() }
            watches = []
        }
        let (listener, watch, identity, connections, lock) = state.withLock { state in
            let result = (state.listener, state.acceptWatch, state.socketIdentity, Array(state.connections.values), state.ownerLock)
            // A suspended source never runs its cancel handler (the listener fd would leak).
            if state.acceptSuspended { state.listener?.resume() }
            if state.acceptWatchSuspended { state.acceptWatch?.resume() }
            state.acceptSuspended = false
            state.acceptWatchSuspended = false
            state.listener = nil
            state.listenerHandle = nil
            state.acceptWatch = nil
            state.socketIdentity = nil
            state.ownerLock = nil
            state.leftAlone = nil
            state.retryDue = nil
            state.recoveryQueued = false
            state.connections = [:]
            return result
        }
        guard listener != nil || !connections.isEmpty || lock != nil else { return }
        listener?.cancel()
        watch?.cancel()
        connections.forEach { $0.close() }
        Self.unlinkIfOwn(configuration.path, identity)
        // After the socket file: a server that takes the lock next finds the path free.
        if let lock { Self.releaseOwnerLock(lock, for: configuration.path) }
        if let link = configuration.compatibilityLink { Self.unlinkLink(link, to: configuration.path) }
    }

    // MARK: - Accepting

    /// Accepts every waiting connection. The listener is non-blocking and
    /// its read source level-triggered, so each exit path either drained
    /// the backlog (EAGAIN: wait for readiness) or stops the source: a
    /// failure that leaves the connection queued (EMFILE, ENFILE, ENOBUFS,
    /// ENOMEM) suspends it and resumes after a capped backoff; retrying at
    /// once would spin at 100% CPU until descriptors free up.
    func acceptPending(listener: ListenerDescriptor) {
        let current = state.withLock { state in
            guard state.listenerHandle === listener else { return false }
            state.acceptRuns &+= 1
            return true
        }
        guard current else { return }
        // wakeup-allow: drains the accept backlog; EAGAIN returns (readiness), other failures pause with Backoff
        while true {
            let client = acceptCall(listener.value)
            if client < 0 {
                switch errno {
                case EINTR, ECONNABORTED, EPROTO:
                    continue // this connection is gone; try the next one
                case EAGAIN:
                    return // backlog drained; the source fires on the next one
                case let code:
                    pauseAccepting(errno: code, listener: listener)
                    return
                }
            }
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)
            var noSigPipe: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) | O_NONBLOCK)
            let peer = Self.peer(of: client)
            let limits = ControlConnection.Limits(
                maxLineBytes: baseConfiguration.maxLineBytes,
                maxQueuedLines: baseConfiguration.maxQueuedLinesPerConnection,
                maxOutboxBytes: baseConfiguration.maxOutboxBytesPerConnection
            )
            let accepted = state.withLock { state -> (ControlConnection, ControlAccessMode, SessionConsentResponder?)? in
                // A callback from the previous listener must not register a connection
                // after a restart retired that listener and closed its clients.
                guard state.listenerHandle === listener else { return nil }
                state.acceptBackoff.reset()
                state.acceptRuns &+= 1
                let id = ControlConnectionID(rawValue: state.nextConnection)
                state.nextConnection += 1
                let connection = ControlConnection(id: id, descriptor: client, limits: limits)
                connection.onClosed = { [weak self] in
                    _ = self?.state.withLock { $0.connections.removeValue(forKey: id) }
                    // A confirmation still waiting for this client ends now.
                    ControlConnectionClosures.shared.closed(id)
                }
                state.connections[id] = connection
                return (connection, state.accessMode, state.sessionConsent)
            }
            guard let (connection, accessMode, consent) = accepted else {
                close(client)
                return
            }
            let id = connection.id
            var configuration = baseConfiguration
            configuration.accessMode = accessMode
            let authorizer = ControlAuthorizer(configuration: configuration, peer: peer, consent: consent)
            let router = self.router
            connection.start { lines in
                var authorizer = authorizer
                for await line in lines {
                    if let request = authorizer.eventStreamRequest(line) {
                        // A stream owns the connection until the client hangs up.
                        await router.streamEvents(request, emit: { connection.send($0) }, hangup: { await connection.hangup() })
                        break
                    }
                    let (response, keepOpen) = await authorizer.respond(to: line, router: router, connection: id)
                    if let response { connection.send(Self.fitting(response, request: line, limit: limits.maxOutboxBytes)) }
                    connection.lineConsumed()
                    if !keepOpen { break }
                }
                connection.close()
            }
        }
    }

    /// `response`, or, when that one line alone is longer than the outbox cap, a `response_too_large` error for the
    /// same request that names the cap. Such a line could never be sent: the connection would drop it by closing, and
    /// the client would read only EOF, with nothing saying why. A client that stops reading is still disconnected once
    /// its unsent replies pass the cap (`ControlConnection.send`).
    static func fitting(_ response: String, request: String, limit: Int) -> String {
        let bytes = response.utf8.count + 1
        guard bytes > limit else { return response }
        let line = ControlAuthorizer.unwrapEnvelopes(request.trimmingCharacters(in: .whitespacesAndNewlines))
        let id = try? ControlWire.decode(line).get().id
        let error = ControlError(
            code: "response_too_large",
            message: ControlStrings.format("control.error.responseTooLarge",
                                           "Response of %1$lld bytes is over the %2$lld-byte limit for one reply; ask for less", bytes, limit),
            data: ["bytes": JSONValue(bytes), "limit": JSONValue(limit)]
        )
        return ControlWire.encode(id: id, error: error)
    }

    struct Peer: Sendable {
        var pid: pid_t?
        var uid: uid_t?
        /// The uid and audit token `auth.session.request` checks.
        var consent: SessionConsentPeer?
    }

    static func peer(of descriptor: Int32) -> Peer {
        var uid: uid_t = 0
        var gid: gid_t = 0
        let hasUID = getpeereid(descriptor, &uid, &gid) == 0
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        let hasPID = getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0
        return Peer(pid: hasPID ? pid : nil, uid: hasUID ? uid : nil, consent: SessionConsentPeer(connection: descriptor))
    }
}

let controlSocketLog = Logger(subsystem: "com.cmuxterm.app.next", category: "control-socket")
