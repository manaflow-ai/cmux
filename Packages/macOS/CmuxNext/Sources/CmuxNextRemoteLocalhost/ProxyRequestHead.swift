public import Foundation

/// The request head Chromium sends to an HTTP proxy: `CONNECT host:port`
/// (HTTPS, WebSocket, HTTP/2 over TLS) or an absolute-form request
/// (`GET http://localhost:3000/path HTTP/1.1`) for plain HTTP.
public struct ProxyRequestHead: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// Byte tunnel after `200 Connection Established`.
        case connect
        /// Forwarded as origin form with `Connection: close`, then a tunnel.
        case forward
    }

    public var kind: Kind
    public var method: String
    public var host: String
    public var port: UInt16
    /// Origin-form path with query (forward only).
    public var path: String
    public var version: String
    /// Header fields in order, names as sent.
    public var headers: [(name: String, value: String)]

    /// Longest head the proxy reads before refusing (Chromium sends far less).
    public static let maxBytes = 16 * 1024

    public enum ParseError: Error, Sendable, Equatable {
        /// No blank line yet: read more.
        case incomplete
        case tooLarge
        case malformed(String)
        /// A scheme the proxy does not forward (only http absolute form).
        case unsupportedScheme(String)
    }

    /// Byte offset of `\r\n\r\n` from the start of `data`, without allocating a needle `Data`.
    static func findHeaderEnd(in data: Data) -> Int? {
        data.withUnsafeBytes { raw in
            let buf = raw.bindMemory(to: UInt8.self)
            guard buf.count >= 4 else { return nil }
            let limit = buf.count &- 3
            var i = 0
            while i < limit {
                if buf[i] == 0x0D && buf[i &+ 1] == 0x0A && buf[i &+ 2] == 0x0D && buf[i &+ 3] == 0x0A {
                    return i
                }
                i &+= 1
            }
            return nil
        }
    }

    /// Parses a head from the start of `buffer`. Returns the head and the
    /// number of bytes it used; the rest is body or tunnel payload.
    public static func parse(_ buffer: Data) throws(ParseError) -> (ProxyRequestHead, Int) {
        guard let endOffset = findHeaderEnd(in: buffer) else {
            throw buffer.count > maxBytes ? .tooLarge : .incomplete
        }
        let consumed = endOffset + 4
        guard consumed <= maxBytes else { throw .tooLarge }
        let parsed: Result<ProxyRequestHead, ParseError> = buffer.withUnsafeBytes { raw in
            let buf = raw.bindMemory(to: UInt8.self)
            var isPureASCII = true
            var check = 0
            while check < endOffset {
                if buf[check] >= 0x80 { isPureASCII = false; break }
                check &+= 1
            }
            if !isPureASCII {
                let sliceEnd = buffer.index(buffer.startIndex, offsetBy: endOffset)
                guard String(data: buffer[buffer.startIndex..<sliceEnd], encoding: .utf8) != nil else {
                    return .failure(.malformed("head is not UTF-8"))
                }
            }
            let firstEnd = nextCRLF(in: buf, from: 0, limit: endOffset)
            let mSpan: (Int, Int), tSpan: (Int, Int), vSpan: (Int, Int)
            do throws(ParseError) {
                (mSpan, tSpan, vSpan) = try parseRequestLine(buf, end: firstEnd)
            } catch {
                return .failure(error)
            }
            let version = decodeSlice(buf, vSpan.0, vSpan.1)
            guard version == "HTTP/1.1" || version == "HTTP/1.0" else { return .failure(.malformed("version \(version)")) }
            let method = decodeSlice(buf, mSpan.0, mSpan.1)

            var headers: [(String, String)] = []
            headers.reserveCapacity(12)
            var pos = firstEnd &+ 2
            while pos <= endOffset {
                let lineEnd = nextCRLF(in: buf, from: pos, limit: endOffset)
                var colon = -1, k = pos
                while k < lineEnd {
                    if buf[k] == 0x3A { colon = k; break }
                    k &+= 1
                }
                guard colon > pos else { return .failure(.malformed("header")) }
                var j = pos
                while j < colon {
                    let b = buf[j]
                    if b == 0x20 || b == 0x09 { return .failure(.malformed("header name")) }
                    j &+= 1
                }
                let name = decodeSlice(buf, pos, colon)
                var vStart = colon &+ 1, vEnd = lineEnd
                let value: String
                if isPureASCII {
                    while vStart < vEnd && (buf[vStart] == 0x20 || buf[vStart] == 0x09) { vStart &+= 1 }
                    while vEnd > vStart && (buf[vEnd &- 1] == 0x20 || buf[vEnd &- 1] == 0x09) { vEnd &-= 1 }
                    value = decodeSlice(buf, vStart, vEnd)
                } else {
                    value = decodeSlice(buf, vStart, vEnd).trimmingCharacters(in: .whitespaces)
                }
                headers.append((name, value))
                if lineEnd == endOffset { break }
                pos = lineEnd &+ 2
            }

            if method == "CONNECT" {
                do throws(ParseError) {
                    let (host, port) = try authority(decodeSlice(buf, tSpan.0, tSpan.1), defaultPort: nil)
                    return .success(ProxyRequestHead(kind: .connect, method: method, host: host, port: port, path: "",
                                                     version: version, headers: headers))
                } catch {
                    return .failure(error)
                }
            }
            if isPureASCII, let fast = parseFastHTTPTarget(buf, start: tSpan.0, end: tSpan.1) {
                return .success(ProxyRequestHead(kind: .forward, method: method, host: fast.host, port: fast.port,
                                                 path: fast.path, version: version, headers: headers))
            }
            let target = decodeSlice(buf, tSpan.0, tSpan.1)
            guard let components = URLComponents(string: target), let scheme = components.scheme?.lowercased() else {
                return .failure(.malformed("absolute-form target"))
            }
            guard scheme == "http" else { return .failure(.unsupportedScheme(scheme)) }
            guard let rawHost = components.percentEncodedHost, !rawHost.isEmpty else { return .failure(.malformed("host")) }
            let port = components.port ?? 80
            guard (1...65535).contains(port) else { return .failure(.malformed("port")) }
            var path = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
            if let query = components.percentEncodedQuery { path += "?" + query }
            let host = rawHost.hasPrefix("[") ? String(rawHost.dropFirst().dropLast()) : rawHost
            return .success(ProxyRequestHead(kind: .forward, method: method, host: host, port: UInt16(port), path: path,
                                             version: version, headers: headers))
        }
        return (try parsed.get(), consumed)
    }

    /// The `Proxy-Authorization` value, if any.
    public var proxyAuthorization: String? {
        headers.first { Self.asciiEqualsCI($0.name, "proxy-authorization") }?.value
    }

    /// The head to send to the origin: origin form, no proxy or hop-by-hop
    /// fields, `Connection: close` so the proxy connection carries exactly
    /// one request.
    public func originHead() -> Data {
        var out: [UInt8] = []
        out.reserveCapacity(method.utf8.count + path.utf8.count + version.utf8.count + headers.count * 40 + 32)
        out.append(contentsOf: method.utf8)
        out.append(0x20)
        out.append(contentsOf: path.utf8)
        out.append(0x20)
        out.append(contentsOf: version.utf8)
        out.append(0x0D); out.append(0x0A)
        for (name, value) in headers where !Self.isDroppedOriginHeader(name) {
            out.append(contentsOf: name.utf8)
            out.append(0x3A); out.append(0x20)
            out.append(contentsOf: value.utf8)
            out.append(0x0D); out.append(0x0A)
        }
        out.append(contentsOf: "Connection: close\r\n\r\n".utf8)
        return Data(out)
    }

    public static func == (lhs: ProxyRequestHead, rhs: ProxyRequestHead) -> Bool {
        guard lhs.kind == rhs.kind && lhs.method == rhs.method && lhs.host == rhs.host && lhs.port == rhs.port
            && lhs.path == rhs.path && lhs.version == rhs.version
            && lhs.headers.count == rhs.headers.count else { return false }
        for i in 0..<lhs.headers.count {
            if lhs.headers[i].name != rhs.headers[i].name || lhs.headers[i].value != rhs.headers[i].value { return false }
        }
        return true
    }

    @inline(__always)
    static func asciiEqualsCI(_ text: String, _ lowerLit: StaticString) -> Bool {
        let len = lowerLit.utf8CodeUnitCount, ptr = lowerLit.utf8Start
        if let fast = text.utf8.withContiguousStorageIfAvailable({ buf -> Bool in
            guard buf.count == len else { return false }
            var i = 0
            while i < len {
                let b = buf[i]
                let lb = (b >= 0x41 && b <= 0x5A) ? (b &+ 0x20) : b
                if lb != ptr[i] { return false }
                i &+= 1
            }
            return true
        }) { return fast }
        var it = text.utf8.makeIterator(), i = 0
        while i < len {
            guard let b = it.next() else { return false }
            let lb = (b >= 0x41 && b <= 0x5A) ? (b &+ 0x20) : b
            if lb != ptr[i] { return false }
            i &+= 1
        }
        return it.next() == nil
    }

    @inline(__always)
    private static func isDroppedOriginHeader(_ name: String) -> Bool {
        switch name.utf8.count {
        case 10: return asciiEqualsCI(name, "connection") || asciiEqualsCI(name, "keep-alive")
        case 16: return asciiEqualsCI(name, "proxy-connection")
        case 19: return asciiEqualsCI(name, "proxy-authorization")
        default: return false
        }
    }

    @inline(__always)
    private static func nextCRLF(in buf: UnsafeBufferPointer<UInt8>, from start: Int, limit: Int) -> Int {
        var i = start
        while i &+ 1 < limit {
            if buf[i] == 0x0D && buf[i &+ 1] == 0x0A { return i }
            i &+= 1
        }
        return limit
    }

    @inline(__always)
    private static func decodeSlice(_ buf: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int) -> String {
        start < end ? String(decoding: UnsafeBufferPointer(rebasing: buf[start..<end]), as: UTF8.self) : ""
    }

    private static func parseRequestLine(
        _ buf: UnsafeBufferPointer<UInt8>, end: Int
    ) throws(ParseError) -> ((Int, Int), (Int, Int), (Int, Int)) {
        var i = 0
        func nextToken() -> (Int, Int)? {
            while i < end && buf[i] == 0x20 { i &+= 1 }
            guard i < end else { return nil }
            let start = i
            while i < end && buf[i] != 0x20 { i &+= 1 }
            return (start, i)
        }
        guard let t0 = nextToken(), let t1 = nextToken(), let t2 = nextToken(), nextToken() == nil else {
            throw .malformed("request line")
        }
        return (t0, t1, t2)
    }

    /// Fast path for standard ASCII `http://host[:port][/path][?query]` without allocating `URLComponents`.
    /// Returns `nil` for any unusual character/form so the caller falls back to `URLComponents`.
    private static func parseFastHTTPTarget(
        _ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int
    ) -> (host: String, port: UInt16, path: String)? {
        guard end &- start >= 8 else { return nil }
        let b0 = buf[start], b1 = buf[start &+ 1], b2 = buf[start &+ 2], b3 = buf[start &+ 3]
        guard (b0 | 0x20) == 0x68 && (b1 | 0x20) == 0x74 && (b2 | 0x20) == 0x74 && (b3 | 0x20) == 0x70
            && buf[start &+ 4] == 0x3A && buf[start &+ 5] == 0x2F && buf[start &+ 6] == 0x2F else { return nil }
        let hostStart = start &+ 7
        var i = hostStart
        while i < end {
            let b = buf[i]
            if b == 0x3A || b == 0x2F || b == 0x3F { break }
            let ok = (b >= 0x61 && b <= 0x7A) || (b >= 0x41 && b <= 0x5A) || (b >= 0x30 && b <= 0x39)
                || b == 0x2D || b == 0x2E
            if !ok { return nil }
            i &+= 1
        }
        let hostEnd = i
        guard hostEnd > hostStart else { return nil }
        var portValue = 80
        if i < end && buf[i] == 0x3A {
            i &+= 1
            let pStart = i
            var p = 0
            while i < end && buf[i] != 0x2F && buf[i] != 0x3F {
                let b = buf[i]
                guard b >= 0x30 && b <= 0x39 else { return nil }
                p = p * 10 + Int(b &- 0x30)
                if p > 65535 { return nil }
                i &+= 1
            }
            guard i > pStart && p >= 1 else { return nil }
            portValue = p
        }
        var k = i
        while k < end {
            let b = buf[k]
            // Reject fragments, percent-encoding, whitespace, control, or unsafe URL characters -> fallback.
            if b <= 0x20 || b >= 0x7F || b == 0x23 || b == 0x25 || b == 0x22 || b == 0x3C || b == 0x3E
                || b == 0x5B || b == 0x5C || b == 0x5D || b == 0x5E || b == 0x60 || b == 0x7B || b == 0x7C || b == 0x7D {
                return nil
            }
            k &+= 1
        }
        let host = decodeSlice(buf, hostStart, hostEnd)
        let path: String
        if i == end {
            path = "/"
        } else if buf[i] == 0x3F {
            path = "/" + decodeSlice(buf, i, end)
        } else {
            path = decodeSlice(buf, i, end)
        }
        return (host, UInt16(portValue), path)
    }

    /// `host:port` or `[v6]:port`.
    private static func authority(_ text: String, defaultPort: UInt16?) throws(ParseError) -> (String, UInt16) {
        let host: Substring, portText: Substring?
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { throw .malformed("authority") }
            host = text[text.index(after: text.startIndex)..<close]
            let rest = text[text.index(after: close)...]
            portText = rest.hasPrefix(":") ? rest.dropFirst() : (rest.isEmpty ? nil : rest)
        } else {
            let parts = text.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count <= 2 else { throw .malformed("authority") }
            host = parts[0]
            portText = parts.count == 2 ? parts[1] : nil
        }
        guard !host.isEmpty else { throw .malformed("authority host") }
        guard let port = portText.flatMap({ UInt16($0) }) ?? defaultPort, port != 0 else { throw .malformed("authority port") }
        return (String(host), port)
    }
}
