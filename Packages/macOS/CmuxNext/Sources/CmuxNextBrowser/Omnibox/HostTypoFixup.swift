import Foundation
import CmuxNextCompat

/// Fixes a mistyped top-level domain in text the user typed into the
/// address bar or the palette (`example.con` loads `example.com`), with
/// Firefox's table (`URIFixup.sys.mjs`, `fixupTypos`).
///
/// Only the host's last label changes; scheme, port, path, query and
/// fragment stay as typed. Nothing changes when the last label is a real
/// top-level domain (`TopLevelDomains`), the host ends with an explicit
/// dot, the host is an IP literal or a single label (`localhost`), the
/// text has userinfo, whitespace or a scheme other than http(s), or the
/// text is a file path. Callers apply it only to typed text: never to
/// pasted text, clicked links, bookmarks, history rows or agent input.
nonisolated enum HostTypoFixup {
    /// Mistyped last label -> intended top-level domain.
    static let typos: [String: String] = [
        "ocm": "com", "con": "com", "cmo": "com", "xom": "com", "vom": "com", "cpm": "com", "com'": "com",
        "ent": "net", "ner": "net", "nte": "net", "met": "net",
        "rog": "org", "ogr": "org", "prg": "org", "orh": "org",
    ]

    struct Fix: Equatable, Sendable {
        /// The typed text with the last host label replaced.
        var text: String
        /// The host as typed, lowercased (`example.con`).
        var typedHost: String
    }

    /// Zero-alloc lookup for the 15 mistyped TLDs directly from UTF-8 bytes.
    @inline(__always)
    private static func intendedTLD(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> StaticString? {
        let len = end - start
        if len == 3 {
            let b0 = BrowserUTF8FastPaths.lower(buf[start])
            let b1 = BrowserUTF8FastPaths.lower(buf[start + 1])
            let b2 = BrowserUTF8FastPaths.lower(buf[start + 2])
            let key = (UInt32(b0) << 16) | (UInt32(b1) << 8) | UInt32(b2)
            switch key {
            case 0x6F636D, 0x636F6E, 0x636D6F, 0x786F6D, 0x766F6D, 0x63706D: return "com"
            case 0x656E74, 0x6E6572, 0x6E7465, 0x6D6574: return "net"
            case 0x726F67, 0x6F6772, 0x707267, 0x6F7268: return "org"
            default: return nil
            }
        }
        if len == 4,
           BrowserUTF8FastPaths.lower(buf[start]) == 0x63,
           BrowserUTF8FastPaths.lower(buf[start + 1]) == 0x6F,
           BrowserUTF8FastPaths.lower(buf[start + 2]) == 0x6D,
           buf[start + 3] == 0x27 {
            return "com"
        }
        return nil
    }

    /// The fixed text, or nil when `text` has nothing to fix.
    static func fix(_ text: String, isTopLevelDomain: (String) -> Bool = TopLevelDomains.contains) -> Fix? {
        let fast: Fix?? = text.utf8.withContiguousStorageIfAvailable { buf -> Fix?? in
            let n = buf.count
            var lo = 0
            while lo < n {
                let b = buf[lo]
                if b >= 0x80 { return nil }
                if !BrowserUTF8FastPaths.isWS(b) { break }
                lo += 1
            }
            if lo == n { return .some(nil) }
            var hi = n
            while hi > lo {
                let b = buf[hi - 1]
                if b >= 0x80 { return nil }
                if !BrowserUTF8FastPaths.isWS(b) { break }
                hi -= 1
            }
            // Reject any internal whitespace or non-ASCII in trimmed text (non-ASCII falls back).
            var sep = -1
            for i in lo..<hi {
                let b = buf[i]
                if b >= 0x80 { return nil }
                if BrowserUTF8FastPaths.isWS(b) { return .some(nil) }
                if sep < 0 && i + 2 < hi && b == 0x3A && buf[i + 1] == 0x2F && buf[i + 2] == 0x2F {
                    sep = i
                }
            }
            let authStart: Int
            if sep >= 0 {
                guard BrowserUTF8FastPaths.equalsLowerASCII(buf, start: lo, end: sep, "http")
                    || BrowserUTF8FastPaths.equalsLowerASCII(buf, start: lo, end: sep, "https") else {
                    return .some(nil)
                }
                authStart = sep + 3
            } else {
                authStart = lo
            }
            var authEnd = authStart
            var colon = -1
            while authEnd < hi {
                let b = buf[authEnd]
                if b == 0x2F || b == 0x3F || b == 0x23 { break }
                if b == 0x40 { return .some(nil) }
                if colon < 0 && b == 0x3A { colon = authEnd }
                authEnd += 1
            }
            guard authEnd > authStart, buf[authStart] != 0x5B else { return .some(nil) }
            let hostEnd: Int
            if colon >= 0 {
                let portStart = colon + 1
                guard portStart < authEnd else { return .some(nil) }
                for i in portStart..<authEnd where !BrowserUTF8FastPaths.isDigit(buf[i]) { return .some(nil) }
                hostEnd = colon
            } else {
                hostEnd = authEnd
            }
            // Validate labels: at least 2, none empty.
            var lastDot = -1
            var labelStart = authStart
            for i in authStart..<hostEnd {
                if buf[i] == 0x2E {
                    if i == labelStart { return .some(nil) }
                    lastDot = i
                    labelStart = i + 1
                }
            }
            guard lastDot >= 0, labelStart < hostEnd else { return .some(nil) }
            guard let intended = intendedTLD(buf, start: labelStart, end: hostEnd) else { return .some(nil) }
            let typedLabel = BrowserUTF8FastPaths.lowercasedASCII(buf, start: labelStart, end: hostEnd)
            guard !isTopLevelDomain(typedLabel) else { return .some(nil) }
            let intendedLen = intended.utf8CodeUnitCount
            let prefixLen = labelStart - lo
            let suffixLen = hi - hostEnd
            let total = prefixLen + intendedLen + suffixLen
            let fixed = String(unsafeUninitializedCapacity: total) { out in
                for j in 0..<prefixLen { out[j] = buf[lo + j] }
                let ptr = intended.utf8Start
                for j in 0..<intendedLen { out[prefixLen + j] = ptr[j] }
                for j in 0..<suffixLen { out[prefixLen + intendedLen + j] = buf[hostEnd + j] }
                return total
            }
            let typedHost = BrowserUTF8FastPaths.lowercasedASCII(buf, start: authStart, end: hostEnd)
            return .some(Fix(text: fixed, typedHost: typedHost))
        } ?? nil
        if let fast { return fast }

        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: \.isWhitespace) else { return nil }
        let authorityStart: String.Index
        if let separator = text.range(of: "://") {
            let scheme = text[..<separator.lowerBound].lowercased()
            guard scheme == "http" || scheme == "https" else { return nil }
            authorityStart = separator.upperBound
        } else {
            authorityStart = text.startIndex
        }
        let rest = text[authorityStart...]
        let authorityEnd = rest.firstIndex { "/?#".contains($0) } ?? rest.endIndex
        let authority = rest[..<authorityEnd]
        guard !authority.isEmpty, !authority.contains("@"), !authority.hasPrefix("[") else { return nil }

        var hostEnd = authority.endIndex
        if let colon = authority.firstIndex(of: ":") {
            let port = authority[authority.index(after: colon)...]
            guard !port.isEmpty, port.allSatisfy(\.isASCII), port.allSatisfy(\.isNumber) else { return nil }
            hostEnd = colon
        }
        let host = authority[..<hostEnd]
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, labels.allSatisfy({ !$0.isEmpty }), let last = labels.last else { return nil }
        let typedLabel = last.lowercased()
        guard let intended = typos[typedLabel], !isTopLevelDomain(typedLabel) else { return nil }

        var fixed = text
        fixed.replaceSubrange(last.startIndex..<last.endIndex, with: intended)
        return Fix(text: fixed, typedHost: host.lowercased())
    }
}

