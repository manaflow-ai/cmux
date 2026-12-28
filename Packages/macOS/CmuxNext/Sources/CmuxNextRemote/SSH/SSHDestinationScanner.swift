import CryptoKit
import Foundation

/// Constructable single-pass UTF-8 parser and formatter for `SSHDestination`.
struct SSHDestinationScanner: Sendable {
    static let shared = SSHDestinationScanner()

    init() {}

    func parse(_ text: String) throws(SSHDestinationError) -> (user: String?, host: String, port: Int?) {
        let utf8Scanner = RemoteUTF8Scanner.shared
        let trimmed = utf8Scanner.trimASCIIWhitespacesAndNewlines(text)
        guard !trimmed.isEmpty else { throw .empty }
        guard trimmed.utf8.first != 0x2D else { throw .optionLike }

        // Fast pure-ASCII single-pass UTF-8 path (99.99%+ of real SSH destinations).
        let fastResult: Result<(String?, String, Int?), SSHDestinationError>? = trimmed.utf8.withContiguousStorageIfAvailable { buf -> Result<(String?, String, Int?), SSHDestinationError>? in
            let count = buf.count
            for i in 0..<count where buf[i] >= 0x80 { return nil }
            var start = 0
            var end = count
            if count >= 6
                && utf8Scanner.asciiLower(buf[0]) == 0x73
                && utf8Scanner.asciiLower(buf[1]) == 0x73
                && utf8Scanner.asciiLower(buf[2]) == 0x68
                && buf[3] == 0x3A && buf[4] == 0x2F && buf[5] == 0x2F {
                start = 6
                var slash = start
                while slash < end && buf[slash] != 0x2F { slash += 1 }
                if slash < end {
                    guard slash + 1 == end else { return .failure(.path) }
                    end = slash
                }
            }
            var user: String?
            var at = end - 1
            while at >= start && buf[at] != 0x40 { at -= 1 }
            if at >= start {
                var c = start
                while c < at {
                    if buf[c] == 0x3A { return .failure(.password) }
                    c += 1
                }
                guard utf8Scanner.isSSHUser(buf, start: start, end: at) else { return .failure(.invalidUser) }
                user = String(decoding: buf[start..<at], as: UTF8.self)
                start = at + 1
            }
            var hostStart = start
            var hostEnd = end
            var port: Int?
            if start < end && buf[start] == 0x5B {
                var close = start + 1
                while close < end && buf[close] != 0x5D { close += 1 }
                guard close < end else { return .failure(.invalidHost) }
                hostStart = start + 1
                hostEnd = close
                let tailStart = close + 1
                if tailStart < end {
                    guard buf[tailStart] == 0x3A else { return .failure(.invalidHost) }
                    guard let parsedPort = parsePort(buf, start: tailStart + 1, end: end) else { return .failure(.invalidPort) }
                    port = parsedPort
                }
                var hasColon = false
                var i = hostStart
                while i < hostEnd {
                    let b = buf[i]
                    if b == 0x3A {
                        hasColon = true
                    } else if !(utf8Scanner.isASCIIHex(b) || b == 0x2E) {
                        return .failure(.invalidHost)
                    }
                    i += 1
                }
                guard hasColon else { return .failure(.invalidHost) }
            } else {
                var colon = end - 1
                while colon >= start && buf[colon] != 0x3A { colon -= 1 }
                if colon >= start {
                    hostEnd = colon
                    guard let parsedPort = parsePort(buf, start: colon + 1, end: end) else { return .failure(.invalidPort) }
                    port = parsedPort
                }
                guard utf8Scanner.isSSHHost(buf, start: hostStart, end: hostEnd) else { return .failure(.invalidHost) }
            }
            let host: String
            if hostStart == 0 && hostEnd == count {
                host = trimmed
            } else {
                host = String(decoding: buf[hostStart..<hostEnd], as: UTF8.self)
            }
            return .success((user, host, port))
        }.flatMap { $0 }
        if let fastResult {
            return try fastResult.get()
        }
        return try parseUnicodeFallback(trimmed)
    }

