import Foundation
import CmuxNextWakeups
import Network
import CmuxNextCompat
import os

/// The in-process HTTP proxy that remote-localhost browser stores use
/// (plans/cmux-next/remote-localhost.md section 5).
///
/// Each machine gets its own listener on a random 127.0.0.1 port
/// (`listen(for:route:)`), which is the port its Chromium store's proxy
/// setting names. A connection there is accepted only from this process or
/// its children (`PeerProcess`: the Chromium helpers), because Chrome-style
/// CEF never asks the embedder for proxy credentials. Requests must be in
/// proxy form (CONNECT or absolute URL), which a page cannot produce.
///
/// `start` opens one more listener for clients that authenticate with a
/// route credential instead (a random user name per machine, one per-launch
/// secret); anything else gets `407`.
///
/// Loopback destinations open a tunnel to the route's machine. Every other
/// destination connects directly from this Mac, and a connection whose peer
/// is this Mac's loopback is refused (DNS rebinding toward this Mac). A Cloud
/// browser's route can send every host to the machine or every host, its
/// localhost too, from this Mac (`CloudBrowserEgress`).
public final class RemoteLocalhostProxy: Sendable {
    /// One machine a browser store routes to.
    public struct Route: Sendable {
        public var machineName: String
        public var opener: any LoopbackTunnelOpening
        /// Whether non-loopback proxy targets may connect from this Mac.
        public var allowsDirectDestinations: Bool
        /// Whether every target, not only loopback, opens a tunnel to the machine (the Cloud's browser): the
        /// machine resolves the name and connects, and this Mac never does.
        public var tunnelsEveryHost: Bool
        /// Whether a loopback name the page used outright (`localhost`, `127.x`, `::1`) connects to this Mac's
        /// loopback instead of the machine's (a Cloud browser switched to this Mac, ``CloudBrowserEgress/local``).
        /// A public name that resolves to this Mac's loopback is still refused (DNS rebinding).
        public var loopbackFromThisMac: Bool
        /// Whether a direct connection may reach this Mac's private networks (LAN, link-local, Tailscale). False for
        /// a Cloud browser's default route, whose localhost pages are served by the Cloud machine.
        public var reachesPrivateNetworks: Bool

        public init(
            machineName: String,
            opener: any LoopbackTunnelOpening,
            allowsDirectDestinations: Bool = true,
            tunnelsEveryHost: Bool = false,
            loopbackFromThisMac: Bool = false,
            reachesPrivateNetworks: Bool = true
        ) {
            self.machineName = machineName
            self.opener = opener
            self.allowsDirectDestinations = allowsDirectDestinations
            self.tunnelsEveryHost = tunnelsEveryHost
            self.loopbackFromThisMac = loopbackFromThisMac
            self.reachesPrivateNetworks = reachesPrivateNetworks
        }

        /// Where a proxy target with literal host `host` goes.
        public enum Destination: Sendable, Equatable {
            /// A tunnel to the route's machine.
            case machine
            /// A connection from this Mac; `loopback`: to this Mac's own loopback, which the page named outright.
            case thisMac(loopback: Bool)
            /// Refused (`403`).
            case refused
        }

        public func destination(host: String) -> Destination {
            let loopback = LoopbackHost(host).isLoopback
            if tunnelsEveryHost || (loopback && !loopbackFromThisMac) { return .machine }
            guard allowsDirectDestinations else { return .refused }
            return .thisMac(loopback: loopback)
        }
    }

    /// Counters for `debug.remote-localhost`.
    public struct Stats: Sendable, Equatable {
        public var accepted = 0
        public var unauthorized = 0
        public var tunnels = 0
        public var direct = 0
        public var refusedLocal = 0
        public var failures = 0
        public var open = 0
    }

    public enum StartError: Error, Sendable {
        case listener(String)
    }

    private struct State {
        var listener: NWListener?
        var port: UInt16?
        /// Route by user name.
        var routes: [String: Route] = [:]
        /// User name by machine key (stable for the launch).
        var usernames: [String: String] = [:]
        /// Per-machine listeners, by machine key, and their routes by port.
        var machineListeners: [String: (listener: NWListener, port: UInt16)] = [:]
        var routesByPort: [UInt16: Route] = [:]
        /// Latest externally owned route generation by machine key.
        var routeVersions: [String: RouteVersion] = [:]
        var stats = Stats()
        /// Open browser connections by the listener port they came in on, so a route change can end them
        /// (``dropConnections(for:)``).
        var live: [UInt16: [ObjectIdentifier: NWConnection]] = [:]
        /// Recent outcomes, newest last (`debug.remote-localhost`).
        var events: [String] = []
    }

    private struct RouteVersion: Comparable {
        var incarnation: UInt64
        var generation: UInt64

