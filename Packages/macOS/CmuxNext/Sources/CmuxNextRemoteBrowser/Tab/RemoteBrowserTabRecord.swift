public import CmuxNextRemoteView
public import Foundation

#if DEBUG
/// The record URL of a development remote tab:
/// `cmux://remote-browser?address=127.0.0.1:4103[&url=<first page>][&secret_file=<path>]`. The
/// tab survives relaunch like any browser record and reconnects to the same
/// loopback host. Phase 1 hosts listen on loopback only
/// (`RemoteRdLoopbackEndpoint`), so the address is a port on 127.0.0.1.
/// `secret_file` names the private file with the host's secret
/// (`RemoteBrowserSecretFile`); the record never holds the secret itself.
/// `machine` (cx-2cob slice 2) puts the loopback address on that machine:
/// the app reaches it over the machine's daemon link (`loopback-forward-v1`).
public nonisolated struct RemoteBrowserTabRecord: Sendable, Hashable {
    public static let scheme = "cmux"
    public static let urlHost = "remote-browser"

    public let endpoint: RemoteRdLoopbackEndpoint
    /// The page the tab loads first (http or https), if any.
    public let initialURL: URL?
    /// The absolute path of the host's secret file, if the tab names one.
    public let secretFile: String?
    /// The machine whose loopback has the host; nil: this Mac.
    public let machine: String?

    /// `secretFile` is an absolute path (a record's own `secretFile`).
    public init(endpoint: RemoteRdLoopbackEndpoint, initialURL: URL? = nil, secretFile: String? = nil, machine: String? = nil) {
        self.endpoint = endpoint
        self.initialURL = initialURL
        self.secretFile = secretFile
        self.machine = machine.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Accepts `PORT`, `127.0.0.1:PORT` and `localhost:PORT` (whitespace
    /// trimmed); nil for any other host or a privileged port, or for a
    /// `secretFile` that is not an absolute path after `~` expansion.
    public init?(address: String, initialURL: URL? = nil, secretFile: String? = nil, machine: String? = nil) {
        guard let port = Self.parseAddressPort(address), let endpoint = RemoteRdLoopbackEndpoint(port: port) else { return nil }
        let file = secretFile.flatMap(Self.trimNonEmpty)
        let path = file.map { RemoteBrowserSecretFile(path: $0).path }
        if let path, !path.hasPrefix("/") { return nil }
        self.endpoint = endpoint
        self.initialURL = initialURL
        self.secretFile = path
        self.machine = machine.flatMap { $0.isEmpty ? nil : $0 }
    }

    public init?(url: URL) {
        guard Self.matches(url) else { return nil }
        guard let query = url.query else { return nil }
        let hasPercent = query.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            guard let base = buf.baseAddress else { return false }
            return memchr(base, 0x25, buf.count) != nil
        } ?? query.utf8.contains(0x25)
        if !hasPercent {
            let parsed = Self.scanQuery(query)
            guard let address = parsed.address else { return nil }
            let first = parsed.url.flatMap(URL.init(string:))
            self.init(address: address,
                      initialURL: first.flatMap { Self.isHTTPOrHTTPS($0.scheme) ? $0 : nil },
                      secretFile: parsed.secretFile,
                      machine: parsed.machine)
            return
        }
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let address = items.first(where: { $0.name == "address" })?.value else { return nil }
        let first = items.first(where: { $0.name == "url" })?.value.flatMap(URL.init(string:))
        self.init(address: address, initialURL: first.flatMap { Self.isHTTPOrHTTPS($0.scheme) ? $0 : nil },
                  secretFile: items.first(where: { $0.name == "secret_file" })?.value,
                  machine: items.first(where: { $0.name == "machine" })?.value)
    }

    public static func matches(_ url: URL?) -> Bool {
        guard let url, let schemeText = url.scheme, equalsASCIIIgnoreCase(schemeText, "cmux"),
              let hostText = url.host(), equalsASCIIIgnoreCase(hostText, "remote-browser") else { return false }
        return true
    }

    public var address: String { "127.0.0.1:\(endpoint.port)" }

    public var url: URL {
        let addr = address
        let initial = initialURL?.absoluteString
        if (initial.map(Self.isSafeQueryValue) ?? true)
            && (secretFile.map(Self.isSafeQueryValue) ?? true)
            && (machine.map(Self.isSafeQueryValue) ?? true) {
            var raw = "cmux://remote-browser?address="
            raw.reserveCapacity(48 + addr.utf8.count + (initial?.utf8.count ?? 0)
                                + (secretFile?.utf8.count ?? 0) + (machine?.utf8.count ?? 0))
            raw.append(addr)
            if let initial { raw.append("&url="); raw.append(initial) }
            if let secretFile { raw.append("&secret_file="); raw.append(secretFile) }
            if let machine { raw.append("&machine="); raw.append(machine) }
            if let direct = URL(string: raw) { return direct }
        }
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = Self.urlHost
        components.queryItems = [URLQueryItem(name: "address", value: addr)]
            + (initial.map { [URLQueryItem(name: "url", value: $0)] } ?? [])
            + (secretFile.map { [URLQueryItem(name: "secret_file", value: $0)] } ?? [])
            + (machine.map { [URLQueryItem(name: "machine", value: $0)] } ?? [])
        // Every part is a plain host, port or percent-encoded query.
        return components.url ?? URL(fileURLWithPath: "/")
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || (b >= 0x09 && b <= 0x0D)
    }

    private static func equalsASCIIIgnoreCase(_ text: String, _ lowerASCII: StaticString) -> Bool {
        let fast: Bool? = text.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
            lowerASCII.withUTF8Buffer { lit in
                guard buf.count == lit.count else {
                    for b in buf where b >= 0x80 { return nil }
                    return false
                }
                for i in 0..<buf.count {
                    let b = buf[i]
                    if b >= 0x80 { return nil }
                    let folded = (b &- 0x41) < 26 ? (b | 0x20) : b
                    if folded != lit[i] { return false }
                }
                return true
            }
        } ?? nil
        if let fast { return fast }
        return lowerASCII.withUTF8Buffer { lit in
            text.lowercased() == String(decoding: lit, as: UTF8.self)
        }
    }

    private static func isHTTPOrHTTPS(_ scheme: String?) -> Bool {
        guard let scheme else { return false }
        let count = scheme.utf8.count
        if count == 4 { return equalsASCIIIgnoreCase(scheme, "http") }
        if count == 5 { return equalsASCIIIgnoreCase(scheme, "https") }
        return false
    }

    private static func trimNonEmpty(_ text: String) -> String? {
        let fast: String?? = text.utf8.withContiguousStorageIfAvailable { buf -> String?? in
            var s = 0
            var e = buf.count
            while s < e {
                let b = buf[s]
                if b >= 0x80 { return nil }
                if !isASCIIWhitespace(b) { break }
                s += 1
            }
            while e > s {
                let b = buf[e - 1]
                if b >= 0x80 { return nil }
                if !isASCIIWhitespace(b) { break }
                e -= 1
            }
            if s == e { return .some(nil) }
            if s == 0 && e == buf.count { return .some(text) }
            return .some(String(decoding: UnsafeBufferPointer(rebasing: buf[s..<e]), as: UTF8.self))
        } ?? nil
        if let fast { return fast }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func parseAddressPort(_ address: String) -> UInt16? {
        let fast: UInt16?? = address.utf8.withContiguousStorageIfAvailable { buf -> UInt16?? in
            var s = 0
            var e = buf.count
            while s < e {
                let b = buf[s]
                if b >= 0x80 { return nil }
                if !isASCIIWhitespace(b) { break }
                s += 1
            }
            while e > s {
                let b = buf[e - 1]
                if b >= 0x80 { return nil }
                if !isASCIIWhitespace(b) { break }
                e -= 1
            }
            guard s < e else { return .some(nil) }
            var colon = -1
            var i = s
            while i < e {
                let b = buf[i]
                if b >= 0x80 { return nil }
                if b == 0x3A {
                    if colon >= 0 { return .some(nil) } // > 1 colon
                    colon = i
                }
                i += 1
            }
            let portStart: Int
            if colon < 0 {
                portStart = s
            } else {
                let hostLen = colon - s
                if hostLen == 9 {
                    let isLoopback = buf[s] == 0x31 && buf[s + 1] == 0x32 && buf[s + 2] == 0x37 && buf[s + 3] == 0x2E
                        && buf[s + 4] == 0x30 && buf[s + 5] == 0x2E && buf[s + 6] == 0x30 && buf[s + 7] == 0x2E && buf[s + 8] == 0x31
                    let isLocalhost = !isLoopback
                        && (buf[s] | 0x20) == 0x6C && (buf[s + 1] | 0x20) == 0x6F && (buf[s + 2] | 0x20) == 0x63
                        && (buf[s + 3] | 0x20) == 0x61 && (buf[s + 4] | 0x20) == 0x6C && (buf[s + 5] | 0x20) == 0x68
                        && (buf[s + 6] | 0x20) == 0x6F && (buf[s + 7] | 0x20) == 0x73 && (buf[s + 8] | 0x20) == 0x74
                        && (buf[s] &- 0x41 < 26 || buf[s] &- 0x61 < 26)
                    guard isLoopback || (isLocalhost && Self.allASCIIAlpha(buf, s, colon)) else { return .some(nil) }
                } else {
                    return .some(nil)
                }
                portStart = colon + 1
            }
            guard portStart < e else { return .some(nil) }
            var acc: UInt32 = 0
            var p = portStart
            while p < e {
                let d = buf[p] &- 0x30
                guard d < 10 else { return .some(nil) }
                acc = acc &* 10 &+ UInt32(d)
                guard acc <= 65535 else { return .some(nil) }
                p += 1
            }
            return .some(UInt16(acc))
        } ?? nil
        if let fast { return fast }
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        let portText: Substring
        switch parts.count {
        case 1: portText = parts[0]
        case 2 where ["127.0.0.1", "localhost"].contains(parts[0].lowercased()): portText = parts[1]
        default: return nil
        }
        return UInt16(portText)
    }

    @inline(__always)
    private static func allASCIIAlpha(_ buf: UnsafeBufferPointer<UInt8>, _ s: Int, _ e: Int) -> Bool {
        var i = s
        while i < e {
            let f = buf[i] | 0x20
            if (f &- 0x61) >= 26 { return false }
            i += 1
        }
        return true
    }

    private struct QueryFields {
        var address: String?
        var url: String?
        var secretFile: String?
        var machine: String?
    }

    private static func scanQuery(_ query: String) -> QueryFields {
        let decode: (UnsafeBufferPointer<UInt8>) -> QueryFields = { buf in
            var out = QueryFields()
            var seenAddress = false, seenURL = false, seenSecret = false, seenMachine = false
            let count = buf.count
            var i = 0
            while i <= count {
                var end = i
                var eqPos = -1
                while end < count && buf[end] != 0x26 { // '&'
                    if buf[end] == 0x3D && eqPos < 0 { eqPos = end } // '='
                    end += 1
                }
                let nameEnd = eqPos >= 0 ? eqPos : end
                let nameLen = nameEnd - i
                @inline(__always) func valString() -> String? {
                    guard eqPos >= 0 else { return nil }
                    return String(decoding: UnsafeBufferPointer(rebasing: buf[(eqPos + 1)..<end]), as: UTF8.self)
                }
                if nameLen == 7 && !seenAddress && match(buf, i, "address") {
                    seenAddress = true; out.address = valString()
                } else if nameLen == 3 && !seenURL && match(buf, i, "url") {
                    seenURL = true; out.url = valString()
                } else if nameLen == 11 && !seenSecret && match(buf, i, "secret_file") {
                    seenSecret = true; out.secretFile = valString()
                } else if nameLen == 7 && !seenMachine && match(buf, i, "machine") {
                    seenMachine = true; out.machine = valString()
                }
                if end == count { break }
                i = end + 1
            }
            return out
        }
        if let res = query.utf8.withContiguousStorageIfAvailable(decode) { return res }
        return Array(query.utf8).withUnsafeBufferPointer(decode)
    }

    @inline(__always)
    private static func match(_ buf: UnsafeBufferPointer<UInt8>, _ start: Int, _ lit: StaticString) -> Bool {
        lit.withUTF8Buffer { litBuf in
            guard let b = buf.baseAddress, let l = litBuf.baseAddress else { return false }
            return memcmp(b + start, l, litBuf.count) == 0
        }
    }

    private static func isSafeQueryValue(_ text: String) -> Bool {
        for b in text.utf8 {
            let ok = (b &- 0x30) < 10 || (b &- 0x41) < 26 || (b &- 0x61) < 26
                || b == 0x2D || b == 0x2E || b == 0x5F || b == 0x7E || b == 0x3A || b == 0x2F
            if !ok { return false }
        }
        return true
    }
}
#endif
