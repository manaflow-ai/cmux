import CoreText
import Foundation

/// Where the pane's page may end a line of a text. CoreText also breaks after `/` and other marks inside a word, so a
/// path wrapped in Metal where the page kept it whole (verify on c6a88ce: a table's paths). Three rules, as the page:
/// - between two printable ASCII characters, Chromium's own table (`LineBreakData::FillAscii`, `ShouldBreakFast`): after
///   `-` and `?`, before an opening bracket that follows a mark; everywhere else the Unicode line-breaking rules;
/// - a word of 24 characters or more, unless it names a file (a path chip or its plain text has no breaks of its own,
///   `LinkChips.tsx`), also breaks after the marks a path or a range has (`softBreaksModel.tsx`
///   `softBreaks`), so a long one wraps at its folders and a short one never does;
/// - inline code never breaks at a hyphen, unless the hyphenated piece is over 40 characters (`codeBreaks`);
/// - a file's or a pull request's chip is one box: a line may end before it whatever stands there, and one wider than its
///   line takes lines of its own (verify on 26550e7, K-e).
public struct PageLineBreaks {
    /// `may[i]`: a line may end before UTF-16 index `i`.
    private let may: [Bool]
    /// The chips that are one box, and where a line may end inside one that has to.
    private let boxes: [NSRange], within: Set<Int>
    /// The equations, which run past their line's end when they are wider than it.
    private let wholes: [NSRange]
    /// The places a long word got for its marks, in order (the page's `<wbr>`s).
    private let soft: [Int]
    private let text: NSString

    public init(_ string: NSAttributedString) {
        text = string.string as NSString
        wholes = Self.ranges(string, .whole)
        // Room that belongs to a letter is no character to break at: the places are those of the text without it, and none
        // lies between the two.
        var held: [(index: Int, keeps: InlineRoom.Keeps)] = []
        string.enumerateAttribute(TranscriptAttribute.room, in: NSRange(location: 0, length: string.length)) { room, range, _ in
            guard let room = room as? InlineRoom, room.keeps != .neither else { return }
            held += (range.location..<NSMaxRange(range)).map { ($0, room.keeps) }
        }
        guard !held.isEmpty else { (may, boxes, within, soft) = Self.places(string); return }
        let clean = NSMutableAttributedString(attributedString: string)
        for room in held.reversed() { clean.deleteCharacters(in: NSRange(location: room.index, length: 1)) }
        let places = Self.places(clean)
        // By place in the text without room: the place in the whole one.
        var may = [Bool](repeating: false, count: string.length + 1), whole = [Int](repeating: 0, count: clean.length + 1), passed = 0
        for index in may.indices {
            if passed < held.count, held[passed].index == index - 1 { passed += 1 }
            whole[index - passed] = index
            let next = passed < held.count && held[passed].index == index ? held[passed].keeps : nil
            let last = passed > 0 && held[passed - 1].index == index - 1 ? held[passed - 1].keeps : nil
            may[index] = places.may[index - passed] && next != .last && last != .next
        }
        self.may = may
        boxes = places.boxes.map { box in
            // From the room before its first letter to the last after its last one.
            let start = box.location == 0 ? 0 : whole[box.location - 1] + 1
            return NSRange(location: start, length: whole[NSMaxRange(box)] - start)
        }
        within = Set(places.within.map { whole[$0] })
        soft = places.soft.map { whole[$0] }
    }

    private static func places(_ string: NSAttributedString) -> (may: [Bool], boxes: [NSRange], within: Set<Int>, soft: [Int]) {
        let text = string.string as NSString, length = text.length
        var may = [Bool](repeating: false, count: length + 1)
        var boxes: [NSRange] = [], within: Set<Int> = [], soft: [Int] = []
        guard length > 0 else { return (may, boxes, within, soft) }
        let tokens = CFStringTokenizerCreate(nil, text as CFString, CFRange(location: 0, length: length),
                                             kCFStringTokenizerUnitLineBreak, nil)
        while !CFStringTokenizerAdvanceToNextToken(tokens).isEmpty {
            let token = CFStringTokenizerGetCurrentTokenRange(tokens)
            may[token.location + token.length] = true
        }
        for index in stride(from: 1, to: length, by: 1) {
            let last = text.character(at: index - 1), next = text.character(at: index)
            guard isPrintable(last), isPrintable(next) else { continue }
            may[index] = breaks(index > 1 ? text.character(at: index - 2) : 0, last, next)
        }
        string.enumerateAttributes(in: NSRange(location: 0, length: length)) { attributes, range, _ in
            guard attributes[TranscriptAttribute.breaks] == nil else { return }
            words(text, range) { breakWord(text, $0, code: attributes[TranscriptAttribute.inlineCode] != nil, into: &may, &soft) }
        }
        for (range, breaks) in ranges(string, .never).map({ ($0, true) }) + ranges(string, .whole).map({ ($0, false) }) {
            if breaks { boxes.append(range) }
            for index in stride(from: range.location + 1, to: NSMaxRange(range), by: 1) where may[index] {
                if breaks { within.insert(index) }
                may[index] = false
            }
            // Beside a box a line ends as beside a picture: before it always, after it but for a closing mark or a quote.
            may[range.location] = range.location > 0
            let end = NSMaxRange(range)
            guard end < length else { continue }
            let next = text.character(at: end)
            if !isSpace(next) { may[end] = !staysWithLast.contains(next) && next != 0x22 && next != 0x27 }
        }
        return (may, boxes, within, soft)
    }

