#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
public import Foundation

/// Text rules of the quick index: how input and rows split into words.
public nonisolated struct OmniboxText {
    public init() {}

    /// Longer input gets only the what-you-typed row: no index lookup and no
    /// remote fetch.
    public static let maxInputLength = 2_048
    /// Tokens past this many are ignored.
    public static let maxTokens = 8

    @inline(__always)
    package static func isSafeASCII(_ text: String) -> Bool {
        text.utf8.withContiguousStorageIfAvailable { buf in
            for b in buf where b >= 0x80 || b == 0x0D { return false }
            return true
        } ?? false
    }

    /// Lowercases `text` without allocating when it is already lowercase ASCII.
    @inline(__always)
    package static func fastLowercased(_ text: String) -> String {
        let ascii: String? = text.utf8.withContiguousStorageIfAvailable { buf in
            var hasUpper = false
            for b in buf {
                if b >= 0x80 { return nil }
                if (b &- 0x41) < 26 { hasUpper = true }
            }
            if !hasUpper { return text }
            return String(unsafeUninitializedCapacity: buf.count) { out in
                for i in 0..<buf.count {
                    let b = buf[i]
                    out[i] = (b &- 0x41) < 26 ? (b | 0x20) : b
                }
                return buf.count
            }
        } ?? nil
        return ascii ?? text.lowercased()
    }

    @inline(__always)
    package static func fastHasPrefix(_ hay: String, _ needle: String, hayASCII: Bool, needleASCII: Bool) -> Bool {
        if hayASCII && needleASCII, let result = hay.utf8.withContiguousStorageIfAvailable({ h in
            needle.utf8.withContiguousStorageIfAvailable { n -> Bool in
                guard n.count <= h.count else { return false }
                if n.isEmpty { return true }
                guard let hb = h.baseAddress, let nb = n.baseAddress else { return false }
                return memcmp(hb, nb, n.count) == 0
            }
        }) ?? nil {
            return result
        }
        return hay.hasPrefix(needle)
    }

    @inline(__always)
    package static func fastHasPrefixUnknownHay(_ hay: String, _ needle: String, needleASCII: Bool) -> Bool {
        if needleASCII, let result = hay.utf8.withContiguousStorageIfAvailable({ h -> Bool? in
            needle.utf8.withContiguousStorageIfAvailable { n -> Bool? in
                let nc = n.count
                if nc == 0 { return true }
                guard nc <= h.count else { return false }
                let hb0 = h[0]
                if hb0 < 0x80 && hb0 != 0x0D && hb0 != n[0] { return false }
                let check = min(h.count, nc + 1)
                for i in 0..<check where h[i] >= 0x80 || h[i] == 0x0D { return nil }
                guard let hb = h.baseAddress, let nb = n.baseAddress else { return nil }
                return nc == 1 || memcmp(hb + 1, nb + 1, nc - 1) == 0
            } ?? nil
        }) ?? nil {
            return result
        }
        return hay.hasPrefix(needle)
    }

    @inline(__always)
    package static func fastCompare(_ lhs: String, _ rhs: String) -> Int {
        if let result = lhs.utf8.withContiguousStorageIfAvailable({ l -> Int? in
            rhs.utf8.withContiguousStorageIfAvailable { r -> Int? in
                for b in l where b >= 0x80 || b == 0x0D { return nil }
                for b in r where b >= 0x80 || b == 0x0D { return nil }
                let n = min(l.count, r.count)
                if n > 0, let lb = l.baseAddress, let rb = r.baseAddress {
                    let cmp = memcmp(lb, rb, n)
                    if cmp != 0 { return cmp < 0 ? -1 : 1 }
                }
                return l.count == r.count ? 0 : (l.count < r.count ? -1 : 1)
            } ?? nil
        }) ?? nil {
            return result
        }
        return lhs == rhs ? 0 : (lhs < rhs ? -1 : 1)
    }

    @inline(__always)
    package static func fastContains(_ hay: String, _ needle: String, hayASCII: Bool, needleASCII: Bool) -> Bool {
        if hayASCII && needleASCII, let result = hay.utf8.withContiguousStorageIfAvailable({ h in
            needle.utf8.withContiguousStorageIfAvailable { n -> Bool in
                let nc = n.count
                if nc == 0 { return true }
                guard nc <= h.count, let hb = h.baseAddress, let nb = n.baseAddress else { return false }
                let first = Int32(nb[0])
                var offset = 0
                let limit = h.count - nc
                while offset <= limit {
                    guard let hit = memchr(hb + offset, first, limit - offset + 1) else { return false }
                    let pos = UnsafeRawPointer(hb).distance(to: UnsafeRawPointer(hit))
                    if nc == 1 || memcmp(hb + pos + 1, nb + 1, nc - 1) == 0 { return true }
                    offset = pos + 1
                }
                return false
            }
        }) ?? nil {
            return result
        }
        return hay.contains(needle)
    }

    @inline(__always)
    package static func fastLess(_ lhs: String, _ rhs: String, rhsASCII: Bool) -> Bool {
        if rhsASCII, let result = lhs.utf8.withContiguousStorageIfAvailable({ l -> Bool? in
            for b in l where b >= 0x80 || b == 0x0D { return nil }
            return rhs.utf8.withContiguousStorageIfAvailable { r in
                let n = min(l.count, r.count)
                if n > 0, let lb = l.baseAddress, let rb = r.baseAddress {
                    let cmp = memcmp(lb, rb, n)
                    if cmp != 0 { return cmp < 0 }
                }
                return l.count < r.count
            }
        }) ?? nil {
            return result
        }
        return lhs < rhs
    }

    @inline(__always)
    private static func sliceLowerASCII(_ buf: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int, hasUpper: Bool) -> String {
        if !hasUpper {
            return String(decoding: UnsafeBufferPointer(rebasing: buf[start..<end]), as: UTF8.self)
        }
        let len = end - start
        return String(unsafeUninitializedCapacity: len) { out in
            for j in 0..<len {
                let b = buf[start + j]
                out[j] = (b &- 0x41) < 26 ? (b | 0x20) : b
            }
            return len
        }
    }

    /// Lowercased, whitespace-separated tokens of typed text.
    public static func queryTokens(_ text: String) -> [String] {
        if let fast: [String] = text.utf8.withContiguousStorageIfAvailable({ buf in
            for b in buf where b >= 0x80 { return nil }
            var tokens: [String] = []
            var start = -1
            var hasUpper = false
            for i in 0..<buf.count {
                let b = buf[i]
                let isSpace = b == 0x20 || (b >= 0x09 && b <= 0x0D)
                if isSpace {
                    if start >= 0 {
                        tokens.append(sliceLowerASCII(buf, start, i, hasUpper: hasUpper))
                        if tokens.count == maxTokens { return tokens }
                        start = -1
                        hasUpper = false
                    }
                } else {
                    if start < 0 { start = i }
                    if (b &- 0x41) < 26 { hasUpper = true }
                }
            }
            if start >= 0 { tokens.append(sliceLowerASCII(buf, start, buf.count, hasUpper: hasUpper)) }
            return tokens
        }) ?? nil {
            return fast
        }
        return text.lowercased().split(whereSeparator: \.isWhitespace).prefix(maxTokens).map(String.init)
    }

    /// Lowercased runs of letters and digits ("github.com/manaflow-ai" is
    /// github, com, manaflow, ai).
    public static func words(_ text: String) -> [String] {
        if let fast: [String] = text.utf8.withContiguousStorageIfAvailable({ buf in
            var result: [String] = []
            var start = -1
            var hasUpper = false
            for i in 0..<buf.count {
                let b = buf[i]
                if b >= 0x80 { return nil }
                let isAlnum = (b &- 0x61) < 26 || (b &- 0x30) < 10 || (b &- 0x41) < 26
                if isAlnum {
                    if start < 0 { start = i }
                    if (b &- 0x41) < 26 { hasUpper = true }
                } else if start >= 0 {
                    result.append(sliceLowerASCII(buf, start, i, hasUpper: hasUpper))
                    start = -1
                    hasUpper = false
                }
            }
            if start >= 0 { result.append(sliceLowerASCII(buf, start, buf.count, hasUpper: hasUpper)) }
            return result
        }) ?? nil {
            return fast
        }
        var words: [String] = []
        var current = ""
        for character in text.lowercased() {
            if character.isLetter || character.isNumber {
                current.append(character)
            } else if !current.isEmpty {
                words.append(current)
                current = ""
            }
        }
        if !current.isEmpty { words.append(current) }
        return words
    }

    /// First word of `text` (equal to `words(text).first`), avoiding full tokenization for ASCII text.
    package static func firstWord(_ text: String) -> String? {
        let fast: String?? = text.utf8.withContiguousStorageIfAvailable { buf -> String?? in
            var start = -1
            var hasUpper = false
            for i in 0..<buf.count {
                let b = buf[i]
                if b >= 0x80 { return nil }
                let isAlnum = (b &- 0x61) < 26 || (b &- 0x30) < 10 || (b &- 0x41) < 26
                if isAlnum {
                    if start < 0 { start = i }
                    if (b &- 0x41) < 26 { hasUpper = true }
                } else if start >= 0 {
                    return .some(sliceLowerASCII(buf, start, i, hasUpper: hasUpper))
                }
            }
            return .some(start >= 0 ? sliceLowerASCII(buf, start, buf.count, hasUpper: hasUpper) : nil)
        } ?? nil
        if let fast { return fast }
        return words(text).first
    }

    /// Typed text as the start of a URL: lowercased, without a scheme and a
    /// leading `www.`, the way `BrowserURLDisplay` shows hosts.
    public static func urlPrefix(_ text: String) -> String {
        if let fast: String = text.utf8.withContiguousStorageIfAvailable({ buf in
            for b in buf where b >= 0x80 { return nil }
            var lo = 0, hi = buf.count
            while lo < hi, buf[lo] == 0x20 || buf[lo] == 0x09 { lo += 1 }
            while hi > lo, buf[hi - 1] == 0x20 || buf[hi - 1] == 0x09 { hi -= 1 }
            func matches(_ lit: StaticString) -> Bool {
                let n = lit.utf8CodeUnitCount
                guard hi - lo >= n else { return false }
                return lit.withUTF8Buffer { lb in
                    for i in 0..<n {
                        let b = buf[lo + i]
                        if ((b &- 0x41) < 26 ? (b | 0x20) : b) != lb[i] { return false }
                    }
                    return true
                }
            }
            if matches("https://") { lo += 8 }
            if matches("http://") { lo += 7 }
            if matches("www.") { lo += 4 }
            var hasUpper = false
            for i in lo..<hi where (buf[i] &- 0x41) < 26 { hasUpper = true; break }
            return sliceLowerASCII(buf, lo, hi, hasUpper: hasUpper)
        }) ?? nil {
            return fast
        }
        var text = text.trimmingCharacters(in: .whitespaces).lowercased()
        for scheme in ["https://", "http://"] where text.hasPrefix(scheme) {
            text.removeFirst(scheme.count)
        }
        if text.hasPrefix("www.") { text.removeFirst(4) }
        return text
    }
}

