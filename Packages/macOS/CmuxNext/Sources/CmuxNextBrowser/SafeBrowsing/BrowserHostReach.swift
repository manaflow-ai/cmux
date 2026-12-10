import CmuxNextBrowserCore
import Darwin
public import Foundation

/// Whether a host is on the public internet or only on this Mac or its
/// network: loopback, private and link-local addresses, the tailnet
/// (100.64.0.0/10, `*.ts.net`), `.local`, `.internal`, `.lan`, `.home.arpa`
/// and single-label names. Chrome exempts these from HTTPS-First's balanced
/// mode, insecure-download blocking and Safe Browsing lookups (they are on
/// no list, and a lookup would name an intranet host's hash to a server).
public nonisolated struct BrowserHostReach: Hashable, Sendable {
    public let host: String

    public init(_ host: String) {
        var lower = host.lowercased()
        if lower.hasPrefix("["), lower.hasSuffix("]") { lower = String(lower.dropFirst().dropLast()) }
        while lower.hasSuffix(".") { lower.removeLast() }
        self.host = lower
    }

    public init?(url: URL) {
        guard let host = url.host(percentEncoded: false), !host.isEmpty else { return nil }
        self.init(host)
    }

    public var isPublic: Bool { !isLocal }

    public var isLocal: Bool {
        if host.isEmpty || BrowserURLResolver.isLoopback(host) { return true }
        if host.contains(":") {
            return Self.isLocalIPv6(host)
        }
        if let octets = SafeBrowsingURL.ipv4(Array(host.utf8)) {
            return Self.isLocalIPv4(octets)
        }
        if [".local", ".localhost", ".internal", ".lan", ".home.arpa", ".ts.net", ".test"].contains(where: host.hasSuffix) {
            return true
        }
        return !host.contains(".")
    }

    private static func isLocalIPv4(_ octets: [UInt8]) -> Bool {
        guard octets.count == 4 else { return false }
        switch (octets[0], octets[1]) {
        case (10, _), (127, _), (0, _), (192, 168), (169, 254): return true
        case (172, 16...31), (100, 64...127): return true
        default: return false
        }
    }

    private static func isLocalIPv6(_ raw: String) -> Bool {
        // Strip IPv6 zone identifier (e.g. `fe80::1%en0`) before parsing.
        let bare = raw.split(separator: "%", maxSplits: 1).first.map(String.init) ?? raw
        var addr = in6_addr()
        guard bare.withCString({ inet_pton(AF_INET6, $0, &addr) }) == 1 else {
            // Unparseable colon literal: treat as non-public to avoid leaking weird intranet syntax.
            return true
        }
        let bytes = withUnsafeBytes(of: &addr) { Array($0) }
        // Unspecified `::` or loopback `::1`
        if bytes[0..<15].allSatisfy({ $0 == 0 }) && (bytes[15] == 0 || bytes[15] == 1) { return true }
        // Unique local `fc00::/7`
        if (bytes[0] & 0xFE) == 0xFC { return true }
        // Link-local `fe80::/10`
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return true }
        // IPv4-mapped `::ffff:0:0/96`
        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
            return isLocalIPv4(Array(bytes[12..<16]))
        }
        return false
    }
}