        static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.incarnation == rhs.incarnation
                ? lhs.generation < rhs.generation
                : lhs.incarnation < rhs.incarnation
        }
    }

    private let state = Mutex(State())
    private let secret: String
    let queue = DispatchQueue(label: "com.cmuxterm.next.remote-localhost", qos: .userInitiated)
    /// The trust scans of this proxy's machine listeners (``PeerScan``).
    let peerScan = PeerScan()
    let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "remote-localhost")
    /// Open connections, capped so a flood cannot exhaust descriptors.
    static let maxConnections = 256

    /// Resolves a direct destination to numeric IP endpoints before any TCP handshake opens
    /// (`DirectAddressResolver`); tests inject a resolver for DNS rebinding.
    let resolveDirect: @Sendable (String, UInt16) async -> [NWEndpoint.Host]

    public convenience init(secret: String = ProxyCredential.randomToken(bytes: 32)) {
        let resolver = DirectAddressResolver()
        self.init(secret: secret, directResolver: { await resolver.resolve(host: $0, port: $1) })
    }

    convenience init(secret: String = ProxyCredential.randomToken(bytes: 32), directHost: @escaping @Sendable (String) -> NWEndpoint.Host) {
        let resolver = DirectAddressResolver()
        self.init(secret: secret, directResolver: { host, port in
            switch directHost(host) {
            case .ipv4(let v4): [.ipv4(v4)]
            case .ipv6(let v6): [.ipv6(v6)]
            case .name(let mapped, _): await resolver.resolve(host: mapped, port: port)
            @unknown default: []
            }
        })
    }

    init(secret: String = ProxyCredential.randomToken(bytes: 32),
         directResolver: @escaping @Sendable (String, UInt16) async -> [NWEndpoint.Host]) {
        self.secret = secret
        self.resolveDirect = directResolver
    }

    /// The listening port once `start` returned.
    public var port: UInt16? { state.withLock(\.port) }

    public var stats: Stats { state.withLock(\.stats) }

    /// The last 32 connection outcomes (no credentials, no payload).
    public var recentEvents: [String] { state.withLock(\.events) }

    func note(_ event: String) {
        state.withLock { state in
            state.events.append(event)
            if state.events.count > 32 { state.events.removeFirst(state.events.count - 32) }
        }
    }

    /// Binds the credential listener on a random 127.0.0.1 port
    /// (idempotent) and returns it.
    public func start() async throws(StartError) -> UInt16 {
        if let port { return port }
        let (listener, port) = try await bind(route: nil)
        state.withLock { state in
            state.listener = listener
            state.port = port
        }
        logger.info("remote-localhost proxy on 127.0.0.1:\(port)")
        return port
    }

    /// The port of `machine`'s own listener, bound on first use; the
    /// route's opener is replaced on every call.
    public func listen(for machine: String, route: Route) async throws(StartError) -> UInt16 {
        try await listen(for: machine, version: nil, route: route)
    }

    /// The peer-checked listener for a versioned external route. A delayed
    /// older answer returns the listener but never replaces its newer opener.
    public func listen(
        for machine: String,
        incarnation: UInt64,
        generation: UInt64,
        route: Route
    ) async throws(StartError) -> UInt16 {
        try await listen(
            for: machine,
            version: RouteVersion(incarnation: incarnation, generation: generation),
            route: route
        )
    }

    private func listen(for machine: String, version: RouteVersion?, route: Route) async throws(StartError) -> UInt16 {
        let existing: UInt16? = state.withLock { state in
            guard let port = state.machineListeners[machine]?.port else { return nil }
            let current = state.routeVersions[machine]
            if Self.shouldInstall(version, over: current) {
                state.routesByPort[port] = route
                if let version { state.routeVersions[machine] = version }
            }
            return port
        }
        if let existing { return existing }
        let (listener, port) = try await bind(route: route)
        let winner: UInt16 = state.withLock { state in
            if let existing = state.machineListeners[machine]?.port {
                let current = state.routeVersions[machine]
                if Self.shouldInstall(version, over: current) {
                    state.routesByPort[existing] = route
                    if let version { state.routeVersions[machine] = version }
                }
                return existing
            }
            state.machineListeners[machine] = (listener, port)
            state.routesByPort[port] = route
            if let version { state.routeVersions[machine] = version }
            return port
        }
        if winner != port { listener.cancel() }
        logger.info("remote-localhost proxy for \(route.machineName, privacy: .public) on 127.0.0.1:\(winner)")
        return winner
    }

    private static func shouldInstall(_ version: RouteVersion?, over current: RouteVersion?) -> Bool {
        guard let version, let current else { return true }
        return version >= current
    }

    /// Machine listener ports by machine key (`debug.remote-localhost`).
    public var machinePorts: [String: UInt16] { state.withLock { $0.machineListeners.mapValues(\.port) } }

    /// The route of a machine listener's port, nil for the credential listener.
    func route(forListenerPort port: UInt16) -> Route? {
        state.withLock { $0.routesByPort[port] }
    }

    private func bind(route: Route?) async throws(StartError) -> (NWListener, UInt16) {
        let parameters = NWParameters.tcp
        parameters.acceptLocalOnly = true
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw .listener(String(describing: error))
        }
        let machine = route != nil
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            guard let self, let port = listener?.port?.rawValue else {
                connection.cancel()
                return
            }
            self.accept(connection, localPort: port, machineListener: machine)
        }
        let result: Result<UInt16, StartError> = await withCheckedContinuation { continuation in
            let resumed = Mutex(false)
            listener.stateUpdateHandler = { update in
                let outcome: Result<UInt16, StartError>?
                switch update {
                case .ready: outcome = listener.port.map { .success($0.rawValue) } ?? .failure(.listener("no port"))
                case .failed(let error): outcome = .failure(.listener(String(describing: error)))
                case .cancelled: outcome = .failure(.listener("cancelled"))
                default: outcome = nil
                }
                guard let outcome, resumed.withLock({ done in defer { done = true }; return !done }) else { return }
                continuation.resume(returning: outcome)
            }
            listener.start(queue: queue)
        }
        switch result {
        case .success(let port):
            return (listener, port)
        case .failure(let error):
            listener.cancel()
            throw error
        }
    }

    /// The credential of `machine`'s route, created on first use and
    /// replaced (same user name) when the opener changes.
    public func credential(for machine: String, route: Route) -> ProxyCredential {
        let username: String = state.withLock { state in
            let username = state.usernames[machine] ?? ProxyCredential.randomToken(bytes: 16)
            state.usernames[machine] = username
            state.routes[username] = route
            return username
        }
        return ProxyCredential(username: username, password: secret)
    }

    public func stop() {
        let listeners: [NWListener] = state.withLock { state in
            defer {
                state.listener = nil
                state.port = nil
                state.machineListeners.removeAll()
                state.routesByPort.removeAll()
                state.routeVersions.removeAll()
            }
            return [state.listener].compactMap(\.self) + state.machineListeners.values.map(\.listener)
        }
        for listener in listeners { listener.cancel() }
    }

    /// Whether `port` is one of this proxy's own listeners, which a page never reaches through the proxy.
    func isOwnListener(port: UInt16) -> Bool {
        state.withLock { state in state.port == port || state.routesByPort[port] != nil }
    }

    /// Ends every open browser connection of `machine`'s listener: after its route changed
    /// (``CloudBrowserEgress``), a tunnel or keep-alive connection Chromium opened before must not keep carrying
    /// requests the old way. Chromium opens new ones, which take the new route. Returns how many ended.
    @discardableResult
    public func dropConnections(for machine: String) -> Int {
        let open: [NWConnection] = state.withLock { state in
            guard let port = state.machineListeners[machine]?.port else { return [] }
            return state.live[port].map { Array($0.values) } ?? []
        }
        for connection in open { connection.cancel() }
        if !open.isEmpty { note("dropped \(open.count) connections of \(machine) for a route change") }
        return open.count
    }

    /// Closes `machine`'s listener, removes its route and ends every open browser connection on it.
    /// Used when a Cloud browser switches to a different store key (`CloudBrowserEgress`), so the old
    /// store's listener cannot keep serving Service Workers or stray contexts under the old route.
    @discardableResult
    public func closeListener(for machine: String) -> Int {
        let (listener, open): (NWListener?, [NWConnection]) = state.withLock { state in
            guard let entry = state.machineListeners.removeValue(forKey: machine) else { return (nil, []) }
            state.routesByPort.removeValue(forKey: entry.port)
            state.routeVersions.removeValue(forKey: machine)
            let connections = state.live[entry.port].map { Array($0.values) } ?? []
            return (entry.listener, connections)
        }
        listener?.cancel()
        for connection in open { connection.cancel() }
        if listener != nil {
            note("closed listener of \(machine) (\(open.count) connections dropped) for a store switch")
        }
        return open.count
    }

    // MARK: Connections

    private func accept(_ connection: NWConnection, localPort: UInt16, machineListener: Bool) {
        let admitted = state.withLock { state -> Bool in
            guard state.stats.open < Self.maxConnections else { return false }
            state.stats.open += 1
            state.stats.accepted += 1
            state.live[localPort, default: [:]][ObjectIdentifier(connection)] = connection
            return true
        }
        guard admitted else {
            connection.cancel()
            return
        }
        ProxyConnection(client: connection, proxy: self, localPort: localPort, machineListener: machineListener).start()
    }

    func connectionEnded(_ connection: NWConnection, localPort: UInt16) {
        state.withLock { state in
            state.stats.open -= 1
            state.live[localPort]?.removeValue(forKey: ObjectIdentifier(connection))
            if state.live[localPort]?.isEmpty == true { state.live.removeValue(forKey: localPort) }
        }
    }

    func count(_ keyPath: WritableKeyPath<Stats, Int>) {
        state.withLock { $0.stats[keyPath: keyPath] += 1 }
    }

    /// The route whose credential is `authorization` (a `Basic` value).
    func route(forAuthorization authorization: String?) -> Route? {
        guard let authorization, authorization.hasPrefix("Basic "),
              let decoded = Data(base64Encoded: String(authorization.dropFirst(6))),
              let text = String(data: decoded, encoding: .utf8),
              let colon = text.firstIndex(of: ":") else { return nil }
        let username = String(text[..<colon]), password = String(text[text.index(after: colon)...])
        guard ProxyCredential.constantTimeEqual(password, secret) else { return nil }
        return state.withLock { $0.routes[username] }
    }
}
