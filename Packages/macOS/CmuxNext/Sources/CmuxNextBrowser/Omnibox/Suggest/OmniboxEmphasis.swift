public import Foundation

/// Which parts of a row draw in the match style, as Chromium classifies a match's text
/// (`AutocompleteProvider::ClassifyAllMatchesInString`, `ACMatchClassification::MATCH`). Each typed word is found
/// where a word of the text starts, case aside. A page row draws the typed words in the match style; a search
/// suggestion draws the rest, the words it adds ("meaning**ful synonym**"), as Chrome inverts a query's bolding. The
/// what-you-typed row and rows of other kinds draw none. Pure.
public nonisolated struct OmniboxEmphasis {
    public init() {}

    /// `rows` made for the typed `input` (the suggestion engine stamps each delivery).
    public static func stamped(_ rows: [BrowserSuggestion], input: String) -> [BrowserSuggestion] {
        rows.map { row in
            var row = row
            row.input = input
            return row
        }
    }

    /// The UTF-16 ranges of `text`, a line `row` shows (its title or its dimmed text), drawn in the match style.
    public static func ranges(in text: String, for row: BrowserSuggestion) -> [NSRange] {
        guard !row.isWhatYouTyped, !row.input.isEmpty, !text.isEmpty else { return [] }
        switch row.kind {
        case .history, .bookmark, .switchToTab:
            return matches(of: row.input, in: text, addressPrefixes: true)
        case .search:
            let asciiLen: Int? = text.utf8.withContiguousStorageIfAvailable { buf -> Int? in
                BrowserUTF8FastPaths.isPureASCII(buf) ? buf.count : nil
            } ?? nil
            let len = asciiLen ?? (text as NSString).length
            return complement(of: matches(of: row.input, in: text), length: len)
        case .navigate, .keyword, .answer:
            return []
        }
    }

    /// Where each word of `input` occurs in `text` at a word's start, merged, in order. With `addressPrefixes`, a
    /// typed address (`github.com/man`) a page row shows only part of (its host, `github.com`) matches its longest
    /// leading part that does, scheme and `www.` aside, as Chrome bolds the typed prefix of a URL match.
    static func matches(of input: String, in text: String, addressPrefixes: Bool = false) -> [NSRange] {
        if let fast = fastASCIIMatches(of: input, in: text, addressPrefixes: addressPrefixes) {
            return fast
        }
        return slowUnicodeMatches(of: input, in: text, addressPrefixes: addressPrefixes)
    }

    /// Zero-`NSString`, zero-`CharacterSet`, zero-`Set<String>` ASCII UTF-8 fast path.
    /// For pure ASCII, UTF-8 byte offsets equal UTF-16 code-unit offsets and `CharacterSet.alphanumerics`
    /// is exact ASCII `0-9` / `A-Z` / `a-z`.
    private static func fastASCIIMatches(of input: String, in text: String, addressPrefixes: Bool) -> [NSRange]? {
        input.utf8.withContiguousStorageIfAvailable { inBuf -> [NSRange]? in
            guard BrowserUTF8FastPaths.isPureASCII(inBuf) else { return nil }
            return text.utf8.withContiguousStorageIfAvailable { txtBuf -> [NSRange]? in
                guard BrowserUTF8FastPaths.isPureASCII(txtBuf) else { return nil }
                var words: [(Int, Int)] = []
                words.reserveCapacity(4)
                let inLen = inBuf.count
                var i = 0
                while i < inLen {
                    while i < inLen && BrowserUTF8FastPaths.isWS(inBuf[i]) { i += 1 }
                    guard i < inLen else { break }
                    let start = i
                    while i < inLen && !BrowserUTF8FastPaths.isWS(inBuf[i]) { i += 1 }
                    let end = i
                    var duplicate = false
                    for (ws, we) in words where BrowserUTF8FastPaths.equalsCI(inBuf, ws, we, inBuf, start, end) {
                        duplicate = true
                        break
                    }
                    if !duplicate { words.append((start, end)) }
                }
                guard !words.isEmpty else { return [] }
                var found: [NSRange] = []
                for (ws, we) in words {
                    let before = found.count
                    appendASCIIOccurrences(inBuf, wordStart: ws, wordEnd: we, in: txtBuf, into: &found)
                    if found.count == before, addressPrefixes {
                        appendASCIIAddressPrefixMatches(inBuf, wordStart: ws, wordEnd: we, in: txtBuf, into: &found)
                    }
                }
                return merged(found)
            } ?? nil
        } ?? nil
    }

    private static func appendASCIIOccurrences(_ inBuf: UnsafeBufferPointer<UInt8>, wordStart: Int, wordEnd: Int,
                                               in txtBuf: UnsafeBufferPointer<UInt8>, into found: inout [NSRange]) {
        let wLen = wordEnd - wordStart
        let tLen = txtBuf.count
        guard wLen > 0, wLen <= tLen else { return }
        let firstLower = BrowserUTF8FastPaths.lower(inBuf[wordStart])
        let limit = tLen - wLen
        var pos = 0
        while pos <= limit {
            if BrowserUTF8FastPaths.lower(txtBuf[pos]) == firstLower {
                // Only check word-start at `pos`: `pos == 0 || !isAlnum(txtBuf[pos - 1])`.
                if pos == 0 || !BrowserUTF8FastPaths.isAlnum(txtBuf[pos - 1]) {
                    var k = 1
                    while k < wLen && BrowserUTF8FastPaths.lower(txtBuf[pos + k]) == BrowserUTF8FastPaths.lower(inBuf[wordStart + k]) {
                        k += 1
                    }
                    if k == wLen {
                        found.append(NSRange(location: pos, length: wLen))
                        pos += wLen
                        continue
                    }
                }
            }
            pos += 1
        }
    }

    private static func hasASCIIOccurrence(_ inBuf: UnsafeBufferPointer<UInt8>, wordStart: Int, wordEnd: Int,
                                           in txtBuf: UnsafeBufferPointer<UInt8>) -> Bool {
        let wLen = wordEnd - wordStart
        let tLen = txtBuf.count
        guard wLen > 0, wLen <= tLen else { return false }
        let firstLower = BrowserUTF8FastPaths.lower(inBuf[wordStart])
        let limit = tLen - wLen
        var pos = 0
        while pos <= limit {
            if BrowserUTF8FastPaths.lower(txtBuf[pos]) == firstLower,
               pos == 0 || !BrowserUTF8FastPaths.isAlnum(txtBuf[pos - 1]) {
                var k = 1
                while k < wLen && BrowserUTF8FastPaths.lower(txtBuf[pos + k]) == BrowserUTF8FastPaths.lower(inBuf[wordStart + k]) {
                    k += 1
                }
                if k == wLen { return true }
            }
            pos += 1
        }
        return false
    }

    private static func appendASCIIAddressPrefixMatches(_ inBuf: UnsafeBufferPointer<UInt8>, wordStart: Int, wordEnd: Int,
                                                        in txtBuf: UnsafeBufferPointer<UInt8>, into found: inout [NSRange]) {
        var isAddress = false
        for i in wordStart..<wordEnd {
            let b = inBuf[i]
            if b == 0x2E || b == 0x2F || b == 0x3A { isAddress = true; break }
        }
        guard isAddress else { return }
        var addrStart = wordStart
        if BrowserUTF8FastPaths.hasPrefixLowerASCII(inBuf, start: addrStart, end: wordEnd, "https://") { addrStart += 8 }
        if BrowserUTF8FastPaths.hasPrefixLowerASCII(inBuf, start: addrStart, end: wordEnd, "http://") { addrStart += 7 }
        if BrowserUTF8FastPaths.hasPrefixLowerASCII(inBuf, start: addrStart, end: wordEnd, "www.") { addrStart += 4 }
        let addrLen = wordEnd - addrStart
        guard addrLen >= 3, hasASCIIOccurrence(inBuf, wordStart: addrStart, wordEnd: addrStart + 3, in: txtBuf) else { return }
        var bestLen = 3
        var low = 4, high = addrLen
        while low <= high {
            let mid = (low + high) / 2
            if hasASCIIOccurrence(inBuf, wordStart: addrStart, wordEnd: addrStart + mid, in: txtBuf) {
                bestLen = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        appendASCIIOccurrences(inBuf, wordStart: addrStart, wordEnd: addrStart + bestLen, in: txtBuf, into: &found)
    }

    private static func slowUnicodeMatches(of input: String, in text: String, addressPrefixes: Bool) -> [NSRange] {
        let string = text as NSString
        let words = Set(input.lowercased().split(whereSeparator: \.isWhitespace).map(String.init))
        var found: [NSRange] = []
        for word in words {
            let hits = occurrences(of: word, in: string)
            if hits.isEmpty, addressPrefixes {
                found += addressPrefixMatches(of: word, in: string)
            } else {
                found += hits
            }
        }
        return merged(found)
    }

    /// The ranges where `word` occurs in `string` at a word's start.
    private static func occurrences(of word: String, in string: NSString) -> [NSRange] {
        var found: [NSRange] = []
        var from = 0
        while from < string.length {
            let range = string.range(of: word, options: .caseInsensitive, range: NSRange(location: from, length: string.length - from))
            guard range.location != NSNotFound else { break }
            if startsWord(at: range.location, in: string) {
                found.append(range)
                from = range.location + max(range.length, 1)
            } else {
                // Rejected non-word-start match: step by 1 UTF-16 unit so an overlapping word-start match is never skipped.
                from = range.location + 1
            }
        }
        return found
    }

    /// The occurrences of the longest leading part of an address-like `word` (it holds a `.`, `/` or `:`) found at a
    /// word's start in `string`, at least three characters, without its scheme and `www.`.
    private static func addressPrefixMatches(of word: String, in string: NSString) -> [NSRange] {
        guard word.contains(where: { $0 == "." || $0 == "/" || $0 == ":" }) else { return [] }
        var address = Substring(word)
        for scheme in ["https://", "http://", "www."] where address.hasPrefix(scheme) { address = address.dropFirst(scheme.count) }
        let chars = Array(address)
        guard chars.count >= 3 else { return [] }
        var best = occurrences(of: String(chars[0..<3]), in: string)
        guard !best.isEmpty else { return [] }
        var low = 4, high = chars.count
        while low <= high {
            let mid = (low + high) / 2
            let hits = occurrences(of: String(chars[0..<mid]), in: string)
            if !hits.isEmpty {
                best = hits
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return best
    }

    /// A word starts at `index`: the text's start, or after a character that is not a letter or digit. Scripts written
    /// without spaces (Chinese, Japanese) start a word at every character.
    private static func startsWord(at index: Int, in string: NSString) -> Bool {
        guard index > 0 else { return true }
        let previous = string.character(at: index - 1)
        let current = string.character(at: index)
        guard let before = Unicode.Scalar(previous), let at = Unicode.Scalar(current) else { return true }
        if at.value >= 0x2E80 && at.value < 0xA000 { return true }
        return !CharacterSet.alphanumerics.contains(before)
    }

    private static func merged(_ ranges: [NSRange]) -> [NSRange] {
        if ranges.count <= 1 { return ranges }
        var sorted = ranges
        sorted.sort { $0.location < $1.location }
        var result: [NSRange] = []
        result.reserveCapacity(sorted.count)
        for range in sorted {
            if let last = result.last, range.location <= NSMaxRange(last) {
                result[result.count - 1].length = max(NSMaxRange(last), NSMaxRange(range)) - last.location
            } else {
                result.append(range)
            }
        }
        return result
    }

    /// The parts of `0..<length` outside `ranges` (sorted, disjoint).
    private static func complement(of ranges: [NSRange], length: Int) -> [NSRange] {
        var result: [NSRange] = []
        result.reserveCapacity(ranges.count + 1)
        var start = 0
        for range in ranges {
            if range.location > start { result.append(NSRange(location: start, length: range.location - start)) }
            start = max(start, NSMaxRange(range))
        }
        if start < length { result.append(NSRange(location: start, length: length - start)) }
        return result
    }
}
