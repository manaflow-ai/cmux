import Foundation
import Network
import Testing
@testable import CmuxNextRemoteLocalhost

/// The Cloud browser's egress switch (https://github.com/manaflow-ai/cmux/issues/76303): by default a Cloud browser
/// tab's localhost is the Cloud machine's and every other site connects from this Mac; the switch sends every site
/// from the machine, or every site (localhost too) from this Mac. These run the app's proxy itself: a fake machine
/// answers "cloud", a server on this Mac's loopback answers "local".
nonisolated struct CloudBrowserEgressTests {
    // MARK: The rule

    @Test func automaticSendsOnlyLoopbackToTheMachine() {
        for host in ["localhost", "app.localhost", "127.0.0.1", "[::1]", "::1"] {
            #expect(CloudBrowserEgress.automatic.leavesFromCloud(host: host), "\(host)")
        }
        for host in ["github.com", "127.0.0.1.nip.io", "10.0.0.2", ""] {
            #expect(!CloudBrowserEgress.automatic.leavesFromCloud(host: host), "\(host)")
        }
    }

    @Test func eachOverrideSendsEveryHostOneWay() {
        for host in ["localhost", "github.com", "127.0.0.1", ""] {
            #expect(CloudBrowserEgress.cloud.leavesFromCloud(host: host))
            #expect(!CloudBrowserEgress.local.leavesFromCloud(host: host))
        }
    }

    @Test func aClickSendsEverySiteFromTheOtherSide() {
        let localhost = URL(string: "http://localhost:3000/")
        let github = URL(string: "https://github.com/")
        #expect(CloudBrowserEgress.automatic.toggled(showing: localhost) == .local)
        #expect(CloudBrowserEgress.automatic.toggled(showing: github) == .cloud)
        #expect(CloudBrowserEgress.automatic.toggled(showing: nil) == .cloud)
        #expect(CloudBrowserEgress.cloud.toggled(showing: github) == .local)
        #expect(CloudBrowserEgress.local.toggled(showing: localhost) == .cloud)
    }

    @Test func eachChoiceRoutesTheProxy() {
        let opener = RecordingOpener()
        let automatic = CloudBrowserEgress.automatic.route(machineName: "m", opener: opener)
        #expect(automatic.destination(host: "localhost") == .machine)
        #expect(automatic.destination(host: "github.com") == .thisMac(loopback: false))
        let cloud = CloudBrowserEgress.cloud.route(machineName: "m", opener: opener)
        #expect(cloud.destination(host: "localhost") == .machine)
        #expect(cloud.destination(host: "github.com") == .machine)
        let local = CloudBrowserEgress.local.route(machineName: "m", opener: opener)
        #expect(local.destination(host: "localhost") == .thisMac(loopback: true))
        #expect(local.destination(host: "[::1]") == .thisMac(loopback: true))
        #expect(local.destination(host: "github.com") == .thisMac(loopback: false))
        // A plain machine route (an SSH machine's localhost) is unchanged.
        let plain = RemoteLocalhostProxy.Route(machineName: "m", opener: opener)
        #expect(plain.destination(host: "localhost") == .machine)
        #expect(plain.destination(host: "github.com") == .thisMac(loopback: false))
    }

    @Test func automaticNeverReachesThisMacsNetworks() {
        for text in ["10.1.2.3", "172.16.0.1", "172.31.255.1", "192.168.1.1", "169.254.169.254", "100.64.0.1", "100.64.0.210",
                     "198.18.0.1", "198.19.255.1", "192.0.0.1", "127.0.0.1", "0.0.0.0", "224.0.0.1"] {
            #expect(ProxyConnection.isPrivateNetwork(.ipv4(IPv4Address(text)!)), "\(text)")
        }
        for text in ["fe80::1", "fec0::1", "fd00::1", "fc12::1", "::1", "::ffff:192.168.1.1", "::ffff:0.1.2.3",
                     "::ffff:0:192.168.1.1", "64:ff9b::192.168.1.1", "64:ff9b::10.0.0.1", "64:ff9b:1::1",
                     "2002:c0a8:0101::1", "ff02::1"] {
            #expect(ProxyConnection.isPrivateNetwork(.ipv6(IPv6Address(text)!)), "\(text)")
        }
        for text in ["8.8.8.8", "172.32.0.1", "100.128.0.1", "192.169.0.1"] {
            #expect(!ProxyConnection.isPrivateNetwork(.ipv4(IPv4Address(text)!)), "\(text)")
        }
        #expect(!ProxyConnection.isPrivateNetwork(.ipv6(IPv6Address("2606:4700::1111")!)))
        // Unresolved names fail closed: only validated numeric IPs may be dialed directly.
        #expect(!ProxyConnection.isAddressAllowed(.name("example.com", nil), loopback: false, privateNetworks: false))
        #expect(!ProxyConnection.isAddressAllowed(.name("example.com", nil), loopback: false, privateNetworks: true))
        #expect(!ProxyConnection.isAddressAllowed(.name("localhost", nil), loopback: true, privateNetworks: true))
        // Loopback routes only allow actual loopback addresses, never 0.0.0.0 or private/metadata IPs.
        #expect(ProxyConnection.isAddressAllowed(.ipv4(IPv4Address("127.0.0.1")!), loopback: true, privateNetworks: false))
        #expect(ProxyConnection.isAddressAllowed(.ipv6(IPv6Address("::1")!), loopback: true, privateNetworks: false))
        #expect(!ProxyConnection.isAddressAllowed(.ipv4(IPv4Address("0.0.0.0")!), loopback: true, privateNetworks: true))
        #expect(!ProxyConnection.isAddressAllowed(.ipv4(IPv4Address("169.254.169.254")!), loopback: true, privateNetworks: true))
        #expect(!ProxyConnection.isAddressAllowed(.ipv4(IPv4Address("192.168.1.1")!), loopback: true, privateNetworks: false))
        let opener = RecordingOpener()
        #expect(!CloudBrowserEgress.automatic.route(machineName: "m", opener: opener).reachesPrivateNetworks)
        // The person chose this Mac: its network is theirs to reach.
        #expect(CloudBrowserEgress.local.route(machineName: "m", opener: opener).reachesPrivateNetworks)
        #expect(RemoteLocalhostProxy.Route(machineName: "m", opener: opener).reachesPrivateNetworks)
    }

    // MARK: Through the proxy

    @Test(.timeLimit(.minutes(1))) func automaticLoadsLocalhostFromTheMachine() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        let reply = try await harness.get("http://localhost:\(harness.localPort)/", egress: .automatic)
        #expect(reply.hasSuffix("cloud"))
        #expect(harness.opener.hosts == ["localhost"])
    }

    @Test(.timeLimit(.minutes(1))) func cloudLoadsLocalhostFromTheMachine() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        let reply = try await harness.get("http://localhost:\(harness.localPort)/", egress: .cloud)
        #expect(reply.hasSuffix("cloud"))
        #expect(harness.opener.hosts == ["localhost"])
    }

    @Test(.timeLimit(.minutes(1))) func cloudLoadsPublicSiteFromTheMachine() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        let reply = try await harness.get("http://example.com:80/", egress: .cloud)
        #expect(reply.hasSuffix("cloud"))
        #expect(harness.opener.hosts == ["example.com"])
    }

    @Test(.timeLimit(.minutes(1))) func localLoadsLocalhostFromThisMac() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        let reply = try await harness.get("http://localhost:\(harness.localPort)/", egress: .local)
        #expect(reply.hasSuffix("local"))
        #expect(harness.opener.hosts.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func automaticRefusesAPublicNameThatResolvesToThisMac() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        // Neither open nor closed ports get a TCP handshake: both return 403 before connecting (no port-scan oracle).
        let openReply = try await harness.get("http://rebind.example:\(harness.localPort)/", egress: .automatic)
        let closedReply = try await harness.get("http://rebind.example:1/", egress: .automatic)
        #expect(openReply.hasPrefix("HTTP/1.1 403"))
        #expect(closedReply.hasPrefix("HTTP/1.1 403"))
        #expect(harness.acceptedCount == 0)
        #expect(harness.opener.hosts.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func localStillRefusesAPublicNameThatResolvesToThisMac() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        let reply = try await harness.get("http://rebind.example:\(harness.localPort)/", egress: .local)
        #expect(reply.hasPrefix("HTTP/1.1 403"))
        #expect(harness.acceptedCount == 0)
        #expect(harness.opener.hosts.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func localNeverReachesTheProxyItself() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        let reply = try await harness.get("http://127.0.0.1:\(harness.proxyPort)/", egress: .local)
        #expect(reply.hasPrefix("HTTP/1.1 403"))
    }

    @Test(.timeLimit(.minutes(1))) func aRouteChangeEndsTheMachinesOpenConnections() async throws {
        let opener = RecordingOpener(holdsOpen: true)
        let proxy = RemoteLocalhostProxy()
        defer { proxy.stop() }
        let port = try await proxy.listen(for: "m", route: CloudBrowserEgress.automatic.route(machineName: "m", opener: opener))
        let client = try await Harness.connect(port: port)
        defer { client.cancel() }
        try await client.sendAll(Data("CONNECT localhost:3000 HTTP/1.1\r\nHost: localhost:3000\r\n\r\n".utf8))
        let established = try await Harness.read(client)
        #expect(established.hasPrefix("HTTP/1.1 200"))
        _ = try await proxy.listen(for: "m", route: CloudBrowserEgress.local.route(machineName: "m", opener: opener))
        #expect(proxy.dropConnections(for: "m") == 1)
        // The browser's side sees the tunnel end: a keep-alive made on the old route carries nothing more.
        let rest = try? await Harness.read(client)
        #expect(rest == nil || rest == "")
        #expect(proxy.dropConnections(for: "unknown") == 0)
    }

    @Test(.timeLimit(.minutes(1))) func closingAListenerEndsConnectionsAndRemovesItsRoute() async throws {
        let opener = RecordingOpener(holdsOpen: true)
        let proxy = RemoteLocalhostProxy()
        defer { proxy.stop() }
        let port = try await proxy.listen(for: "m-local", route: CloudBrowserEgress.cloud.route(machineName: "m", opener: opener))
        let client = try await Harness.connect(port: port)
        defer { client.cancel() }
        try await client.sendAll(Data("CONNECT localhost:3000 HTTP/1.1\r\nHost: localhost:3000\r\n\r\n".utf8))
        let established = try await Harness.read(client)
        #expect(established.hasPrefix("HTTP/1.1 200"))
        #expect(proxy.closeListener(for: "m-local") == 1)
        #expect(proxy.machinePorts["m-local"] == nil)
        #expect(proxy.route(forListenerPort: port) == nil)
        let rest = try? await Harness.read(client)
        #expect(rest == nil || rest == "")
    }

    @Test func emptyHostResolvesToNoAddresses() async {
        let resolver = DirectAddressResolver()
        #expect(await resolver.resolve(host: "", port: 80).isEmpty)
        #expect(await resolver.resolve(host: "[]", port: 80).isEmpty)
    }
}

