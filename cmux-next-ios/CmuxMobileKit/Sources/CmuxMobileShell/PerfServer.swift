// DEBUG and Demo builds only: the performance dashboard's server (Settings > Developer > Performance).
#if os(iOS) && DEBUG
import Foundation
import Network

/// A small HTTP server inside the app, for the performance dashboard a Mac's browser opens while
/// the phone is used. It exists only in DEBUG and Demo builds, and listens only while the person
/// has the Performance Monitor on and the app is in front.
///
/// What it guards (SECURITY.md, "The performance dashboard"):
/// - A peer must have a private address: the same Wi-Fi, a tailnet, the cable to the Mac, or the
///   phone itself. Any other peer is closed before a byte is read.
/// - A GET answers numbers the monitor measured (CPU, memory, frames, counts) and the bench's
///   own fake rows' ids; never a workspace, a title, a chat or an account.
/// - A request must name the phone as its `Host` by an address (or `localhost`, a `.local`, tailnet
///   or one-word name): a page of another site that points its own name at the phone (DNS
///   rebinding) names that site and is refused.
/// - A POST (start or stop the stress bench) needs the `X-Cmux-Perf` header, which a page of
///   another site cannot send without a preflight this server never answers, and an `Origin`, when
///   sent, that is this server's own.
/// - A request is at most 16 KiB, and one connection answers one request.
final class PerfServer: @unchecked Sendable {
    struct Request: Sendable {
        var method: String
        var path: String
        var query: [String: String]
    }

    enum Reply: Sendable {
        case json(Data)
        /// Encoded on the server's queue, off the main thread.
        case encode(@Sendable () -> Data)
        case html(String)
        case status(Int, String)
    }

    static let firstPort: UInt16 = 17355
    static let portTries: UInt16 = 5
    static let controlHeader = "x-cmux-perf"

    private let queue = DispatchQueue(label: "dev.cmux.mobile.perf-server")
    private let handler: @MainActor @Sendable (Request) async -> Reply
    private let onPort: @MainActor @Sendable (UInt16?) -> Void
    // On `queue`.
    private var listener: NWListener?
    private var wanted = false
    /// The port last listened on, and when it stopped (nil while it listens).
    private var held: (port: UInt16, until: ContinuousClock.Instant?)?

    /// `handler` answers one request on the main actor; `onPort` says where the server listens
    /// (nil: stopped, or no port of its range was free).
    init(handler: @escaping @MainActor @Sendable (Request) async -> Reply, onPort: @escaping @MainActor @Sendable (UInt16?) -> Void) {
        self.handler = handler
        self.onPort = onPort
    }

    func start() {
        queue.async { [self] in
            wanted = true
            guard listener == nil else { return }
            listen(on: Self.firstPort)
        }
    }

    func stop() {
        queue.async { [self] in
            wanted = false
            listener?.cancel()
            listener = nil
            if let held { self.held = (held.port, .now) }
            report(nil)
        }
    }

    private func report(_ port: UInt16?) {
        let onPort = onPort
        Task { @MainActor in onPort(port) }
    }

    private func listen(on port: UInt16) {
        guard wanted, port < Self.firstPort + Self.portTries, let endpoint = NWEndpoint.Port(rawValue: port) else {
            report(nil)
            return
        }
        let parameters = NWParameters.tcp
        // Never over the cellular interface: a carrier's network is not the person's own.
        parameters.prohibitedInterfaceTypes = [.cellular]
        // A first bind never asks for address reuse, so no other app shares the port; one already
        // on it sends this to the next. A port this server listened on in the last minute (the app
        // went to the background and came back) is bound again with reuse: its own closed
        // connections would otherwise hold it for half a minute and move the dashboard's address.
        if let held, held.port == port, let until = held.until, ContinuousClock.now - until < .seconds(60) {
            parameters.allowLocalEndpointReuse = true
        }
        guard let listener = try? NWListener(using: parameters, on: endpoint) else {
            listen(on: port + 1)
            return
        }
        self.listener = listener
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.listener === listener else { return }
            switch state {
            case .ready:
                held = (port, nil)
                report(port)
            case .failed:
                // The port is taken (another build of the app has it): the next one.
                listener.cancel()
                self.listener = nil
                if held?.port == port { held = (port, .now) }
                listen(on: port + 1)
            case .cancelled:
                self.listener = nil
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            guard Self.isPrivate(connection.endpoint) else { return connection.cancel() }
            connection.start(queue: queue)
            read(connection, buffer: Data())
        }
        listener.start(queue: queue)
    }

    // MARK: One request

    /// A connection carried into the handler's task; only `queue` touches it.
    private struct Held: @unchecked Sendable {
        let connection: NWConnection
    }

