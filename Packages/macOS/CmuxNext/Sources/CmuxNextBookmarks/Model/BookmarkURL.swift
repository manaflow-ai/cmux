public import Foundation

/// URL rules for bookmarks: what counts as the same page, what the
/// favicon cache key is, and how a URL reads in a list.
public nonisolated enum BookmarkURL {
    /// Bookmarks compare canonical URLs: scheme and host are case-insensitive
    /// and an empty path is `/`. Fragments and queries count.
    public static func key(_ url: URL) -> String {
        if url.baseURL == nil, let fast = fastCanonicalKey(url.absoluteString) { return fast }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        components.scheme = components.scheme?.lowercased()
        if let host = components.host { components.host = host.lowercased() }
        if components.host != nil, components.path.isEmpty { components.path = "/" }
        return components.string ?? url.absoluteString
    }

    /// The origin (`scheme://host[:port]`), the favicon cache key.
    public static func faviconKey(for url: URL) -> String? {
        guard let rawScheme = url.scheme, let rawHost = url.host(), !rawHost.isEmpty else { return nil }
        let scheme = lowercaseFast(rawScheme)
        let host = lowercaseFast(rawHost)
        if let port = url.port { return "\(scheme)://\(host):\(port)" }
        var out = ""
        out.reserveCapacity(scheme.utf8.count + 3 + host.utf8.count)
        out.append(scheme)
        out.append("://")
        out.append(host)
        return out
    }

    /// `github.com/foo` for `https://github.com/foo`; other schemes stay whole.
    public static func displayText(_ url: URL) -> String {
        let text = url.absoluteString
        let utf8 = text.utf8
        let prefixLen: Int
        if hasASCIIPrefix(utf8, "https://") {
            prefixLen = 8
        } else if hasASCIIPrefix(utf8, "http://") {
            prefixLen = 7
        } else {
            return text
        }
        var start = utf8.index(utf8.startIndex, offsetBy: prefixLen)
        let end = utf8.endIndex
        if hasASCIIPrefix(utf8[start..<end], "www.") {
            start = utf8.index(start, offsetBy: 4)
        }
        var trimmedEnd = end
        if start < end {
            let last = utf8.index(before: end)
            if utf8[last] == 0x2F, utf8[start..<end].firstIndex(of: 0x2F) == last {
                trimmedEnd = last
            }
        }
        return String(decoding: utf8[start..<trimmedEnd], as: UTF8.self)
    }

    /// A URL a bookmark may hold: absolute, with a scheme.
    public static func isValid(_ url: URL) -> Bool {
        guard let scheme = url.scheme, !scheme.isEmpty else { return false }
        return url.absoluteString.utf8.count <= BookmarkLimits.urlBytes
    }

    /// A URL the user typed in an edit field, else nil. Text without a
    /// scheme gets `https://` (`example.com` becomes `https://example.com`).
    public static func parse(_ text: String) -> URL? {
        let trimmed = trimWhitespaceAndNewlines(text)
        let utf8 = trimmed.utf8
        guard !utf8.isEmpty, !utf8.contains(0x20) else { return nil }
        if let colon = utf8.firstIndex(of: 0x3A) {
            let schemeSlice = utf8[utf8.startIndex..<colon]
            let restStart = utf8.index(after: colon)
            let restSlice = utf8[restStart..<utf8.endIndex]
            let startsWithDoubleSlash = restSlice.count >= 2 && restSlice[restStart] == 0x2F && restSlice[utf8.index(after: restStart)] == 0x2F
            var isPort = false
            if !restSlice.isEmpty && !startsWithDoubleSlash {
                let firstRest = restSlice[restStart]
                if firstRest >= 0x30 && firstRest <= 0x39 {
                    isPort = true
                } else if firstRest >= 0x80 {
                    let rest = trimmed[trimmed.index(after: colon)...]
                    isPort = rest.first?.isNumber == true
                }
            }
            if !isPort, isValidScheme(schemeSlice, in: trimmed, colon: colon), let url = URL(string: trimmed), isValid(url) {
                return url
            }
            if isPort { return URL(string: "http://" + trimmed) }
        }
        guard utf8.contains(0x2E) || utf8.starts(with: "localhost".utf8) else { return nil }
        return URL(string: "https://" + trimmed)
    }

    private static func fastCanonicalKey(_ raw: String) -> String? {
        let utf8 = raw.utf8
        let start = utf8.startIndex
        let end = utf8.endIndex
        guard let colon = utf8.firstIndex(of: 0x3A), colon > start else { return nil }
        var schemeNeedsLower = false
        var idx = start
        while idx < colon {
            let b = utf8[idx]
            if b >= 0x41 && b <= 0x5A {
                schemeNeedsLower = true
            } else if !((b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) || b == 0x2B || b == 0x2D || b == 0x2E) {
                return nil
            }
            idx = utf8.index(after: idx)
        }
        let s1 = utf8.index(after: colon)
        guard s1 < end, utf8[s1] == 0x2F else { return nil }
        let s2 = utf8.index(after: s1)
        guard s2 < end, utf8[s2] == 0x2F else { return nil }
        let authStart = utf8.index(after: s2)
        var authEnd = authStart
        var hostEnd: String.UTF8View.Index?
        var hostNeedsLower = false
        while authEnd < end {
            let b = utf8[authEnd]
            if b == 0x2F || b == 0x3F || b == 0x23 { break }
            if b >= 0x80 || b <= 0x20 || b == 0x40 || b == 0x5B || b == 0x5D || b == 0x25 { return nil }
            if b == 0x3A {
                if hostEnd != nil { return nil }
                hostEnd = authEnd
            } else if hostEnd != nil {
                guard b >= 0x30 && b <= 0x39 else { return nil }
            } else if b >= 0x41 && b <= 0x5A {
                hostNeedsLower = true
            }
            authEnd = utf8.index(after: authEnd)
        }
        let effectiveHostEnd = hostEnd ?? authEnd
        guard effectiveHostEnd > authStart else { return nil }
        let needsSlash = authEnd == end || utf8[authEnd] != 0x2F
        if !schemeNeedsLower && !hostNeedsLower && !needsSlash { return raw }
        var out: [UInt8] = []
        out.reserveCapacity(utf8.count + (needsSlash ? 1 : 0))
        idx = start
        while idx < colon {
            let b = utf8[idx]
            out.append((b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b)
            idx = utf8.index(after: idx)
        }
        out.append(0x3A); out.append(0x2F); out.append(0x2F)
        idx = authStart
        while idx < effectiveHostEnd {
            let b = utf8[idx]
            out.append((b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b)
            idx = utf8.index(after: idx)
        }
        if effectiveHostEnd < authEnd { out.append(contentsOf: utf8[effectiveHostEnd..<authEnd]) }
        if needsSlash { out.append(0x2F) }
        if authEnd < end { out.append(contentsOf: utf8[authEnd..<end]) }
        return String(decoding: out, as: UTF8.self)
    }

    private static func hasASCIIPrefix<C: Collection>(_ slice: C, _ lower: StaticString) -> Bool where C.Element == UInt8 {
        lower.withUTF8Buffer { target in
            guard slice.count >= target.count else { return false }
            var idx = slice.startIndex
            for t in target {
                let b = slice[idx]
                if ((b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b) != t { return false }
                idx = slice.index(after: idx)
            }
            return true
        }
    }

    private static func lowercaseFast(_ text: String) -> String {
        var needsLower = false
        for b in text.utf8 {
            if b >= 0x80 { return text.lowercased() }
            if b >= 0x41 && b <= 0x5A { needsLower = true }
        }
        guard needsLower else { return text }
        var out = [UInt8](repeating: 0, count: text.utf8.count)
        var i = 0
        for b in text.utf8 { out[i] = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b; i += 1 }
        return String(decoding: out, as: UTF8.self)
    }

    private static func trimWhitespaceAndNewlines(_ text: String) -> String {
        let utf8 = text.utf8
        var start = utf8.startIndex, end = utf8.endIndex
        @inline(__always) func isWS(_ b: UInt8) -> Bool { b == 0x20 || (b >= 0x09 && b <= 0x0D) }
        while start < end, isWS(utf8[start]) { start = utf8.index(after: start) }
        while end > start {
            let p = utf8.index(before: end)
            if isWS(utf8[p]) { end = p } else { break }
        }
        if start < end, utf8[start] >= 0x80 || utf8[utf8.index(before: end)] >= 0x80 {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if start == utf8.startIndex && end == utf8.endIndex { return text }
        return String(decoding: utf8[start..<end], as: UTF8.self)
    }

    private static func isValidScheme(_ slice: Substring.UTF8View, in text: String, colon: String.Index) -> Bool {
        for b in slice {
            if b >= 0x80 {
                return text[..<colon].allSatisfy { $0.isLetter || $0.isNumber || "+-.".contains($0) }
            }
            if !((b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39)
                 || b == 0x2B || b == 0x2D || b == 0x2E) {
                return false
            }
        }
        return true
    }
}

/// Size limits shared with the daemon (bookmarks.md section 1).
public nonisolated enum BookmarkLimits {
    public static let urlBytes = 65_536
}