/// The IANA root zone's top-level domains (`Resources/TopLevelDomains.txt`,
/// https://data.iana.org/TLD/tlds-alpha-by-domain.txt). These are the
/// public suffix list's top-level entries: a label not in it cannot
/// resolve on the public internet.
nonisolated enum TopLevelDomains {
    private static let all: Set<String> = load(in: .module)
    private static let maxLength: Int = all.reduce(0) { max($0, $1.utf8.count) }

    static func load(in bundle: Bundle) -> Set<String> {
        guard let contents = PackedBundleResource(bundle: bundle).string(forResource: "TopLevelDomains", withExtension: "txt") else {
            return []
        }
        let fast: Set<String>? = contents.utf8.withContiguousStorageIfAvailable { buf -> Set<String>? in
            guard BrowserUTF8FastPaths.isPureASCII(buf) else { return nil }
            var result = Set<String>()
            result.reserveCapacity(1_600)
            let n = buf.count
            var i = 0
            while i < n {
                while i < n && BrowserUTF8FastPaths.isNewline(buf[i]) { i += 1 }
                let lineStart = i
                while i < n && !BrowserUTF8FastPaths.isNewline(buf[i]) { i += 1 }
                let lineEnd = i
                guard lineStart < lineEnd, buf[lineStart] != 0x23 else { continue }
                var lo = lineStart, hi = lineEnd
                while lo < hi && BrowserUTF8FastPaths.isHorizontalWS(buf[lo]) { lo += 1 }
                while hi > lo && BrowserUTF8FastPaths.isHorizontalWS(buf[hi - 1]) { hi -= 1 }
                if lo < hi {
                    result.insert(BrowserUTF8FastPaths.lowercasedASCII(buf, start: lo, end: hi))
                } else {
                    result.insert("")
                }
            }
            return result
        } ?? nil
        if let fast { return fast }
        return Set(contents.split(whereSeparator: \.isNewline).lazy
            .filter { !$0.hasPrefix("#") }
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
    }

    /// `label` (any case, ASCII or punycode) is a delegated top-level domain.
    static func contains(_ label: String) -> Bool {
        let fast: Bool? = label.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
            let n = buf.count
            if n == 0 || n > maxLength { return false }
            var hasUpper = false
            for b in buf {
                if b >= 0x80 { return nil }
                if (b &- 0x41) < 26 {
                    hasUpper = true
                } else if !((b &- 0x61) < 26 || (b &- 0x30) < 10 || b == 0x2D) {
                    return false
                }
            }
            if !hasUpper { return all.contains(label) }
            return all.contains(BrowserUTF8FastPaths.lowercasedASCII(buf, start: 0, end: n))
        } ?? nil
        if let fast { return fast }
        return all.contains(label.lowercased())
    }
}

public extension String {
    /// This label (any case, ASCII or punycode) is a delegated top-level domain (``TopLevelDomains``).
    nonisolated var isTopLevelDomain: Bool { TopLevelDomains.contains(self) }
}

/// Typed hosts the omnibar already fixed. Typing one again means the user
/// wants that host, so it is not fixed a second time. One per suggestion
/// engine (per browser profile; incognito has its own), in memory only.
public nonisolated final class HostTypoMemory: Sendable {
    private let fixed = Mutex<Set<String>>([])

    public init() {}

    public func allowsFix(of typedHost: String) -> Bool {
        let key = OmniboxText.fastLowercased(typedHost)
        return fixed.withLock { !$0.contains(key) }
    }

    public func recordFix(of typedHost: String) {
        let key = OmniboxText.fastLowercased(typedHost)
        _ = fixed.withLock { $0.insert(key) }
    }
}
