import CoreText
import Foundation

/// Where the pane's page may end a line of a text. CoreText also breaks after `/` and other marks inside a word, so a
/// path wrapped in Metal where the page kept it whole (verify on c6a88ce: a table's paths). Three rules, as the page:
/// - between two printable ASCII characters, Chromium's own table (`LineBreakData::FillAscii`, `ShouldBreakFast`): after
///   `-` and `?`, before an opening bracket that follows a mark; everywhere else the Unicode line-breaking rules;
/// - a word of 24 characters or more, unless it names a file (a path chip or its plain text has no breaks of its own,
///   `LinkChips.tsx`), also breaks after the marks a path or a range has (`softBreaksModel.tsx`
///   `softBreaks`), so a long one wraps at its folders and a short one never does;
/// - inline code never breaks at a hyphen, unless the hyphenated piece is over 40 characters (`codeBreaks`).
public struct PageLineBreaks {
    /// `may[i]`: a line may end before UTF-16 index `i`.
    private let may: [Bool]
    private let text: NSString

    public init(_ string: NSAttributedString) {
        let text = string.string as NSString, length = text.length
        self.text = text
        var may = [Bool](repeating: false, count: length + 1)
        guard length > 0 else { self.may = may; return }
        let tokens = CFStringTokenizerCreate(nil, text as CFString, CFRange(location: 0, length: length),
                                             kCFStringTokenizerUnitLineBreak, nil)
        while !CFStringTokenizerAdvanceToNextToken(tokens).isEmpty {
            let token = CFStringTokenizerGetCurrentTokenRange(tokens)
            may[token.location + token.length] = true
        }
        for index in stride(from: 1, to: length, by: 1) {
            let last = text.character(at: index - 1), next = text.character(at: index)
            guard Self.isPrintable(last), Self.isPrintable(next) else { continue }
            may[index] = Self.breaks(index > 1 ? text.character(at: index - 2) : 0, last, next)
        }
        string.enumerateAttribute(TranscriptAttribute.inlineCode, in: NSRange(location: 0, length: length)) { code, range, _ in
            Self.words(text, range) { Self.breakWord(text, $0, code: code != nil, into: &may) }
        }
        self.may = may
    }

    private static func isPrintable(_ c: unichar) -> Bool { c > 0x20 && c < 0x7F }
    private static func isSpace(_ c: unichar) -> Bool { c == 0x20 || (c >= 0x09 && c <= 0x0D) }
    private static func isDigit(_ c: unichar) -> Bool { c >= 0x30 && c <= 0x39 }
    private static func isLetter(_ c: unichar) -> Bool { (c | 0x20) >= 0x61 && (c | 0x20) <= 0x7A }
    private static let hyphen = unichar(0x2D), question = unichar(0x3F), dot = unichar(0x2E)
    private static let keepsNext = Set("$'(/<@[^_`{".utf16), staysWithLast = Set("!),./:;?]}".utf16), opens = Set("(<[{".utf16)

    /// Whether a line may end between `last` and `next`, `before` the character ahead of `last` (0: none).
    static func breaks(_ before: unichar, _ last: unichar, _ next: unichar) -> Bool {
        if isDigit(last) || isLetter(last) || keepsNext.contains(last) || staysWithLast.contains(next) { return false }
        // A digit after a hyphen: not after a minus sign, but in `ABCD-1234`.
        if last == hyphen { return isDigit(next) ? isDigit(before) || isLetter(before) : next != 0x24 }
        if last == question { return next != 0x22 && next != 0x27 }
        return opens.contains(next)
    }

    // MARK: Long words and code

    /// A run with no space at least this long gets break points (`LONG_TOKEN`).
    private static let longWord = 24
    /// A hyphenated piece of code longer than this may still break at its hyphens (`NOBR_MAX`).
    private static let longPiece = 40
    /// The marks a long word may end a line after (`BREAK_AFTER`); code's are the same without the hyphen.
    private static let marks = Set("/\\-_.:=&?#@,".utf16)