// MARK: Fakes

/// True on the first call only.
private nonisolated final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func first() -> Bool { lock.withLock { defer { done = true }; return !done } }
}

/// A machine that answers every tunnel with a fixed "cloud" response, recording the hosts asked for.
private nonisolated final class RecordingOpener: LoopbackTunnelOpening, @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [String] = []
    private let holdsOpen: Bool

    init(holdsOpen: Bool = false) { self.holdsOpen = holdsOpen }

    var hosts: [String] { lock.withLock { asked } }

    func openTunnel(host: String, port: UInt16) async throws(LoopbackTunnelFailure) -> any LoopbackTunnel {
        lock.withLock { asked.append(host) }
        return FixedTunnel(reply: holdsOpen ? nil : Harness.response("cloud"))
    }
}

private nonisolated final class FixedTunnel: LoopbackTunnel, @unchecked Sendable {
    let events: AsyncStream<LoopbackTunnelEvent>
    private let continuation: AsyncStream<LoopbackTunnelEvent>.Continuation
    private let reply: Data?
    private let lock = NSLock()
    private var answered = false

    init(reply: Data?) {
        (events, continuation) = AsyncStream.makeStream()
        self.reply = reply
    }

    func write(_ data: Data) async throws {
        guard let reply, lock.withLock({ defer { answered = true }; return !answered }) else { return }
        continuation.yield(.data(reply))
        continuation.yield(.eof)
        continuation.yield(.closed(error: nil))
        continuation.finish()
    }

    func consumed(_ count: Int) {}
    func shutdownWrite() {}
    func close() {
        continuation.yield(.closed(error: nil))
        continuation.finish()
    }
}

