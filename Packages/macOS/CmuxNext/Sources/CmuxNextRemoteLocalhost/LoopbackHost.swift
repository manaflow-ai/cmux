public import Foundation
import Network

/// The loopback rule of plans/cmux-next/remote-localhost.md section 2, from
/// the literal host only (never DNS): `localhost`, names under `.localhost`,
/// `127.0.0.0/8`, `::1` (bracketed or not) and IPv4-mapped loopback. The
/// cmux-tui daemon applies the same rule (`classify_target`) and refuses
/// everything else.
public struct LoopbackHost: Sendable, Equatable {
    /// The literal host, as typed or as parsed from a URL or proxy head.
    public let host: String

    public init(_ host: String) {
        self.host = host
    }

    /// The host of `url`, or nil when it has none.
    public init?(url: URL) {
        guard let host = url.host(percentEncoded: false) else { return nil }
        self.init(host)
    }

    /// True when the host is an unspecified bind address (`0.0.0.0`, `::`, `[::]`, `::ffff:0.0.0.0`)
    /// that dev servers like Vite, Next.js, Rails, FastAPI, or Python print in terminal output.
    public var isUnspecifiedBindHost: Bool {
        if host == "0.0.0.0" || host == "::" || host == "[::]" { return true }
        let stripped = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        if let v6 = IPv6Address(stripped) {
            return v6 == .any || v6.asIPv4 == .any
        }
        return false
    }

    /// Rewrites unspecified bind hosts (`0.0.0.0`, `[::]`, `::ffff:0.0.0.0`) on http(s) URLs to
    /// `localhost` while preserving scheme, port, path, query, and fragment. Every other URL returns unchanged.
    public static func normalizedRemoteClickURL(_ url: URL) -> URL {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let literal = LoopbackHost(url: url), literal.isUnspecifiedBindHost,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.host = "localhost"
        return components.url ?? url
    }

    /// True when the host goes to the tab's machine.
    public var isLoopback: Bool {
        guard !host.isEmpty, host.utf8.count <= 255 else { return false }
        if host.hasPrefix("[") {
            guard host.hasSuffix("]"), let address = IPv6Address(String(host.dropFirst().dropLast())) else { return false }
            return address.isLoopbackOrMappedLoopback
        }
        if host.contains(":") {
            guard let address = IPv6Address(host) else { return false }
            return address.isLoopbackOrMappedLoopback
        }
        if let address = Self.strictIPv4(host) { return address[0] == 127 }
        if host.allSatisfy({ $0.isNumber || $0 == "." }) { return false }
        var name = host.lowercased()
        if name.hasSuffix(".") { name.removeLast() }
        guard name.utf8.count <= 253 else { return false }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.last == "localhost" else { return false }
        return labels.allSatisfy { label in
            !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-"
                && label.utf8.allSatisfy { ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D }
        }
    }

    /// Dotted-quad only: `127.1`, `0x7f.0.0.1` and `2130706433` are not
    /// addresses here (the daemon rejects them too).
    private static func strictIPv4(_ host: String) -> [UInt8]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var bytes: [UInt8] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber),
                  part.count == 1 || part.first != "0", let value = UInt8(part) else { return nil }
            bytes.append(value)
        }
        return bytes
    }
}

extension IPv4Address {
    /// True for an address a remote-localhost page must never reach on this
    /// Mac (remote-localhost.md section 2, second rule): loopback and
    /// unspecified.
    var isLocalOnly: Bool {
        isLoopback || self == .any || rawValue.first == 0
    }
}