    private static let requestLimit = 16 * 1024

    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.requestLimit) { [weak self] data, _, done, error in
            guard let self, error == nil else { return connection.cancel() }
            var buffer = buffer
            if let data { buffer.append(data) }
            guard buffer.count <= Self.requestLimit else { return connection.cancel() }
            // The dashboard's requests have no body worth reading: the head is the request.
            guard let end = buffer.range(of: Data([0x0D, 0x0A, 0x0D, 0x0A])) else {
                return done ? connection.cancel() : read(connection, buffer: buffer)
            }
            answer(connection, head: String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self))
        }
    }

    private func answer(_ connection: NWConnection, head: String) {
        let lines = head.split(separator: "\r\n", omittingEmptySubsequences: false)
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count >= 2 else { return send(connection, .status(400, "bad request")) }
        let method = String(parts[0])
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard method == "GET" || (method == "POST" && headers[Self.controlHeader] != nil) else {
            return send(connection, .status(method == "POST" ? 403 : 405, "refused"))
        }
        // A rebinding page names its own site as the host; a page of another site says so in `Origin`.
        guard let host = headers["host"]?.lowercased(), Self.isOwnName(host) else {
            return send(connection, .status(403, "refused"))
        }
        if method == "POST", let origin = headers["origin"]?.lowercased(), origin != "http://\(host)" {
            return send(connection, .status(403, "refused"))
        }
        let target = String(parts[1])
        let components = URLComponents(string: target)
        var query: [String: String] = [:]
        for item in components?.queryItems ?? [] { query[item.name] = item.value ?? "" }
        let request = Request(method: method, path: components?.path ?? target, query: query)
        let handler = handler
        let held = Held(connection: connection)
        Task { [weak self] in
            let reply = await handler(request)
            guard let self else { return held.connection.cancel() }
            queue.async { self.send(held.connection, reply) }
        }
    }

    private func send(_ connection: NWConnection, _ reply: Reply) {
        let status: Int
        let type: String
        let body: Data
        switch reply {
        case let .json(data): (status, type, body) = (200, "application/json", data)
        case let .encode(make): (status, type, body) = (200, "application/json", make())
        case let .html(text): (status, type, body) = (200, "text/html; charset=utf-8", Data(text.utf8))
        case let .status(code, text): (status, type, body) = (code, "text/plain; charset=utf-8", Data(text.utf8))
        }
        let reason = status == 200 ? "OK" : "Error"
        let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n"
            + "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
    }

    /// Whether a `Host` header (lowercased) names this phone and not a site: an address, or a
    /// name no site's DNS can point here (`localhost`, one word, `.local`, a tailnet's `.ts.net`).
    static func isOwnName(_ host: String) -> Bool {
        if host.hasPrefix("[") {
            guard let end = host.firstIndex(of: "]") else { return false }
            return IPv6Address(String(host[host.index(after: host.startIndex)..<end])) != nil
        }
        let name = host.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        guard !name.isEmpty else { return false }
        if IPv4Address(name) != nil { return true }
        // Only letters, digits and hyphens between dots: a name, nothing else.
        guard name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == ".") }) else { return false }
        return !name.contains(".") || name.hasSuffix(".local") || name.hasSuffix(".ts.net")
    }

    // MARK: Peers

    /// Whether the peer's address is private: loopback, link-local, a home or office network
    /// (RFC 1918), a carrier-grade or tailnet range (100.64.0.0/10), or their IPv6 kin
    /// (fc00::/7, fe80::/10, an IPv4-mapped one of the above).
    static func isPrivate(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        switch host {
        case let .ipv4(address): return isPrivate(v4: [UInt8](address.rawValue))
        case let .ipv6(address):
            let bytes = [UInt8](address.rawValue)
            guard bytes.count == 16 else { return false }
            if bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF { return isPrivate(v4: Array(bytes[12...])) }
            if bytes[0..<15].allSatisfy({ $0 == 0 }), bytes[15] == 1 { return true }
            return bytes[0] & 0xFE == 0xFC || (bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80)
        default: return false
        }
    }

    static func isPrivate(v4 bytes: [UInt8]) -> Bool {
        guard bytes.count == 4 else { return false }
        switch (bytes[0], bytes[1]) {
        case (10, _), (127, _), (192, 168), (169, 254): return true
        case (172, 16...31), (100, 64...127): return true
        default: return false
        }
    }

    /// This iPhone's private addresses, most useful first (Wi-Fi, then a tailnet, then the cable),
    /// as hosts for a URL (`192.168.1.20`, `[fd00::1]`).
    static func addresses() -> [String] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return [] }
        defer { freeifaddrs(first) }
        var found: [(rank: Int, host: String)] = []
        var next: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = next {
            defer { next = entry.pointee.ifa_next }
            guard let address = entry.pointee.ifa_addr, entry.pointee.ifa_flags & UInt32(IFF_UP) != 0,
                  entry.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            let family = Int32(address.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let numeric = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            let text = numeric.split(separator: "%").first.map(String.init) ?? ""
            if family == AF_INET {
                guard let parsed = IPv4Address(text), isPrivate(v4: [UInt8](parsed.rawValue)), !text.hasPrefix("169.254.") else { continue }
                found.append((name.hasPrefix("en") ? 0 : 1, text))
            } else {
                // Only the unique-local ones (a tailnet, the cable to the Mac): a link-local
                // address needs its interface named, which a browser's URL cannot carry.
                guard let parsed = IPv6Address(text), [UInt8](parsed.rawValue)[0] & 0xFE == 0xFC else { continue }
                found.append((2, "[\(text)]"))
            }
        }
        var seen = Set<String>()
        return found.sorted { $0.rank < $1.rank }.map(\.host).filter { seen.insert($0).inserted }
    }
}
#endif