    private static func ranges(_ string: NSAttributedString, _ breaks: DisplayBuilder.Breaks) -> [NSRange] {
        var ranges: [NSRange] = []
        string.enumerateAttribute(TranscriptAttribute.breaks, in: NSRange(location: 0, length: string.length)) { value, range, _ in
            guard (value as? NSNumber)?.intValue == breaks.rawValue else { return }
            guard breaks == .whole else { ranges.append(range); return }
            // One after another: each starts at the character its box is on.
            string.enumerateAttribute(TranscriptAttribute.room, in: range) { room, part, _ in
                if (room as? InlineRoom)?.box != nil || ranges.isEmpty { ranges.append(part) } else { ranges[ranges.count - 1].length += part.length }
            }
        }
        return ranges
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

    private static func breakWord(_ text: NSString, _ word: NSRange, code: Bool, into may: inout [Bool], _ soft: inout [Int]) {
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
            soft.append(after)
            index = after
        }
        close(end)
    }

    // MARK: Kerning

    /// `string` with the pieces of its long words set apart. The page shapes such a word a piece at a time, from one `<wbr>`
    /// to the next, so the letters on either side of one are never kerned together (verify on 5df53f70: a line of 92
    /// characters with five of them ran 8 px short, and one more word went on it). Core Text never kerns two fonts
    /// together: every other piece gets a copy of its font that asks for the ligatures it has anyway.
    func apart(_ string: NSAttributedString) -> NSAttributedString {
        guard !soft.isEmpty else { return string }
        let apart = NSMutableAttributedString(attributedString: string)
        var copies: [(font: CTFont, copy: CTFont)] = []
        for first in stride(from: 0, to: soft.count, by: 2) {
            let start = soft[first], end = first + 1 < soft.count ? soft[first + 1] : string.length
            string.enumerateAttributes(in: NSRange(location: start, length: end - start)) { attributes, range, _ in
                guard let font = runFont(attributes as NSDictionary) else { return }
                let copy = copies.first { $0.font === font }?.copy ?? Self.twin(font)
                if !copies.contains(where: { $0.font === font }) { copies.append((font, copy)) }
                apart.addAttribute(NSAttributedString.Key(kCTFontAttributeName as String), value: copy, range: range)
            }
        }
        return apart
    }

    /// A font that draws as `font` does and is not equal to it. What it asks for already (figures of one width) it keeps.
    private static func twin(_ font: CTFont) -> CTFont {
        let common: [CFString: Any] = [kCTFontFeatureTypeIdentifierKey: kLigaturesType, kCTFontFeatureSelectorIdentifierKey: kCommonLigaturesOnSelector]
        let asked = CTFontCopyFeatureSettings(font) as? [Any] ?? []
        let attributes = [kCTFontFeatureSettingsAttribute: asked + [common]] as CFDictionary
        return CTFontCreateCopyWithAttributes(font, 0, nil, CTFontDescriptorCreateWithAttributes(attributes))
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
        if fit >= end, !boxes.contains(where: { $0.location < start && start < NSMaxRange($0) }) { return end - start }
        // The rest of a box that took lines of its own: nothing but what stays with it goes on its last one.
        if let box = boxes.first(where: { $0.location < start && start < NSMaxRange($0) }) {
            if let after = (NSMaxRange(box)...end).first(where: { $0 == end || may[$0] }), after <= fit { return after - start }
        }
        for index in stride(from: fit, to: start, by: -1) where may[index] { return index - start }
        if let whole = wholes.first(where: { $0.location == start && NSMaxRange($0) > fit }) {
            return ((NSMaxRange(whole)...end).first { $0 == end || may[$0] } ?? end) - start
        }
        if !within.isEmpty { for index in stride(from: fit, to: start, by: -1) where within.contains(index) { return index - start } }
        return fit - start
    }
}
