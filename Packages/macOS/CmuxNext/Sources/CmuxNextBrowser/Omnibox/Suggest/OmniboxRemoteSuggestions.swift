public import Foundation

/// Phase B rules (plans/cmux-next/omnibar-suggestions.md): which input may
/// leave the machine, how a suggest response reads, and the rows it makes.
/// Pure.
public nonisolated struct OmniboxRemoteSuggestions {
    public init() {}

    /// Remote rows score below local matches: 200, 199, ...
    static let topScore: Double = 200

    /// Whether `text` may be sent to the search engine. Never for input that
    /// reads as an address (the URL resolver says so), a file path, a
    /// scheme, an IP address, `localhost` or a `host:port`, and never past
    /// `OmniboxText.maxInputLength`: private addresses stay private.
    public static func allows(_ text: String, resolver: OmniboxResolver) -> Bool {
        let trimmed = BrowserUTF8FastPaths.trimWhitespace(text)
        guard !trimmed.isEmpty, trimmed.utf16.count <= OmniboxText.maxInputLength else { return false }
        // A pairing link's room secret never reaches a search engine, wherever it sits in the text.
        if BrowserURLResolver.containsPairingLink(trimmed) { return false }
        if case .url = resolver.destination(for: trimmed) { return false }

        let fast: Bool? = trimmed.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
            let n = buf.count
            let b0 = buf[0]
            if b0 == 0x2F || b0 == 0x7E || b0 == 0x5B { return false }
            if BrowserUTF8FastPaths.hasPrefixLowerASCII(buf, start: 0, end: n, "file:") { return false }
            // Check pure ASCII + `://` + first token bounds in a single scan.
            var firstEnd = n
            for i in 0..<n {
                let b = buf[i]
                if b >= 0x80 { return nil }
                if firstEnd == n && BrowserUTF8FastPaths.isWS(b) { firstEnd = i }
                if i + 2 < n && b == 0x3A && buf[i + 1] == 0x2F && buf[i + 2] == 0x2F { return false }
            }
            if BrowserUTF8FastPaths.hasPrefixLowerASCII(buf, start: 0, end: firstEnd, "localhost") { return false }
            // Check 4-part dot-separated digits/dots/colons (matches `first.split(separator: ".").count == 4` + allSatisfy).
            var dotParts = 0, inPart = false, allIPChars = true, lastColon = -1
            for i in 0..<firstEnd {
                let b = buf[i]
                if b == 0x3A { lastColon = i }
                if b == 0x2E {
                    inPart = false
                } else {
                    if !inPart { inPart = true; dotParts += 1 }
                    if !BrowserUTF8FastPaths.isDigit(b) && b != 0x3A { allIPChars = false }
                }
            }
            if dotParts == 4 && allIPChars { return false }
            // host:port ("nas:8080", "127.0.0.1:3000").
            if lastColon >= 0 && lastColon + 1 < firstEnd {
                var allDigits = true
                for i in (lastColon + 1)..<firstEnd where !BrowserUTF8FastPaths.isDigit(buf[i]) {
                    allDigits = false; break
                }
                if allDigits { return false }
            }
            return true
        } ?? nil
        if let fast { return fast }

        let lowered = trimmed.lowercased()
        if lowered.hasPrefix("/") || lowered.hasPrefix("~") || lowered.hasPrefix("file:") || lowered.contains("://") { return false }
        let first = lowered.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? lowered
        if first.hasPrefix("localhost") || first.hasPrefix("[") { return false }
        if first.split(separator: ".").count == 4, first.allSatisfy({ $0.isNumber || $0 == "." || $0 == ":" }) { return false }
        // host:port ("nas:8080", "127.0.0.1:3000").
        if let colon = first.lastIndex(of: ":"), !first[first.index(after: colon)...].isEmpty,
           first[first.index(after: colon)...].allSatisfy(\.isNumber) { return false }
        return true
    }

    /// `text` without a leading "=" and spaces, as an answer reads.
    static func answerText(_ text: String) -> String {
        let fast: String? = text.utf8.withContiguousStorageIfAvailable { buf -> String? in
            let n = buf.count
            var lo = 0
            while lo < n {
                let b = buf[lo]
                if b >= 0x80 { return nil }
                if !BrowserUTF8FastPaths.isWS(b) { break }
                lo += 1
            }
            var hi = n
            while hi > lo {
                let b = buf[hi - 1]
                if b >= 0x80 { return nil }
                if !BrowserUTF8FastPaths.isWS(b) { break }
                hi -= 1
            }
            if lo < hi && buf[lo] == 0x3D {
                lo += 1
                while lo < hi {
                    let b = buf[lo]
                    if b >= 0x80 { return nil }
                    if !BrowserUTF8FastPaths.isHorizontalWS(b) { break }
                    lo += 1
                }
            }
            if lo == 0 && hi == n { return text }
            return String(decoding: UnsafeBufferPointer(rebasing: buf[lo..<hi]), as: UTF8.self)
        } ?? nil
        if let fast { return fast }
        var trimmed = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        if trimmed.hasPrefix("=") { trimmed = trimmed.dropFirst() }
        return trimmed.trimmingCharacters(in: .whitespaces)
    }

    /// The suggestions of an OpenSearch JSON response (`[query, [s1, s2, ...], ...]`),
    /// in order. Bytes that are not UTF-8 read as Latin-1 (Google's
    /// `client=firefox` answers in ISO-8859-1 for some languages).
    public static func parse(_ data: Data) -> [String] {
        if let fast = BrowserJSONFastScan.openSearchSuggestions(data) { return fast }
        let object = (try? JSONSerialization.jsonObject(with: data))
            ?? String(data: data, encoding: .isoLatin1).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) }
        guard let array = object as? [Any], array.count >= 2, let suggestions = array[1] as? [Any] else { return [] }
        return suggestions.compactMap { $0 as? String }
    }

    /// Search rows for `suggestions` of the typed `query`: no repeat of the
    /// query itself, of one another, or of the calculator's `answer` ("4"
    /// or "= 4" when the answer row already says "= 4"), at most `limit`,
    /// never inline-completable.
    public static func rows(_ suggestions: [String], query: String, engine: BrowserSearchEngine, limit: Int,
                            answer: String? = nil) -> [BrowserSuggestion] {
        var seen: Set<String> = [OmniboxText.fastLowercased(BrowserUTF8FastPaths.trimWhitespace(query))]
        var rows: [BrowserSuggestion] = []
        rows.reserveCapacity(min(suggestions.count, max(limit, 0)))
        for suggestion in suggestions where rows.count < limit {
            let text = BrowserUTF8FastPaths.trimWhitespace(suggestion)
            if let answer, answerText(text) == answer { continue }
            guard !text.isEmpty, seen.insert(OmniboxText.fastLowercased(text)).inserted, let url = engine.searchURL(for: text) else { continue }
            var row = BrowserSuggestion(kind: .search, title: text, detail: "", url: url, score: topScore - Double(rows.count))
            row.inlineCompletable = false
            rows.append(row)
        }
        return rows
    }
}

/// What the App's settings decide for every suggestion engine
/// (`browser.searchEngine`, `browser.customSearchEngine`, `browser.omnibar.*`).
public nonisolated struct OmniboxConfiguration: Hashable, Sendable {
    public var searchEngine: BrowserSearchEngine = .google
    public var remoteSuggestions = true
    public var inlineAutocomplete = true
    public var maxRows = 6
    /// `browser.omnibar.calculator`: arithmetic answers.
    public var calculator = true
    /// `browser.omnibar.showFullURLs`: the whole address at rest.
    public var showFullURLs = false
    /// `browser.omnibar.quietIcons`: the site-info icon and star fade at rest.
    public var quietIcons = false

    public init(searchEngine: BrowserSearchEngine = .google, remoteSuggestions: Bool = true, inlineAutocomplete: Bool = true,
                maxRows: Int = 6, calculator: Bool = true, showFullURLs: Bool = false,
                quietIcons: Bool = false) {
        self.searchEngine = searchEngine
        self.remoteSuggestions = remoteSuggestions
        self.inlineAutocomplete = inlineAutocomplete
        self.maxRows = maxRows
        self.calculator = calculator
        self.showFullURLs = showFullURLs
        self.quietIcons = quietIcons
    }
}