extension IPv6Address {
    /// Extracts an embedded IPv4 address from IPv4-mapped (`::ffff:0:0/96`), IPv4-translated
    /// (`::ffff:0:0:0/96`), NAT64 well-known (`64:ff9b::/96`), 6to4 (`2002::/16`), or deprecated
    /// IPv4-compatible (`::/96`, excluding `::` and `::1`) forms.
    fileprivate var embeddedIPv4: IPv4Address? {
        if let mapped = asIPv4 { return mapped }
        let b = [UInt8](rawValue)
        guard b.count == 16 else { return nil }
        let zero: (Int) -> Bool = { end in b.prefix(end).allSatisfy { $0 == 0 } }
        if zero(10), b[10] == 0xFF, b[11] == 0xFF { return IPv4Address(Data(b[12..<16])) }
        if zero(8), b[8] == 0xFF, b[9] == 0xFF, b[10] == 0, b[11] == 0 { return IPv4Address(Data(b[12..<16])) }
        if b[0] == 0x00, b[1] == 0x64, b[2] == 0xFF, b[3] == 0x9B, b[4..<12].allSatisfy({ $0 == 0 }) {
            return IPv4Address(Data(b[12..<16]))
        }
        if b[0] == 0x20, b[1] == 0x02 { return IPv4Address(Data(b[2..<6])) }
        if zero(12), !(b[12] == 0 && b[13] == 0 && b[14] == 0 && b[15] <= 1) {
            return IPv4Address(Data(b[12..<16]))
        }
        return nil
    }

    /// IPv6 loopback and unspecified, plus their embedded IPv4 forms
    /// (`IPv4Address.isLocalOnly`).
    var isLocalOnly: Bool {
        if isLoopback || self == .any { return true }
        if let embedded = embeddedIPv4 { return embedded.isLocalOnly }
        return false
    }

    /// `::1`, or an IPv4-mapped `127.0.0.0/8` address.
    var isLoopbackOrMappedLoopback: Bool {
        if isLoopback { return true }
        if let mapped = asIPv4 { return mapped.rawValue.first == 127 }
        return false
    }
}

extension IPv4Address {
    /// A private-network or special-use address of this Mac's surroundings: RFC 1918, link-local,
    /// shared address space (100.64.0.0/10, Tailscale), benchmarking/VPN (198.18.0.0/15),
    /// special/documentation ranges, and the rest of ``isLocalOnly``. A Cloud machine's page that
    /// loads other sites from this Mac (``CloudBrowserEgress/automatic``) never reaches these.
    var isPrivateNetwork: Bool {
        let b = [UInt8](rawValue)
        guard b.count == 4 else { return false }
        return isLocalOnly
            || b[0] == 10
            || (b[0] == 172 && (16...31).contains(b[1]))
            || (b[0] == 192 && b[1] == 168)
            || (b[0] == 169 && b[1] == 254)
            || (b[0] == 100 && (64...127).contains(b[1]))
            || (b[0] == 198 && (18...19).contains(b[1]))
            || (b[0] == 192 && b[1] == 0 && (b[2] == 0 || b[2] == 2))
            || (b[0] == 198 && b[1] == 51 && b[2] == 100)
            || (b[0] == 203 && b[1] == 0 && b[2] == 113)
            || b[0] >= 224
    }
}

extension IPv6Address {
    /// ``IPv4Address/isPrivateNetwork`` for IPv6: link-local fe80::/10, deprecated site-local
    /// fec0::/10, unique local fc00::/7, multicast, NAT64 local-use 64:ff9b:1::/48, discard
    /// 100::/64, and embedded IPv4 forms (mapped, translated, NAT64, 6to4).
    var isPrivateNetwork: Bool {
        if isLocalOnly { return true }
        if let embedded = embeddedIPv4 { return embedded.isPrivateNetwork }
        let b = [UInt8](rawValue)
        guard b.count == 16 else { return false }
        return (b[0] == 0xFE && (b[1] & 0xC0 == 0x80 || b[1] & 0xC0 == 0xC0))
            || b[0] & 0xFE == 0xFC
            || b[0] == 0xFF
            || (b[0] == 0x00 && b[1] == 0x64 && b[2] == 0xFF && b[3] == 0x9B && b[4] == 0x00 && b[5] == 0x01)
            || (b[0] == 0x01 && b[1] == 0x00 && b[2..<8].allSatisfy { $0 == 0 })
    }
}
