public import Foundation

/// Scores history entries against typed text. Pure, so it is unit tested.
public nonisolated enum BrowserHistoryRanker {
    /// Score for `entry` given `text`, or nil when it does not match.
    ///
    /// Every whitespace-separated token must match the URL or the title.
    /// Host-prefix matches score highest (typing "git" should offer
    /// github.com first), then URL prefix, then word starts in the title,
    /// then any substring. Frequency and recency break ties.
    public static func score(_ entry: BrowserHistoryEntry, for text: String, now: Date) -> Double? {
        if let fast = fastASCIIScore(entry, for: text, now: now) { return fast }
        let tokens = text.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return nil }

        let host = strippedHost(entry.url)
        let urlText = BrowserURLDisplay.displayText(for: entry.url).lowercased()
        let title = entry.title?.lowercased() ?? ""

        var match: Double = 0
        for (index, token) in tokens.enumerated() {
            let tokenScore: Double
            if index == 0, host.hasPrefix(token) {
                tokenScore = 600
            } else if index == 0, urlText.hasPrefix(token) {
                tokenScore = 450
            } else if title.hasPrefix(token) || title.contains(" " + token) {
                tokenScore = 300
            } else if urlText.contains(token) || title.contains(token) {
                tokenScore = 150
            } else {
                return nil
            }
            match += tokenScore
        }
        match /= Double(tokens.count)

        let frequency = log2(Double(max(entry.visitCount, 1))) * 40
        let ageDays = max(now.timeIntervalSince(entry.lastVisit), 0) / 86_400
        let recency = 120 * exp(-ageDays / 14)
        // Shorter URLs win among equal matches: the site root beats deep pages.
        let brevity = max(0, 40 - Double(urlText.count) / 4)
        return match + frequency + recency + brevity
    }

    /// Zero-alloc ASCII UTF-8 fast path for `score(_:for:now:)`.
    private static func fastASCIIScore(_ entry: BrowserHistoryEntry, for text: String, now: Date) -> Double?? {
        guard let fastURL = BrowserURLDisplay.fastHTTPDisplayAndHost(entry.url) else { return nil }
        let title = entry.title ?? ""
        return text.utf8.withContiguousStorageIfAvailable { qBuf -> Double?? in
            guard BrowserUTF8FastPaths.isSafeASCII(qBuf) else { return nil }
            return title.utf8.withContiguousStorageIfAvailable { tBuf -> Double?? in
                guard BrowserUTF8FastPaths.isSafeASCII(tBuf) else { return nil }
                return fastURL.display.utf8.withContiguousStorageIfAvailable { uBuf -> Double?? in
                    guard BrowserUTF8FastPaths.isSafeASCII(uBuf) else { return nil }
                    return fastURL.lowerHost.utf8.withContiguousStorageIfAvailable { hBuf -> Double?? in
                        let qLen = qBuf.count
                        var i = 0
                        var tokenIndex = 0
                        var match: Double = 0
                        while i < qLen {
                            while i < qLen && BrowserUTF8FastPaths.isWS(qBuf[i]) { i += 1 }
                            guard i < qLen else { break }
                            let ts = i
                            while i < qLen && !BrowserUTF8FastPaths.isWS(qBuf[i]) { i += 1 }
                            let te = i
                            let tokLen = te - ts
                            let tokenScore: Double
                            if tokenIndex == 0 && hBuf.count >= tokLen
                                && BrowserUTF8FastPaths.equalsCI(hBuf, 0, tokLen, qBuf, ts, te) {
                                tokenScore = 600
                            } else if tokenIndex == 0 && uBuf.count >= tokLen
                                && BrowserUTF8FastPaths.equalsCI(uBuf, 0, tokLen, qBuf, ts, te) {
                                tokenScore = 450
                            } else if hasTitleWordPrefixCI(tBuf, qBuf, ts, te) {
                                tokenScore = 300
                            } else if containsCI(uBuf, qBuf, ts, te) || containsCI(tBuf, qBuf, ts, te) {
                                tokenScore = 150
                            } else {
                                return .some(nil)
                            }
                            match += tokenScore
                            tokenIndex += 1
                        }
                        guard tokenIndex > 0 else { return .some(nil) }
                        match /= Double(tokenIndex)
                        let frequency = log2(Double(max(entry.visitCount, 1))) * 40
                        let ageDays = max(now.timeIntervalSince(entry.lastVisit), 0) / 86_400
                        let recency = 120 * exp(-ageDays / 14)
                        let brevity = max(0, 40 - Double(uBuf.count) / 4)
                        return .some(match + frequency + recency + brevity)
                    } ?? nil
                } ?? nil
            } ?? nil
        } ?? nil
    }

    @inline(__always)
    private static func hasTitleWordPrefixCI(_ hay: UnsafeBufferPointer<UInt8>,
                                             _ needle: UnsafeBufferPointer<UInt8>, _ ns: Int, _ ne: Int) -> Bool {
        let m = ne - ns
        let n = hay.count
        guard m > 0, m <= n else { return false }
        let first = BrowserUTF8FastPaths.lower(needle[ns])
        if BrowserUTF8FastPaths.lower(hay[0]) == first {
            var k = 1
            while k < m && BrowserUTF8FastPaths.lower(hay[k]) == BrowserUTF8FastPaths.lower(needle[ns + k]) { k += 1 }
            if k == m { return true }
        }
        let limit = n - m
        var pos = 1
        while pos <= limit {
            if hay[pos - 1] == 0x20 && BrowserUTF8FastPaths.lower(hay[pos]) == first {
                var k = 1
                while k < m && BrowserUTF8FastPaths.lower(hay[pos + k]) == BrowserUTF8FastPaths.lower(needle[ns + k]) { k += 1 }
                if k == m { return true }
            }
            pos += 1
        }
        return false
    }

    @inline(__always)
    private static func containsCI(_ hay: UnsafeBufferPointer<UInt8>,
                                   _ needle: UnsafeBufferPointer<UInt8>, _ ns: Int, _ ne: Int) -> Bool {
        let m = ne - ns
        let n = hay.count
        guard m > 0, m <= n else { return false }
        let first = BrowserUTF8FastPaths.lower(needle[ns])
        let limit = n - m
        var pos = 0
        while pos <= limit {
            if BrowserUTF8FastPaths.lower(hay[pos]) == first {
                var k = 1
                while k < m && BrowserUTF8FastPaths.lower(hay[pos + k]) == BrowserUTF8FastPaths.lower(needle[ns + k]) { k += 1 }
                if k == m { return true }
            }
            pos += 1
        }
        return false
    }

    /// Key that treats `http`/`https`, `www.`, and a trailing slash as equal.
    public static func dedupeKey(for url: URL) -> String {
        if let fast = fastHTTPDedupeKey(url) { return fast }
        var text = OmniboxText.fastLowercased(BrowserURLDisplay.displayText(for: url))
        if text.hasPrefix("http://") { text.removeFirst(7) }
        if text.hasSuffix("/") { text.removeLast() }
        return text
    }

    /// Single-pass ASCII `http`/`https` dedupe key (strips scheme, `www.` when >2 labels, single trailing `/`, lowercases).
    private static func fastHTTPDedupeKey(_ url: URL) -> String? {
        guard url.baseURL == nil else { return nil }
        let raw = url.absoluteString
        return raw.utf8.withContiguousStorageIfAvailable { buf -> String? in
            let n = buf.count
            guard n > 7 else { return nil }
            let schemeEnd: Int
            if BrowserUTF8FastPaths.hasPrefixLowerASCII(buf, start: 0, end: n, "http://") {
                schemeEnd = 7
            } else if BrowserUTF8FastPaths.hasPrefixLowerASCII(buf, start: 0, end: n, "https://") {
                schemeEnd = 8
            } else { return nil }
            var authEnd = schemeEnd, colon = -1, port = 0, labels = 0, inLabel = false
            while authEnd < n {
                let b = buf[authEnd]
                if b == 0x2F || b == 0x3F || b == 0x23 { break }
                if colon >= 0 {
                    guard BrowserUTF8FastPaths.isDigit(b) else { return nil }
                    if authEnd == colon + 1 && b == 0x30 { return nil }
                    port = port * 10 + Int(b &- 0x30)
                    guard port <= 65_535 else { return nil }
                } else if b == 0x3A {
                    colon = authEnd
                } else {
                    guard BrowserUTF8FastPaths.isAlnum(b) || b == 0x2D || b == 0x2E || b == 0x5F else { return nil }
                    if b == 0x2E { inLabel = false } else if !inLabel { inLabel = true; labels += 1 }
                }
                authEnd += 1
            }
            let hostEnd = colon >= 0 ? colon : authEnd
            guard hostEnd > schemeEnd, colon < 0 || colon + 1 < authEnd else { return nil }
            for i in authEnd..<n {
                let b = buf[i]
                if b <= 0x20 || b >= 0x7F || b == 0x22 || b == 0x25 || b == 0x3C || b == 0x3E
                    || b == 0x5C || b == 0x5E || b == 0x60 || b == 0x7B || b == 0x7C || b == 0x7D { return nil }
            }
            let startsWWW = hostEnd - schemeEnd >= 4
                && BrowserUTF8FastPaths.hasPrefixLowerASCII(buf, start: schemeEnd, end: hostEnd, "www.")
            let start = (startsWWW && labels > 2) ? schemeEnd + 4 : schemeEnd
            // `displayText` removes a sole trailing `/` after authority, then `dedupeKey` removes one trailing `/`.
            var end = (n - authEnd == 1 && buf[authEnd] == 0x2F) ? n - 1 : n
            if end > start && buf[end - 1] == 0x2F { end -= 1 }
            return BrowserUTF8FastPaths.lowercasedASCII(buf, start: start, end: end)
        } ?? nil
    }

    private static func strippedHost(_ url: URL) -> String {
        let host = OmniboxText.fastLowercased(url.host() ?? "")
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}
