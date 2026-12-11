import Foundation

/// The streaming tail of an agent message, as ChatGPT and Claude show it: an emphasis or
/// code marker whose closing half has not arrived yet is hidden, so `*Make the` never
/// flashes a literal `*`. Once the marker closes, the text renders styled.
///
/// It runs once for every stretch of an answer that streams in, on the main thread, over the
/// answer's last block, which can be a 100 KB paragraph: it reads the text's UTF-8 bytes once
/// (every marker is ASCII) and makes a new string only when it hides a marker. Reading it as
/// characters, and as lines through Foundation, took 100 to 170 ms a time on a phone (Aziz's
/// iPhone 16 Plus, 2026-12-07).
public struct MarkdownStreamTail: Sendable {
    public let source: String

    public init(_ source: String) {
        self.source = source
    }

    /// The source with unmatched inline markers removed from its last block. Text inside an
    /// unclosed fenced code block or display math is left as is.
    public var displayed: String {
        let bytes = Array(source.utf8)
        if Self.openFence(bytes) { return source }
        let blockStart = MarkdownScan.afterLastBlankLine(bytes)
        let first = Self.skipSpace(bytes, from: blockStart, newlines: true)
        if first < bytes.count {
            if bytes[first] == Self.pipe { return source }
            if first + 1 < bytes.count, bytes[first] == Self.dollar, bytes[first + 1] == Self.dollar { return source }
            if first + 2 < bytes.count, bytes[first] == Self.tick, bytes[first + 1] == Self.tick, bytes[first + 2] == Self.tick { return source }
        }
        guard let closed = Self.closingUnmatched(bytes[blockStart...]) else { return source }
        return String(decoding: bytes[..<blockStart] + closed, as: UTF8.self)
    }

    /// Removes the last unmatched opener of `` ` ``, `**`, `~~`, `*` and `_` (in that order).
    static func closingUnmatched(_ text: String) -> String {
        let bytes = Array(text.utf8)
        guard let closed = closingUnmatched(bytes[...]) else { return text }
        return String(decoding: closed, as: UTF8.self)
    }

    private static let tick = UInt8(ascii: "`")
    private static let star = UInt8(ascii: "*")
    private static let underscore = UInt8(ascii: "_")
    private static let tilde = UInt8(ascii: "~")
    private static let pipe = UInt8(ascii: "|")
    private static let dollar = UInt8(ascii: "$")
    private static let space = UInt8(ascii: " ")
    private static let newline = UInt8(ascii: "\n")

    /// nil: nothing to hide (the text stays as it is).
    private static func closingUnmatched(_ text: ArraySlice<UInt8>) -> [UInt8]? {
        // No marker at all (most stretches of prose): one pass and no copy.
        guard text.contains(where: { $0 == tick || $0 == star || $0 == underscore || $0 == tilde }) else { return nil }
        var chars = Array(text)
        var changed = false
        // Inline code first: inside a code span nothing else is a marker.
        var ticks = marks(chars, tick)
        if ticks.count % 2 == 1, let last = ticks.last {
            chars.remove(at: last)
            ticks.removeLast()
            changed = true
        }
        let code = codeMask(ticks, count: chars.count)
        for pair in [star, tilde] {
            var hits: [Int] = []
            var i = 0
            while i + 1 < chars.count {
                if chars[i] == pair, chars[i + 1] == pair, isMark(chars, i), isMark(chars, i + 1), !code[i] {
                    hits.append(i)
                    i += 2
                } else {
                    i += 1
                }
            }
            if hits.count % 2 == 1, let last = hits.last {
                chars.removeSubrange(last..<last + 2)
                changed = true
            }
        }
        let codeAfter = codeMask(marks(chars, tick), count: chars.count)
        for marker in [star, underscore] {
            var hits: [Int] = []
            for i in chars.indices where chars[i] == marker && isMark(chars, i) && !codeAfter[i] {
                let before: UInt8? = i > 0 ? chars[i - 1] : nil
                let after: UInt8? = i + 1 < chars.count ? chars[i + 1] : nil
                // Part of a `**` pair (already balanced above).
                if before == marker || after == marker { continue }
                // A list bullet (`* item`) or arithmetic (`a * b`).
                if marker == star, after == space || after == nil,
                   before == nil || before == space || (before == newline && !(i > 1 && chars[i - 2] == 13)) { continue }
                // Intra-word underscores (`snake_case`) are not emphasis.
                if marker == underscore, wordBefore(chars, i), wordAfter(chars, i + 1) { continue }
                hits.append(i)
            }
            if hits.count % 2 == 1, let last = hits.last {
                chars.remove(at: last)
                changed = true
            }
        }
        return changed ? chars : nil
    }

    /// Where `byte` stands as a character of its own.
    private static func marks(_ chars: [UInt8], _ byte: UInt8) -> [Int] {
        var out: [Int] = []
        for i in chars.indices where chars[i] == byte && isMark(chars, i) { out.append(i) }
        return out
    }

    /// The ASCII byte at `i` is a whole character: nothing after it joins it (a combining mark,
    /// a variation selector as in the keycap `*`).
    private static func isMark(_ chars: [UInt8], _ i: Int) -> Bool {
        guard i + 1 < chars.count, chars[i + 1] >= 0x80, let next = scalar(chars, at: i + 1) else { return true }
        return !joins(next)
    }

