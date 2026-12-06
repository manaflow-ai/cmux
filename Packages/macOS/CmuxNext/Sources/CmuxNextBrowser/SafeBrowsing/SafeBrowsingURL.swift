import CryptoKit
public import Foundation

/// A URL in Safe Browsing's canonical form and the host-suffix / path-prefix
/// expressions whose hashes a lookup sends (Safe Browsing "URLs and Hashing",
/// the same rules for the v5 API and Web Risk). Works on bytes, not
/// `Foundation.URL`: the canonical form keeps bytes `URL` refuses (a space or
/// `%` in a host) and must match the hashes on the server byte for byte.
public nonisolated struct SafeBrowsingURL: Hashable, Sendable {
    /// Lowercased, without user info or port; an IPv4 address in dotted
    /// decimal form. Escaped as the rules say.
    public let host: String
    /// Starts with `/`; dot segments resolved and slash runs collapsed.
    public let path: String
    /// The query without its `?`; nil when the URL has no `?` at all.
    public let query: String?
    public let scheme: String
    /// The host is an IPv4 address: lookups use only the exact host.
    public let hostIsAddress: Bool

    /// The canonical form, `scheme://host/path?query`.
    public var canonical: String { "\(scheme)://\(host)\(path)\(query.map { "?\($0)" } ?? "")" }

    public init?(_ string: String) {
        self.init(bytes: Array(string.utf8))
    }

    public init?(bytes raw: [UInt8]) {
        // Tab, CR and LF go; leading and trailing spaces go; the fragment goes.
        var bytes = raw.filter { $0 != 0x09 && $0 != 0x0D && $0 != 0x0A }
        while let first = bytes.first, first == 0x20 { bytes.removeFirst() }
        while let last = bytes.last, last == 0x20 { bytes.removeLast() }
        if let hash = bytes.firstIndex(of: UInt8(ascii: "#")) { bytes.removeSubrange(hash...) }
        guard !bytes.isEmpty else { return nil }
        var scheme = "http"
        var rest = bytes[...]
        if let separator = Self.range(of: Array("://".utf8), in: bytes) {
            scheme = String(decoding: bytes[..<separator.lowerBound], as: UTF8.self).lowercased()
            rest = bytes[separator.upperBound...]
        }
        guard !scheme.isEmpty else { return nil }
        let authorityEnd = rest.firstIndex { $0 == UInt8(ascii: "/") || $0 == UInt8(ascii: "?") } ?? rest.endIndex
        var authority = Array(rest[..<authorityEnd])
        let afterAuthority = rest[authorityEnd...]
        if let at = authority.lastIndex(of: UInt8(ascii: "@")) { authority.removeSubrange(...at) }
        // Strip port `:digits` only outside a bracketed IPv6 literal (`[::1]:8080`).
        let closingBracket = authority.lastIndex(of: UInt8(ascii: "]"))
        if let colon = authority.lastIndex(of: UInt8(ascii: ":")),
           closingBracket.map({ colon > $0 }) ?? true,
           authority[authority.index(after: colon)...].allSatisfy({ (0x30...0x39).contains($0) }) {
            authority.removeSubrange(colon...)
        }
        let rawPath: [UInt8]
        var rawQuery: [UInt8]?
        if let question = afterAuthority.firstIndex(of: UInt8(ascii: "?")) {
            rawPath = Array(afterAuthority[..<question])
            rawQuery = Array(afterAuthority[afterAuthority.index(after: question)...])
        } else {
            rawPath = Array(afterAuthority)
        }
        let (host, isAddress) = Self.canonicalHost(Self.unescaped(authority))
        guard !host.isEmpty else { return nil }
        self.scheme = scheme
        self.host = Self.escaped(host)
        hostIsAddress = isAddress
        path = Self.escaped(Self.resolvedPath(Self.unescaped(rawPath)))
        query = rawQuery.map { Self.escaped(Self.unescaped($0)) }
    }

    /// The expressions a lookup hashes (at most 30): the exact host and up to
    /// four suffixes made of its last five components and fewer (never the
    /// top-level domain alone, never for an address), each with the exact
    /// path and query, the path alone, and up to four path prefixes from `/`.
    public var expressions: [String] {
        var hosts = [host]
        if !hostIsAddress {
            let parts = host.split(separator: ".", omittingEmptySubsequences: false)
            let start = max(1, parts.count - 5)
            if parts.count > 2 {
                for index in start..<(parts.count - 1) { hosts.append(parts[index...].joined(separator: ".")) }
            }
        }
        var paths: [String] = []
        if let query { paths.append("\(path)?\(query)") }
        paths.append(path)
        paths.append("/")
        let segments = path.split(separator: "/", omittingEmptySubsequences: true)
        var prefix = "/"
        // A path's own last segment is the exact path, already listed; the
        // prefixes are its folders (with their trailing slash).
        let folders = path.hasSuffix("/") ? segments.count : max(segments.count - 1, 0)
        for segment in segments.prefix(min(folders, 3)) {
            prefix += "\(segment)/"
            paths.append(prefix)
        }
        var seen = Set<String>()
        var result: [String] = []
        for host in hosts {
            for path in paths where seen.insert(host + path).inserted { result.append(host + path) }
        }
        return result
    }

    /// The SHA-256 of each expression, 32 bytes each.
    public var fullHashes: [Data] {
        expressions.map { Data(SHA256.hash(data: Data($0.utf8))) }
    }

    // MARK: - Rules

    private static func range(of needle: [UInt8], in haystack: [UInt8]) -> Range<Int>? {
        guard haystack.count >= needle.count else { return nil }
        for start in 0...(haystack.count - needle.count) where haystack[start..<(start + needle.count)].elementsEqual(needle) {
            return start..<(start + needle.count)
        }
        return nil
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: byte - 0x30
        case 0x41...0x46: byte - 0x41 + 10
        case 0x61...0x66: byte - 0x61 + 10
        default: nil
        }
    }

    /// Percent-unescapes until nothing changes (`%2525` is `%`), in O(n) time
    /// using an output stack so crafted `%2525...` inputs cannot stall `@MainActor`.
    static func unescaped(_ input: [UInt8]) -> [UInt8] {
        var stack: [UInt8] = []
        stack.reserveCapacity(input.count)
        for byte in input {
            stack.append(byte)
            while stack.count >= 3,
                  stack[stack.count - 3] == UInt8(ascii: "%"),
                  let high = hexValue(stack[stack.count - 2]),
                  let low = hexValue(stack[stack.count - 1]) {
                stack.removeLast(3)
                stack.append((high << 4) | low)
            }
        }
        return stack
    }

    /// Escapes bytes at or below space, at or above DEL, `#` and `%`, with
    /// uppercase hex.
    static func escaped(_ input: [UInt8]) -> String {
        let digits = Array("0123456789ABCDEF".utf8)
        var output: [UInt8] = []
        output.reserveCapacity(input.count)
        for byte in input {
            if byte <= 0x20 || byte >= 0x7F || byte == UInt8(ascii: "#") || byte == UInt8(ascii: "%") {
                output += [UInt8(ascii: "%"), digits[Int(byte >> 4)], digits[Int(byte & 0x0F)]]
            } else {
                output.append(byte)
            }
        }
        return String(decoding: output, as: UTF8.self)
    }

    /// Lowercase, IDN-encoded to ASCII Punycode, no leading or trailing dots,
    /// dot runs as one; IPv6 literals kept whole (`isAddress = true`); an IPv4
    /// address in any form `inet_aton` reads (`3279880203`, `0x7f.1`) as
    /// dotted decimal.
    private static func canonicalHost(_ input: [UInt8]) -> ([UInt8], Bool) {
        let normalizedInput: [UInt8]
        if input.contains(where: { $0 >= 0x80 }),
           let utf8Host = String(bytes: input, encoding: .utf8),
           let asciiHost = Self.idnaASCIIHost(utf8Host) {
            normalizedInput = Array(asciiHost.utf8)
        } else {
            normalizedInput = input
        }
        if normalizedInput.first == UInt8(ascii: "["), normalizedInput.last == UInt8(ascii: "]") {
            let lower = normalizedInput.map { (0x41...0x5A).contains($0) ? $0 + 0x20 : $0 }
            return (lower, true)
        }
        var host: [UInt8] = []
        for byte in normalizedInput {
            let lower = (0x41...0x5A).contains(byte) ? byte + 0x20 : byte
            if lower == UInt8(ascii: "."), host.last == UInt8(ascii: ".") || host.isEmpty { continue }
            host.append(lower)
        }
        while host.last == UInt8(ascii: ".") { host.removeLast() }
        if let address = ipv4(host) {
            return (Array(address.map(String.init).joined(separator: ".").utf8), true)
        }
        return (host, false)
    }

    private static func idnaASCIIHost(_ host: String) -> String? {
        var components = URLComponents()
        components.scheme = "http"
        components.host = host
        return components.percentEncodedHost
    }

    /// `inet_aton`: one to four parts, each decimal, octal (leading 0) or
    /// hex (0x); the last part fills the bytes left.
    static func ipv4(_ host: [UInt8]) -> [UInt8]? {
        let parts = host.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else { return nil }
        var values: [UInt64] = []
        for part in parts {
            let text = String(decoding: part, as: UTF8.self)
            guard !text.isEmpty else { return nil }
            let value: UInt64?
            if text.hasPrefix("0x") || text.hasPrefix("0X") {
                value = text.count == 2 ? 0 : UInt64(text.dropFirst(2), radix: 16)
            } else if text.count > 1, text.hasPrefix("0") {
                value = UInt64(text.dropFirst(), radix: 8)
            } else {
                value = UInt64(text, radix: 10)
            }
            guard let value else { return nil }
            values.append(value)
        }
        var bytes: [UInt8] = []
        for value in values.dropLast() {
            guard value <= 0xFF else { return nil }
            bytes.append(UInt8(value))
        }
        let remaining = 4 - bytes.count
        guard let last = values.last, remaining * 8 >= 64 || last < (UInt64(1) << UInt64(remaining * 8)) else { return nil }
        for shift in stride(from: (remaining - 1) * 8, through: 0, by: -8) { bytes.append(UInt8((last >> UInt64(shift)) & 0xFF)) }
        return bytes
    }

    /// `/./` and `/../` resolved, slash runs as one slash; always starts
    /// with `/`, and ends with one when the input did or ended in a dot
    /// segment.
    private static func resolvedPath(_ input: [UInt8]) -> [UInt8] {
        let raw = input.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: true)
        var segments: [ArraySlice<UInt8>] = []
        for segment in raw {
            if segment.elementsEqual([UInt8(ascii: ".")]) { continue }
            if segment.elementsEqual([UInt8(ascii: "."), UInt8(ascii: ".")]) {
                if !segments.isEmpty { segments.removeLast() }
                continue
            }
            segments.append(segment)
        }
        let lastRaw = raw.last.map(Array.init) ?? []
        let trailing = input.last == UInt8(ascii: "/") || lastRaw == [UInt8(ascii: ".")]
            || lastRaw == [UInt8(ascii: "."), UInt8(ascii: ".")]
        var output: [UInt8] = [UInt8(ascii: "/")]
        for (index, segment) in segments.enumerated() {
            output += segment
            if index < segments.count - 1 || trailing { output.append(UInt8(ascii: "/")) }
        }
        return output
    }
}
