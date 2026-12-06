import CmuxNextBrowserCore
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
            // IPv6: loopback, unique local fc00::/7, link-local fe80::/10.
            return host == "::1" || host.hasPrefix("fc") || host.hasPrefix("fd") || host.hasPrefix("fe8")
                || host.hasPrefix("fe9") || host.hasPrefix("fea") || host.hasPrefix("feb")
        }
        if let octets = ipv4 {
            switch (octets[0], octets[1]) {
            case (10, _), (127, _), (0, _), (192, 168), (169, 254): return true
            case (172, 16...31), (100, 64...127): return true
            default: return false
            }
        }
        if [".local", ".localhost", ".internal", ".lan", ".home.arpa", ".ts.net", ".test"].contains(where: host.hasSuffix) {
            return true
        }
        // A dotless all-digit or 0x name is a numeric address to the resolver, not a LAN name.
        if host.utf8.allSatisfy({ (0x30...0x39).contains($0) }) || host.hasPrefix("0x") { return false }
        return !host.contains(".")
    }

    private var ipv4: [UInt8]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        let octets = parts.compactMap { part -> UInt8? in
            guard (1...3).contains(part.count), part.utf8.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
            return UInt8(part)
        }
        return octets.count == 4 ? octets : nil
    }
}
