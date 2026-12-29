package import Foundation

/// One parsed filter of ``BrowserURLFilter`` (Chrome's URL filter format).
package nonisolated struct BrowserURLFilterRule: Sendable, Hashable {
    /// Lowercased scheme, nil for any.
    package var scheme: String?
    /// Lowercased host without a trailing dot, empty for any host.
    package var host: String
    /// The host matches its subdomains too (no leading dot, not an IP address).
    package var matchesSubdomains: Bool
    package var port: Int?
    /// Path prefix, empty for any path.
    package var path: String
    /// Query parameters the URL must carry (`name=value`, or `name` for any value).
    package var query: [String]

    /// How specific a filter is, to choose between a block and an allow match.
    package struct Specificity: Comparable, Hashable, Sendable {
        package var host: Int
        package var path: Int
        package var query: Int

        package static func < (a: Specificity, b: Specificity) -> Bool {
            (a.host, a.path, a.query) < (b.host, b.path, b.query)
        }

        package init(host: Int, path: Int, query: Int) {
            self.host = host
            self.path = path
            self.query = query
        }
    }

    package var specificity: Specificity { Specificity(host: host.count, path: path.count, query: query.count) }

    package init?(pattern raw: String) {
        var slice = Self.trimmedSlice(raw)
        guard !slice.isEmpty else { return nil }
        if slice == "*" {
            self.init(scheme: nil, host: "", matchesSubdomains: true, port: nil, path: "", query: [])
            return
        }
        var scheme: String?
        if let range = slice.range(of: "://") {
            let rawScheme = slice[..<range.lowerBound]
            if rawScheme != "*" {
                scheme = Self.asciiLowercased(rawScheme)
            }
            slice = slice[range.upperBound...]
        }
        var query: [String] = []
        if let mark = slice.utf8.firstIndex(of: 0x3F) { // ?
            let qSlice = slice[slice.utf8.index(after: mark)...]
            if !qSlice.isEmpty {
                var segStart = qSlice.utf8.startIndex
                let qEnd = qSlice.utf8.endIndex
                while segStart < qEnd {
                    var segEnd = segStart
                    while segEnd < qEnd, qSlice.utf8[segEnd] != 0x26 {
                        segEnd = qSlice.utf8.index(after: segEnd)
                    }
                    if segEnd > segStart {
                        query.append(String(qSlice[segStart..<segEnd]))
                    }
                    if segEnd < qEnd {
                        segStart = qSlice.utf8.index(after: segEnd)
                    } else {
                        break
                    }
                }
            }
            slice = slice[..<mark]
        }
        var path = ""
        if let slash = slice.utf8.firstIndex(of: 0x2F) { // /
            var pathSlice = slice[slash...]
            slice = slice[..<slash]
            if pathSlice == "/" || pathSlice == "/*" {
                path = ""
            } else {
                if pathSlice.utf8.last == 0x2A { pathSlice = pathSlice.dropLast() }
                path = String(pathSlice)
            }
        }
        var hostSlice = slice
        var port: Int?
        if let colon = hostSlice.utf8.lastIndex(of: 0x3A), hostSlice.utf8.last != 0x5D {
            let afterColon = hostSlice[hostSlice.utf8.index(after: colon)...]
            if let number = Int(afterColon) {
                port = number
                hostSlice = hostSlice[..<colon]
            } else if afterColon == "*" {
                hostSlice = hostSlice[..<colon]
            }
        }
        var subdomains = true
        if hostSlice.utf8.first == 0x2E {
            subdomains = false
            hostSlice = hostSlice[hostSlice.utf8.index(after: hostSlice.utf8.startIndex)...]
        }
        while hostSlice.utf8.last == 0x2E {
            hostSlice = hostSlice[..<hostSlice.utf8.index(before: hostSlice.utf8.endIndex)]
        }
        let host = hostSlice == "*" ? "" : Self.asciiLowercased(hostSlice)
        if Self.isIPAddress(host) { subdomains = false }
        guard !host.utf8.contains(0x2A) else { return nil }
        // "file://*" style filters name a scheme without a host.
        guard !host.isEmpty || scheme != nil || !path.isEmpty || raw.utf8.contains(0x2A) else { return nil }
        self.init(scheme: scheme, host: host, matchesSubdomains: subdomains, port: port, path: path, query: query)
    }

    package init(scheme: String?, host: String, matchesSubdomains: Bool, port: Int?, path: String, query: [String]) {
        self.scheme = scheme
        self.host = host
        self.matchesSubdomains = matchesSubdomains
        self.port = port
        self.path = path
        self.query = query
    }

    package func matches(_ url: URL) -> Bool {
        let rawScheme = url.scheme
        if let scheme, !Self.asciiLowerEquals(rawScheme ?? "", expected: scheme) { return false }
        if !host.isEmpty {
            let rawHost = url.host(percentEncoded: false) ?? ""
            guard Self.matchesHost(rawHost, ruleHost: host, matchesSubdomains: matchesSubdomains) else { return false }
        }
        if let port, port != (url.port ?? Self.defaultPortASCII(rawScheme)) { return false }
        if !path.isEmpty {
            let encodedPath = url.path(percentEncoded: true)
            let urlPath = encodedPath.isEmpty ? "/" : encodedPath
            guard urlPath.hasPrefix(path) else { return false }
        }
        if !query.isEmpty {
            guard Self.matchesQuery(url, wanted: query) else { return false }
        }
        return true
    }

    package static func defaultPort(_ scheme: String) -> Int? {
        switch scheme {
        case "http", "ws": 80
        case "https", "wss": 443
        case "ftp": 21
        default: nil
        }
    }

    package static func isIPAddress(_ host: String) -> Bool {
        var copy = host
        return copy.withUTF8 { bytes in
            let n = bytes.count
            guard n > 0 else { return false }
            if bytes[0] == 0x5B { return true }
            var idx = 0
            var octets = 0
            while octets < 4 {
                if idx >= n { return false }
                if bytes[idx] == 0x2B { idx += 1 } // Swift UInt8("+1") == 1
                var digits = 0
                var val = 0
                while idx < n, bytes[idx] != 0x2E {
                    let b = bytes[idx]
                    guard b >= 0x30 && b <= 0x39 else { return false }
                    val = val * 10 + Int(b - 0x30)
                    if val > 255 { return false }
                    digits += 1
                    idx += 1
                }
                guard digits > 0 else { return false }
                octets += 1
                if octets < 4 {
                    guard idx < n, bytes[idx] == 0x2E else { return false }
                    idx += 1
                }
            }
            return idx == n
        }
    }

    private static func trimmedSlice(_ raw: String) -> Substring {
        let utf8 = raw.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex
        while start < end, isASCIIWhitespaceOrNewline(utf8[start]) {
            start = utf8.index(after: start)
        }
        while end > start {
            let prev = utf8.index(before: end)
            if isASCIIWhitespaceOrNewline(utf8[prev]) {
                end = prev
            } else {
                break
            }
        }
        if start < end, utf8[start] >= 0x80 || utf8[utf8.index(before: end)] >= 0x80 {
            return Substring(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return raw[start..<end]
    }

    @inline(__always)
    private static func isASCIIWhitespaceOrNewline(_ b: UInt8) -> Bool {
        b == 0x20 || (b >= 0x09 && b <= 0x0D)
    }

    private static func asciiLowercased(_ slice: Substring) -> String {
        let utf8 = slice.utf8
        var hasUpper = false
        for b in utf8 {
            if b >= 0x80 { return slice.lowercased() }
            if b >= 0x41 && b <= 0x5A { hasUpper = true }
        }
        if !hasUpper { return String(slice) }
        return String(unsafeUninitializedCapacity: utf8.count) { dst in
            var i = 0
            for b in utf8 {
                dst[i] = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                i += 1
            }
            return i
        }
    }

    private static func asciiLowerEquals(_ raw: String, expected: String) -> Bool {
        var r = raw
        var e = expected
        let fast: Bool? = r.withUTF8 { rb in
            e.withUTF8 { eb in
                guard rb.count == eb.count else {
                    for b in rb where b >= 0x80 { return nil }
                    return false
                }
                for i in 0..<rb.count {
                    let b = rb[i]
                    if b >= 0x80 { return nil }
                    let norm = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                    if norm != eb[i] { return false }
                }
                return true
            }
        }
        return fast ?? (raw.lowercased() == expected)
    }

    private static func defaultPortASCII(_ rawScheme: String?) -> Int? {
        guard var scheme = rawScheme else { return nil }
        return scheme.withUTF8 { b in
            switch b.count {
            case 2:
                return (b[0] | 0x20) == 0x77 && (b[1] | 0x20) == 0x73 ? 80 : nil
            case 3:
                if (b[0] | 0x20) == 0x77 && (b[1] | 0x20) == 0x73 && (b[2] | 0x20) == 0x73 { return 443 }
                if (b[0] | 0x20) == 0x66 && (b[1] | 0x20) == 0x74 && (b[2] | 0x20) == 0x70 { return 21 }
                return nil
            case 4:
                return (b[0] | 0x20) == 0x68 && (b[1] | 0x20) == 0x74 &&
                       (b[2] | 0x20) == 0x74 && (b[3] | 0x20) == 0x70 ? 80 : nil
            case 5:
                return (b[0] | 0x20) == 0x68 && (b[1] | 0x20) == 0x74 &&
                       (b[2] | 0x20) == 0x74 && (b[3] | 0x20) == 0x70 && (b[4] | 0x20) == 0x73 ? 443 : nil
            default:
                return nil
            }
        }
    }

    private static func matchesHost(_ rawHost: String, ruleHost: String, matchesSubdomains: Bool) -> Bool {
        var u = rawHost
        var h = ruleHost
        let fast: Bool? = u.withUTF8 { ub in
            h.withUTF8 { hb in
                for b in ub where b >= 0x80 { return nil }
                for b in hb where b >= 0x80 { return nil }
                var uStart = 0
                var uEnd = ub.count
                while uEnd > uStart, ub[uEnd - 1] == 0x2E { uEnd -= 1 }
                if uEnd - uStart >= 2 && ub[uStart] == 0x5B && ub[uEnd - 1] == 0x5D {
                    uStart += 1
                    uEnd -= 1
                }
                var bStart = 0
                var bEnd = hb.count
                if bEnd - bStart >= 2 && hb[bStart] == 0x5B && hb[bEnd - 1] == 0x5D {
                    bStart += 1
                    bEnd -= 1
                }
                let uLen = uEnd - uStart
                let bLen = bEnd - bStart
                if uLen == bLen {
                    for i in 0..<uLen {
                        let raw = ub[uStart + i]
                        let norm = (raw >= 0x41 && raw <= 0x5A) ? (raw | 0x20) : raw
                        if norm != hb[bStart + i] { return false }
                    }
                    return true
                }
                if matchesSubdomains && uLen > bLen && ub[uEnd - bLen - 1] == 0x2E {
                    let offset = uEnd - bLen
                    for i in 0..<bLen {
                        let raw = ub[offset + i]
                        let norm = (raw >= 0x41 && raw <= 0x5A) ? (raw | 0x20) : raw
                        if norm != hb[bStart + i] { return false }
                    }
                    return true
                }
                return false
            }
        }
        if let fast { return fast }
        var urlHost = rawHost.lowercased()
        while urlHost.hasSuffix(".") { urlHost.removeLast() }
        if urlHost.hasPrefix("[") && urlHost.hasSuffix("]") { urlHost = String(urlHost.dropFirst().dropLast()) }
        let bare = ruleHost.hasPrefix("[") && ruleHost.hasSuffix("]") ? String(ruleHost.dropFirst().dropLast()) : ruleHost
        return urlHost == bare || (matchesSubdomains && urlHost.hasSuffix("." + bare))
    }

    private static func matchesQuery(_ url: URL, wanted: [String]) -> Bool {
        guard var rawQuery = url.query(percentEncoded: true), !rawQuery.isEmpty else { return false }
        return rawQuery.withUTF8 { qb in
            for item in wanted {
                var w = item
                let matched = w.withUTF8 { wb -> Bool in
                    let wn = wb.count
                    var wStart = 0
                    while wStart < wn, wb[wStart] == 0x3D { wStart += 1 }
                    guard wStart < wn else { return false }
                    var eq = wStart
                    while eq < wn, wb[eq] != 0x3D { eq += 1 }
                    let nameStart = wStart
                    let nameLen = eq - wStart
                    let hasVal = eq + 1 < wn
                    let valStart = eq + 1
                    let valLen = hasVal ? (wn - valStart) : 0
                    var segStart = 0
                    let qn = qb.count
                    while segStart <= qn {
                        var segEnd = segStart
                        while segEnd < qn, qb[segEnd] != 0x26 { segEnd += 1 }
                        var segEq = segStart
                        while segEq < segEnd, qb[segEq] != 0x3D { segEq += 1 }
                        if segEq - segStart == nameLen {
                            var nameMatches = true
                            for i in 0..<nameLen where qb[segStart + i] != wb[nameStart + i] {
                                nameMatches = false
                                break
                            }
                            if nameMatches {
                                if !hasVal { return true }
                                if segEq < segEnd && (segEnd - (segEq + 1)) == valLen {
                                    var valMatches = true
                                    for i in 0..<valLen where qb[segEq + 1 + i] != wb[valStart + i] {
                                        valMatches = false
                                        break
                                    }
                                    if valMatches { return true }
                                }
                            }
                        }
                        if segEnd >= qn { break }
                        segStart = segEnd + 1
                    }
                    return false
                }
                if !matched { return false }
            }
            return true
        }
    }
}