    private static func joins(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.value == 0x200D || scalar.properties.isGraphemeExtend { return true }
        return scalar.properties.generalCategory == .spacingMark
    }

    /// True inside a code span: each pair of ticks, ends included. Sized to the text it was made
    /// for; a marker hidden after that leaves it as it was (as the spans were before).
    private static func codeMask(_ ticks: [Int], count: Int) -> [Bool] {
        var mask = Array(repeating: false, count: count)
        var index = 0
        while index + 1 < ticks.count {
            for i in ticks[index]...ticks[index + 1] { mask[i] = true }
            index += 2
        }
        return mask
    }

    /// The scalar that starts at `index`.
    private static func scalar(_ chars: [UInt8], at index: Int) -> Unicode.Scalar? {
        guard index < chars.count else { return nil }
        let lead = chars[index]
        let length = lead < 0x80 ? 1 : lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : lead >= 0xC0 ? 2 : 0
        guard length > 0, index + length <= chars.count else { return nil }
        if length == 1 { return Unicode.Scalar(lead) }
        var value = UInt32(lead) & (length == 2 ? 0x1F : length == 3 ? 0x0F : 0x07)
        for offset in 1..<length { value = value << 6 | UInt32(chars[index + offset] & 0x3F) }
        return Unicode.Scalar(value)
    }

    private static func isWord(_ scalar: Unicode.Scalar) -> Bool {
        let character = Character(scalar)
        return character.isLetter || character.isNumber
    }

    /// The character that starts at `index` is a letter or a number.
    private static func wordAfter(_ chars: [UInt8], _ index: Int) -> Bool {
        scalar(chars, at: index).map(isWord) ?? false
    }

    /// The character that ends before `index` is a letter or a number (by its first scalar, as
    /// `Character` reads it: marks that join it are stepped over).
    private static func wordBefore(_ chars: [UInt8], _ index: Int) -> Bool {
        var end = index
        while end > 0 {
            var start = end - 1
            while start > 0, chars[start] & 0xC0 == 0x80 { start -= 1 }
            guard let found = scalar(chars, at: start) else { return false }
            if !joins(found) || start == 0 { return isWord(found) }
            end = start
        }
        return false
    }

    /// An odd number of lines open with a code fence: the text ends inside a fenced block.
    private static func openFence(_ bytes: [UInt8]) -> Bool {
        var fences = 0
        var lineStart = 0
        while lineStart <= bytes.count {
            let first = skipSpace(bytes, from: lineStart, newlines: false)
            if first + 2 < bytes.count, bytes[first] == tick, bytes[first + 1] == tick, bytes[first + 2] == tick { fences += 1 }
            guard let end = bytes[lineStart...].firstIndex(of: newline) else { break }
            lineStart = end + 1
        }
        return fences % 2 == 1
    }

    /// The first byte at or after `from` that is not white space (`CharacterSet.whitespaces`:
    /// the tab and the space separators; with `newlines`, the line and paragraph ends too).
    private static func skipSpace(_ bytes: [UInt8], from: Int, newlines: Bool) -> Int {
        var index = from
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 0x20 || byte == 0x09 {
                index += 1
            } else if newlines, byte == 0x0A || byte == 0x0B || byte == 0x0C || byte == 0x0D {
                index += 1
            } else if byte >= 0x80, let found = scalar(bytes, at: index), isSpace(found, newlines: newlines) {
                index += found.utf8.count
            } else {
                break
            }
        }
        return index
    }

    private static func isSpace(_ scalar: Unicode.Scalar, newlines: Bool) -> Bool {
        if scalar.properties.generalCategory == .spaceSeparator { return true }
        return newlines && (scalar.value == 0x85 || scalar.value == 0x2028 || scalar.value == 0x2029)
    }
}

/// Byte scans of markdown text: a test that reads a string's UTF-8 once, where reading it as
/// characters (or through Foundation's bridged search) costs a hundred times that on a long
/// streaming answer.
public enum MarkdownScan {
    /// `text` holds the ASCII `byte`.
    public static func has(_ text: String, _ byte: UInt8) -> Bool {
        let fast = text.utf8.withContiguousStorageIfAvailable { buffer in
            buffer.baseAddress.map { memchr($0, Int32(byte), buffer.count) != nil } ?? false
        }
        return fast ?? text.utf8.contains(byte)
    }

    /// `text` can hold math the web renderer draws (`$...$`, `$$`, `\(`, `\[`): it has a `$` or a
    /// backslash. Without one, no parse is needed to say it has none.
    public static func mayHoldMath(_ text: String) -> Bool {
        has(text, UInt8(ascii: "$")) || has(text, UInt8(ascii: "\\"))
    }

    /// The UTF-8 offset after the text's last blank line (`\n\n`), or 0 without one.
    public static func afterLastBlankLine(_ text: String) -> Int {
        let fast = text.utf8.withContiguousStorageIfAvailable { buffer in afterLastBlankLine(buffer) }
        return fast ?? afterLastBlankLine(Array(text.utf8))
    }

    static func afterLastBlankLine<Bytes: RandomAccessCollection>(_ bytes: Bytes) -> Int where Bytes.Element == UInt8, Bytes.Index == Int {
        var index = bytes.endIndex - 1
        while index > bytes.startIndex {
            if bytes[index] == 0x0A, bytes[index - 1] == 0x0A { return index + 1 - bytes.startIndex }
            index -= 1
        }
        return 0
    }
}