    private func parseUnicodeFallback(_ trimmed: String) throws(SSHDestinationError) -> (user: String?, host: String, port: Int?) {
        let utf8Scanner = RemoteUTF8Scanner.shared
        var rest = trimmed
        if rest.lowercased().hasPrefix("ssh://") {
            rest = String(rest.dropFirst(6))
            if let slash = rest.firstIndex(of: "/") {
                guard rest[slash...] == "/" else { throw .path }
                rest = String(rest[..<slash])
            }
        }
        var user: String?
        if let at = rest.lastIndex(of: "@") {
            let name = String(rest[..<at])
            if name.contains(":") { throw .password }
            guard utf8Scanner.isSSHUser(name) else { throw .invalidUser }
            user = name
            rest = String(rest[rest.index(after: at)...])
        }
        var host = rest
        var port: Int?
        if rest.hasPrefix("[") {
            guard let close = rest.firstIndex(of: "]") else { throw .invalidHost }
            host = String(rest[rest.index(after: rest.startIndex)..<close])
            let tail = rest[rest.index(after: close)...]
            if !tail.isEmpty {
                guard tail.hasPrefix(":") else { throw .invalidHost }
                guard let value = Int(tail.dropFirst()), (1...65535).contains(value) else { throw .invalidPort }
                port = value
            }
            guard host.contains(":"), host.allSatisfy({ $0.isHexDigit || $0 == ":" || $0 == "." }) else { throw .invalidHost }
        } else {
            if let colon = rest.lastIndex(of: ":") {
                host = String(rest[..<colon])
                guard let value = Int(rest[rest.index(after: colon)...]), (1...65535).contains(value) else { throw .invalidPort }
                port = value
            }
            guard utf8Scanner.isSSHHost(host) else { throw .invalidHost }
        }
        return (user, host, port)
    }

    func parsePort(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Int? {
        var i = start
        if i < end && buf[i] == 0x2B { i += 1 }
        guard i < end else { return nil }
        var value = 0
        while i < end {
            let b = buf[i]
            guard b >= 48 && b <= 57 else { return nil }
            value = value * 10 + Int(b - 48)
            if value > 65535 { return nil }
            i += 1
        }
        return value >= 1 ? value : nil
    }

    func displayName(host: String) -> String {
        let fast: String? = host.utf8.withContiguousStorageIfAvailable { buf -> String? in
            let count = buf.count
            var allDigitsOrDots = true
            var segStart = -1
            var segEnd = count
            for i in 0..<count {
                let b = buf[i]
                if b >= 0x80 { return nil }
                if b == 0x3A { return host }
                if b == 0x2E {
                    if segStart >= 0 && segEnd == count { segEnd = i }
                } else {
                    if segStart < 0 { segStart = i }
                    if b < 48 || b > 57 { allDigitsOrDots = false }
                }
            }
            if allDigitsOrDots || segStart < 0 { return host }
            if segStart == 0 && segEnd == count { return host }
            return String(decoding: buf[segStart..<segEnd], as: UTF8.self)
        }.flatMap { $0 }
        if let fast { return fast }
        if host.contains(":") || host.allSatisfy({ $0.isNumber || $0 == "." }) { return host }
        return host.split(separator: ".").first.map(String.init) ?? host
    }

    func hashRoute(of destination: SSHDestination, into hasher: inout SHA256) {
        let fmt = RemoteFormattingScanner.shared
        fmt.hashStatic("ssh://", into: &hasher)
        if let user = destination.user {
            fmt.hashUTF8(user, into: &hasher)
            fmt.hashByte(0x40, into: &hasher)
        }
        let hasColon = destination.host.utf8.contains(0x3A)
        if hasColon { fmt.hashByte(0x5B, into: &hasher) }
        fmt.hashUTF8(destination.host, into: &hasher)
        if hasColon { fmt.hashByte(0x5D, into: &hasher) }
        if let port = destination.port {
            fmt.hashByte(0x3A, into: &hasher)
            fmt.hashInt(port, into: &hasher)
        }
    }

    func hashCanonicalLowercased(of destination: SSHDestination, into hasher: inout SHA256) {
        let fmt = RemoteFormattingScanner.shared
        if let user = destination.user {
            fmt.hashLowercasedUTF8(user, into: &hasher)
            fmt.hashByte(0x40, into: &hasher)
        }
        let bracket = destination.port != nil && destination.host.utf8.contains(0x3A)
        if bracket { fmt.hashByte(0x5B, into: &hasher) }
        fmt.hashLowercasedUTF8(destination.host, into: &hasher)
        if bracket { fmt.hashByte(0x5D, into: &hasher) }
        if let port = destination.port {
            fmt.hashByte(0x3A, into: &hasher)
            fmt.hashInt(port, into: &hasher)
        }
    }
}
