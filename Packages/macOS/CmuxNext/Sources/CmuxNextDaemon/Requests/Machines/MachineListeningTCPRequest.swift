import Darwin
import Foundation

/// `MachineListeningTCPRequest` is generated (swift_app/bindings.json, Session family).
extension MachineListeningTCPRequest {
    public struct Response: Decodable, Sendable { public var stdout: String }

    /// Distinct listening ports, ascending, from the daemon's table: `ss` rows
    /// (every daemon on Linux, and macOS daemons after the native reader), or
    /// an older macOS daemon's `netstat`. Mirrors cmux-tcp-listeners
    /// `listening_ports` (Rust): only rows that say `LISTEN` count (BSD
    /// `netstat` has no `-l` and prints connections), and an endpoint is
    /// `host:port` or `host.port` (macOS `netstat`) where the host is `*`,
    /// IPv4 or IPv6 (brackets and `%scope` allowed).
    public static func ports(in table: String) -> [Int] {
        var ports = Set<Int>()
        for line in table.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.contains(where: { $0 == "LISTEN" || $0 == "(LISTEN)" }) else { continue }
            if let port = fields.lazy.compactMap({ endpointPort(Substring($0)) }).first {
                ports.insert(port)
            }
        }
        return ports.sorted()
    }

    static func endpointPort(_ field: Substring) -> Int? {
        for separator in [Character(":"), Character(".")] {
            guard let at = field.lastIndex(of: separator) else { continue }
            let portText = field.suffix(from: field.index(after: at))
            guard !portText.isEmpty, portText.allSatisfy(\.isASCIIDigit),
                  let port = Int(portText, radix: 10), (1...65_535).contains(port),
                  isAddress(field.prefix(upTo: at))
            else { continue }
            return port
        }
        return nil
    }

    private static func isAddress(_ host: Substring) -> Bool {
        if host == "*" { return true }
        var address = host
        if let scope = address.firstIndex(of: "%") { address = address.prefix(upTo: scope) }
        if address.hasPrefix("["), address.hasSuffix("]") { address = address.dropFirst().dropLast() }
        let text = String(address)
        var v4 = in_addr()
        var v6 = in6_addr()
        return inet_pton(AF_INET, text, &v4) == 1 || inet_pton(AF_INET6, text, &v6) == 1
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
