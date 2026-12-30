public import Foundation
import CmuxNextBrowserCore
import CmuxNextCompat

/// Which live browser tab of a pane a page-requested tab reuses instead of opening a duplicate
/// (#17444): the first, in strip order, that shows the same page (``samePage(_:_:)``) in the
/// same browser profile and engine. A foreground reuse loads the requested address when its
/// fragment differs, so a link to a section still opens at it. Explicit Duplicate Tab does not
/// come here (BrowserTabDuplicate).
public nonisolated struct BrowserTabMatch: Equatable, Sendable {
    /// One live browser tab of the pane: its record id, engine (nil: WebKit, the record's
    /// default), browser profile id and the page it shows (the live page's, else the record's).
    public nonisolated struct Candidate: Equatable, Sendable {
        public let id: String
        public let engine: String?
        public let profile: String
        public let shown: URL?

        public init(id: String, engine: String?, profile: String, shown: URL?) {
            (self.id, self.engine, self.profile, self.shown) = (id, engine, profile, shown)
        }
    }

    /// The address the page asked for.
    public let url: URL
    /// The engine of the page that asked (the new tab's engine).
    public let engine: String
    /// The browser profile id the new tab would get.
    public let profile: String

    /// `profile` nil is the default profile.
    public init(url: URL, engine: String, profile: String?) {
        (self.url, self.engine, self.profile) = (url, engine, profile ?? BrowserProfileRecord.defaultID)
    }

    /// The first of `candidates` (a pane's live browser tabs in strip order) that shows this page.
    public func first(in candidates: some Sequence<Candidate>) -> Candidate? {
        let targetKey = Self.preparedKey(url)
        guard let targetKey else { return nil }
        return candidates.first { tab in
            guard tab.profile == profile,
                  (tab.engine ?? DaemonBrowserEngine.webkit.rawValue) == engine,
                  let shown = tab.shown else { return false }
            return Self.matchesPrepared(shown, target: targetKey)
        }
    }

    /// Whether a foreground reuse of `tab` loads `url`: only its fragment differs from the page shown.
    public func navigates(_ tab: Candidate) -> Bool { tab.shown?.fragment != url.fragment }

    /// Whether two URLs are the same page: scheme and host compare
    /// case-insensitively, a trailing slash and the fragment are ignored.
    public static func samePage(_ a: URL, _ b: URL) -> Bool {
        if a.baseURL == nil && b.baseURL == nil {
            let sa = a.absoluteString, sb = b.absoluteString
            if let fast = fastSamePageASCII(sa, sb) { return fast }
        }
        guard let left = fallbackKey(a) else { return false }
        return left == fallbackKey(b)
    }

    private enum PreparedKey {
        case fastASCII(String, FastSpans)
        case fallback(String)
    }

    private struct FastSpans {
        let schemeEnd: Int
        let hostStart: Int
        let hostEnd: Int
        let portEnd: Int
        let pathStart: Int
        let pathEnd: Int
        let queryStart: Int
        let queryEnd: Int
    }

    private static func preparedKey(_ url: URL) -> PreparedKey? {
        if url.baseURL == nil {
            let raw = url.absoluteString
            if let spans = parseFastSpans(raw) { return .fastASCII(raw, spans) }
        }
        return fallbackKey(url).map(PreparedKey.fallback)
    }

    private static func matchesPrepared(_ candidate: URL, target: PreparedKey) -> Bool {
        switch target {
        case let .fastASCII(targetRaw, targetSpans):
            if candidate.baseURL == nil {
                let candRaw = candidate.absoluteString
                if let candSpans = parseFastSpans(candRaw) {
                    return equalSpans(candRaw, candSpans, targetRaw, targetSpans)
                }
            }
            guard let left = fallbackKey(candidate) else { return false }
            return left == normalizedString(from: targetRaw, spans: targetSpans)
        case let .fallback(targetKey):
            return fallbackKey(candidate) == targetKey
        }
    }

    private static func fallbackKey(_ url: URL) -> String? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.fragment = nil
        parts.scheme = parts.scheme?.lowercased()
        parts.host = parts.host?.lowercased()
        if parts.path.count > 1, parts.path.hasSuffix("/") { parts.path.removeLast() }
        if parts.path.isEmpty, parts.host != nil { parts.path = "/" }
        return parts.string
    }

    private static func fastSamePageASCII(_ a: String, _ b: String) -> Bool? {
        guard let sa = parseFastSpans(a), let sb = parseFastSpans(b) else { return nil }
        return equalSpans(a, sa, b, sb)
    }

    /// Parses pure-ASCII `scheme://host[:port][path][?query][#fragment]` when `URLComponents`
    /// produces the exact same canonicalization (no userinfo, IPv6 brackets, percent-encoded host/path-trim, or leading-zero port).
    private static func parseFastSpans(_ s: String) -> FastSpans? {
        var copy = s
        return copy.withUTF8 { buf in
            let n = buf.count
            guard n >= 4 else { return nil }
            var end = n
            var i = 0
            while i < n {
                let c = buf[i]
                if c == 0x23 { end = i; break } // "#"
                if c < 0x21 || c >= 0x7F { return nil }
                i += 1
            }
            // Scheme: [A-Za-z][A-Za-z0-9+.-]* followed by "://"
            let first = buf[0]
            guard (first >= 0x41 && first <= 0x5A) || (first >= 0x61 && first <= 0x7A) else { return nil }
            var schemeEnd = 1
            while schemeEnd < end {
                let c = buf[schemeEnd]
                if c == 0x3A { break }
                let ok = (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A)
                    || (c >= 0x30 && c <= 0x39) || c == 0x2B || c == 0x2D || c == 0x2E
                guard ok else { return nil }
                schemeEnd += 1
            }
            guard schemeEnd + 3 <= end, buf[schemeEnd] == 0x3A, buf[schemeEnd + 1] == 0x2F, buf[schemeEnd + 2] == 0x2F else { return nil }
            let hostStart = schemeEnd + 3
            var authEnd = hostStart
            var colonIdx = -1
            while authEnd < end {
                let c = buf[authEnd]
                if c == 0x2F || c == 0x3F { break }
                if c == 0x40 || c == 0x5B || c == 0x5D || c == 0x25 { return nil }
                if c == 0x3A {
                    if colonIdx != -1 { return nil }
                    colonIdx = authEnd
                }
                authEnd += 1
            }
            let hostEnd = colonIdx == -1 ? authEnd : colonIdx
            guard hostEnd > hostStart else { return nil }
            if colonIdx != -1 {
                let portStart = colonIdx + 1
                guard portStart < authEnd else { return nil }
                if buf[portStart] == 0x30 { return nil } // leading zero / port 0 normalized by URLComponents
                for p in portStart..<authEnd where buf[p] < 0x30 || buf[p] > 0x39 { return nil }
            }
            let pathStart = authEnd
            var queryStart = end
            var hasPercentInPath = false
            var p = pathStart
            while p < end {
                let c = buf[p]
                if c == 0x3F { queryStart = p; break }
                if c == 0x25 { hasPercentInPath = true }
                p += 1
            }
            var pathEnd = queryStart
            if pathEnd - pathStart > 1, buf[pathEnd - 1] == 0x2F {
                // `parts.path.removeLast()` re-encodes percent sequences; defer when path contains "%".
                if hasPercentInPath { return nil }
                pathEnd -= 1
            }
            return FastSpans(schemeEnd: schemeEnd, hostStart: hostStart, hostEnd: hostEnd, portEnd: authEnd,
                             pathStart: pathStart, pathEnd: pathEnd, queryStart: queryStart, queryEnd: end)
        }
    }

    private static func equalSpans(_ a: String, _ sa: FastSpans, _ b: String, _ sb: FastSpans) -> Bool {
        let pathLenA = sa.pathEnd - sa.pathStart
        let pathLenB = sb.pathEnd - sb.pathStart
        let normPathLenA = pathLenA == 0 ? 1 : pathLenA
        let normPathLenB = pathLenB == 0 ? 1 : pathLenB
        guard sa.schemeEnd == sb.schemeEnd,
              sa.hostEnd - sa.hostStart == sb.hostEnd - sb.hostStart,
              sa.portEnd - sa.hostEnd == sb.portEnd - sb.hostEnd,
              normPathLenA == normPathLenB,
              sa.queryEnd - sa.queryStart == sb.queryEnd - sb.queryStart else { return false }
        var ca = a, cb = b
        return ca.withUTF8 { ba in
            cb.withUTF8 { bb in
                // Scheme (case-insensitive ASCII)
                for i in 0..<sa.schemeEnd {
                    if asciiLower(ba[i]) != asciiLower(bb[i]) { return false }
                }
                // Host (case-insensitive ASCII)
                let hostLen = sa.hostEnd - sa.hostStart
                for i in 0..<hostLen {
                    if asciiLower(ba[sa.hostStart + i]) != asciiLower(bb[sb.hostStart + i]) { return false }
                }
                // Port (exact)
                let portLen = sa.portEnd - sa.hostEnd
                for i in 0..<portLen {
                    if ba[sa.hostEnd + i] != bb[sb.hostEnd + i] { return false }
                }
                // Path (empty normalized to "/")
                if pathLenA == 0 || pathLenB == 0 {
                    if pathLenA == 1 && ba[sa.pathStart] != 0x2F { return false }
                    if pathLenB == 1 && bb[sb.pathStart] != 0x2F { return false }
                } else {
                    for i in 0..<pathLenA {
                        if ba[sa.pathStart + i] != bb[sb.pathStart + i] { return false }
                    }
                }
                // Query (exact)
                let queryLen = sa.queryEnd - sa.queryStart
                for i in 0..<queryLen {
                    if ba[sa.queryStart + i] != bb[sb.queryStart + i] { return false }
                }
                return true
            }
        }
    }

    private static func normalizedString(from raw: String, spans: FastSpans) -> String {
        var copy = raw
        return copy.withUTF8 { buf in
            let needSlash = spans.pathEnd == spans.pathStart
            let total = spans.portEnd + (needSlash ? 1 : (spans.pathEnd - spans.pathStart)) + (spans.queryEnd - spans.queryStart)
            return String(unsafeUninitializedCapacity: total) { dst in
                var out = 0
                for i in 0..<spans.schemeEnd { dst[out] = asciiLower(buf[i]); out += 1 }
                dst[out] = 0x3A; dst[out + 1] = 0x2F; dst[out + 2] = 0x2F; out += 3
                for i in spans.hostStart..<spans.hostEnd { dst[out] = asciiLower(buf[i]); out += 1 }
                for i in spans.hostEnd..<spans.portEnd { dst[out] = buf[i]; out += 1 }
                if needSlash {
                    dst[out] = 0x2F; out += 1
                } else {
                    for i in spans.pathStart..<spans.pathEnd { dst[out] = buf[i]; out += 1 }
                }
                for i in spans.queryStart..<spans.queryEnd { dst[out] = buf[i]; out += 1 }
                return out
            }
        }
    }

    @inline(__always)
    private static func asciiLower(_ b: UInt8) -> UInt8 {
        (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
    }
}