/// The quick index score, pure and deterministic
/// (plans/cmux-next/omnibar-suggestions.md, "Quick history index"):
///
///     match + typedBoost + log2(visitCount) * 40 + recency + brevity
///
/// `match` is the mean over input tokens of 600 (host prefix, first token),
/// 450 (URL prefix, first token), 300 (title word start) or 150 (substring);
/// a token that matches nothing drops the row. `typedBoost` is 200 when the
/// URL was typed at least once, `recency` is `120 * exp(-ageDays / 14)` and
/// `brevity` is `max(0, 40 - urlLength / 4)` (the site root beats deep pages).
public nonisolated struct OmniboxQuickScore {
    public init() {}

    public static let hostPrefix: Double = 600
    public static let urlPrefix: Double = 450
    public static let titleWord: Double = 300
    public static let substring: Double = 150
    public static let typedBoost: Double = 200
    /// The most `recency` adds (an upper bound for pruning).
    package static let maxRecency: Double = 120

    /// The match term for lowercased `tokens`, or nil when a token matches
    /// neither the URL nor the title. `spaced` is each token with a leading
    /// space; `titleSpaced` is the lowercased title with one.
    public static func match(tokens: [String], spaced: [String], host: String, url: String, titleSpaced: String) -> Double? {
        match(tokens: tokens, spaced: spaced, tokensASCII: tokens.map(OmniboxText.isSafeASCII), host: host, url: url,
              titleSpaced: titleSpaced, hostASCII: OmniboxText.isSafeASCII(host), urlASCII: OmniboxText.isSafeASCII(url),
              titleASCII: OmniboxText.isSafeASCII(titleSpaced))
    }

    package static func match(tokens: [String], spaced: [String], tokensASCII: [Bool], host: String, url: String,
                              titleSpaced: String, hostASCII: Bool, urlASCII: Bool, titleASCII: Bool) -> Double? {
        guard !tokens.isEmpty else { return nil }
        var total: Double = 0
        for index in tokens.indices {
            let token = tokens[index]
            let tokenASCII = tokensASCII[index]
            if index == 0, OmniboxText.fastHasPrefix(host, token, hayASCII: hostASCII, needleASCII: tokenASCII) {
                total += hostPrefix
            } else if index == 0, OmniboxText.fastHasPrefix(url, token, hayASCII: urlASCII, needleASCII: tokenASCII) {
                total += urlPrefix
            } else if OmniboxText.fastContains(titleSpaced, spaced[index], hayASCII: titleASCII, needleASCII: tokenASCII) {
                total += titleWord
            } else if OmniboxText.fastContains(url, token, hayASCII: urlASCII, needleASCII: tokenASCII)
                        || OmniboxText.fastContains(titleSpaced, token, hayASCII: titleASCII, needleASCII: tokenASCII) {
                total += substring
            } else {
                return nil
            }
        }
        return total / Double(tokens.count)
    }

    /// `typedBoost + log2(visitCount) * 40`: the part that does not depend
    /// on the input or the time.
    public static func usage(visitCount: Int, typedCount: Int) -> Double {
        (typedCount > 0 ? typedBoost : 0) + log2(Double(max(visitCount, 1))) * 40
    }

    public static func recency(lastVisit: Date, now: Date) -> Double {
        120 * exp(-max(now.timeIntervalSince(lastVisit), 0) / 86_400 / 14)
    }

    public static func brevity(urlLength: Int) -> Double {
        max(0, 40 - Double(urlLength) / 4)
    }

    /// The whole score of a row whose input matched with `match`.
    public static func score(match: Double, visitCount: Int, typedCount: Int, lastVisit: Date, now: Date, urlLength: Int) -> Double {
        match + usage(visitCount: visitCount, typedCount: typedCount) + recency(lastVisit: lastVisit, now: now) + brevity(urlLength: urlLength)
    }

    /// Inline autocomplete may complete to a row only when the input is the
    /// start of its URL at the host (a label boundary, "git" for
    /// github.com/) and the URL was typed once or visited at least 4 times.
    public static func allowsInlineCompletion(hostPrefix: Bool, visitCount: Int, typedCount: Int) -> Bool {
        hostPrefix && (typedCount > 0 || visitCount >= 4)
    }
}
