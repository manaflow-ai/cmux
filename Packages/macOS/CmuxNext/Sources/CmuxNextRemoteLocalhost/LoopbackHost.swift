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
    /// IPv6 loopback and unspecified, plus their IPv4-mapped forms
    /// (`IPv4Address.isLocalOnly`).
    var isLocalOnly: Bool {
        if isLoopback || self == .any { return true }
        if let mapped = asIPv4 { return mapped.isLoopback || mapped == .any }
        return false
    }

    /// `::1`, or an IPv4-mapped `127.0.0.0/8` address.
    fileprivate var isLoopbackOrMappedLoopback: Bool {
        if isLoopback { return true }
        if let mapped = asIPv4 { return mapped.rawValue.first == 127 }
        return false
    }
}

extension IPv4Address {
    /// A private-network address of this Mac's surroundings: RFC 1918, link-local, shared address space
    /// (100.64.0.0/10, Tailscale) and the rest of ``isLocalOnly``. A Cloud machine's page that loads other sites from
    /// this Mac (``CloudBrowserEgress/automatic``) never reaches these.
    var isPrivateNetwork: Bool {
        let b = [UInt8](rawValue)
        guard b.count == 4 else { return false }
        return isLocalOnly || b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1])) || (b[0] == 192 && b[1] == 168)
            || (b[0] == 169 && b[1] == 254) || (b[0] == 100 && (64...127).contains(b[1])) || b[0] >= 224
    }
}

extension IPv6Address {
    /// ``IPv4Address/isPrivateNetwork`` for IPv6: link-local fe80::/10, unique local fc00::/7, multicast and the
    /// IPv4-mapped forms.
    var isPrivateNetwork: Bool {
        if isLocalOnly { return true }
        if let mapped = asIPv4 { return mapped.isPrivateNetwork }
        let b = [UInt8](rawValue)
        guard b.count == 16 else { return false }
        return (b[0] == 0xFE && b[1] & 0xC0 == 0x80) || b[0] & 0xFE == 0xFC || b[0] == 0xFF
    }
}