/// Thread-safe counter for test listeners.
private nonisolated final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
}

/// The proxy's credential listener with a fake machine, and an HTTP server on this Mac's loopback. `rebind.example`
/// resolves to that loopback (DNS rebinding toward this Mac).
private nonisolated final class Harness: @unchecked Sendable {
    let proxy: RemoteLocalhostProxy
    let opener = RecordingOpener()
    let server: NWListener
    let localPort: UInt16
    let proxyPort: UInt16
    private let accepted = Counter()
    var acceptedCount: Int { accepted.value }

    static func response(_ body: String) -> Data {
        Data("HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)".utf8)
    }

    init() async throws {
        proxy = RemoteLocalhostProxy(directHost: { $0 == "rebind.example" ? .ipv4(.loopback) : NWEndpoint.Host($0) })
        proxyPort = try await proxy.start()
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let server = try NWListener(using: parameters)
        let accepted = self.accepted
        server.newConnectionHandler = { connection in
            accepted.bump()
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, _, _ in
                connection.send(content: Harness.response("local"), contentContext: .finalMessage, isComplete: true,
                                completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        localPort = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, any Error>) in
            let once = Once()
            server.stateUpdateHandler = { state in
                let result: Result<UInt16, any Error>? = switch state {
                case .ready: .success(server.port?.rawValue ?? 0)
                case .failed(let error): .failure(error)
                default: nil
                }
                guard let result, once.first() else { return }
                continuation.resume(with: result)
            }
            server.start(queue: .global())
        }
        self.server = server
    }

    func stop() {
        server.cancel()
        proxy.stop()
    }

    /// The whole reply to a proxy-form GET of `url` through a route with `egress`.
    func get(_ url: String, egress: CloudBrowserEgress) async throws -> String {
        let credential = proxy.credential(for: "machine", route: egress.route(machineName: "Cloud", opener: opener))
        let auth = Data("\(credential.username):\(credential.password)".utf8).base64EncodedString()
        let host = URL(string: url)?.host(percentEncoded: false) ?? ""
        let client = try await Self.connect(port: proxyPort)
        defer { client.cancel() }
        try await client.sendAll(Data("GET \(url) HTTP/1.1\r\nHost: \(host)\r\nProxy-Authorization: Basic \(auth)\r\n\r\n".utf8))
        var reply = ""
        // wakeup-allow: reads until the proxy closes the connection
        while let chunk = try? await Self.read(client), !chunk.isEmpty { reply += chunk }
        return reply
    }

    static func connect(port: UInt16) async throws -> NWConnection {
        let connection = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port) ?? .any, using: .tcp)
        guard await connection.ready(on: .global()) else { throw URLError(.cannotConnectToHost) }
        return connection
    }

    /// The next chunk as text; "" at the end of the stream.
    static func read(_ connection: NWConnection) async throws -> String {
        let (chunk, _) = try await connection.receiveChunk(max: 65_536)
        return chunk.map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}