    private static func words(_ text: NSString, _ range: NSRange, _ body: (NSRange) -> Void) {
        var start = range.location
        for index in range.location...NSMaxRange(range)
        where index == NSMaxRange(range) || isSpace(text.character(at: index)) {
            if index > start { body(NSRange(location: start, length: index - start)) }
            start = index + 1
        }
    }

    /// Whether `word` is a path the page draws as one (`paths.ts` `isPathShape`): from `/`, `~/`, `./` or `../`, a folder
    /// and a name with an extension or a trailing slash, a `:12` after it, and a sentence's marks around it.
    static func isPath(_ word: String) -> Bool {
        var path = Substring(word)
        while let first = path.first, "([{\"'".contains(first) { path.removeFirst() }
        while let last = path.last, ".,;:!?)]}\"'".contains(last) { path.removeLast() }
        for _ in 0..<2 {
            guard let colon = path.lastIndex(of: ":"), path[colon...].dropFirst().allSatisfy(\.isNumber) else { break }
            path = path[..<colon]
        }
        guard let start = ["/", "~/", "./", "../"].first(where: path.hasPrefix) else { return false }
        let parts = path.split(separator: "/").filter { ![".", "..", "~"].contains($0) }
        guard let name = parts.last, parts.count >= (start.hasPrefix(".") ? 1 : 2) else { return false }
        if path.hasSuffix("/") { return true }
        guard let dot = name.lastIndex(of: ".") else { return false }
        let kind = name[dot...].dropFirst()
        return (1...12).contains(kind.count) && kind.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    private static func breakWord(_ text: NSString, _ word: NSRange, code: Bool, into may: inout [Bool]) {
        if word.length > 3, isPath(text.substring(with: word)) { return }
        let end = NSMaxRange(word)
        let hyphenated = code && (word.location..<end).contains { text.character(at: $0) == hyphen }
        var piece = word.location
        /// Code's hyphenated piece is one `.cv-nobr` run: no line ends inside it.
        func close(_ to: Int) {
            if hyphenated, to - piece <= longPiece, (piece..<to).contains(where: { text.character(at: $0) == hyphen }) {
                for index in stride(from: piece + 1, to: to, by: 1) { may[index] = false }
            }
            piece = to
        }
        var index = word.location
        while word.length >= longWord, index < end {
            let mark = text.character(at: index)
            guard marks.contains(mark), !(code && mark == hyphen) else { index += 1; continue }
            // A range's `..` or `...` is one mark.
            var after = index + 1
            while mark == dot, after < end, after < index + 3, text.character(at: after) == dot { after += 1 }
            guard after < end else { break }
            close(after)
            may[after] = true
            index = after
        }
        close(end)
    }

    // MARK: Lines

    /// The pieces of `range` no line ends inside, spaces after each one included.
    public func pieces(_ range: NSRange) -> [NSRange] {
        var pieces: [NSRange] = [], start = range.location
        for index in stride(from: range.location + 1, through: NSMaxRange(range), by: 1)
        where index == NSMaxRange(range) || may[index] {
            pieces.append(NSRange(location: start, length: index - start))
            start = index
        }
        return pieces
    }

    /// How many characters from `start` go on a line `width` wide, `end` the text's: up to the last place a line may end,
    /// the spaces there with it (they hang past the edge); a piece longer than the line is cut where it fills it (CSS
    /// `overflow-wrap: break-word`). A newline ends its line.
    func count(_ typesetter: CTTypesetter, from start: Int, to end: Int, width: Double) -> Int {
        var fit = min(end, start + max(1, CTTypesetterSuggestClusterBreak(typesetter, start, width)))
        while fit < end, text.character(at: fit) == 0x20 { fit += 1 }
        for index in start..<fit where text.character(at: index) == 0x0A { return index + 1 - start }
        if fit >= end { return end - start }
        for index in stride(from: fit, to: start, by: -1) where may[index] { return index - start }
        return fit - start
    }
}
