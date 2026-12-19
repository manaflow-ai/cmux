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
            return complement(of: matches(of: row.input, in: text), length: (text as NSString).length)
        case .navigate, .keyword, .answer:
            return []
        }
    }

    /// Where each word of `input` occurs in `text` at a word's start, merged, in order. With `addressPrefixes`, a
    /// typed address (`github.com/man`) a page row shows only part of (its host, `github.com`) matches its longest
    /// leading part that does, scheme and `www.` aside, as Chrome bolds the typed prefix of a URL match.
    static func matches(of input: String, in text: String, addressPrefixes: Bool = false) -> [NSRange] {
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
        var result: [NSRange] = []
        for range in ranges.sorted(by: { $0.location < $1.location }) {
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
        var start = 0
        for range in ranges {
            if range.location > start { result.append(NSRange(location: start, length: range.location - start)) }
            start = max(start, NSMaxRange(range))
        }
        if start < length { result.append(NSRange(location: start, length: length - start)) }
        return result
    }
}
