import Foundation

nonisolated enum NotificationBannerFastPath {
    @inline(__always)
    static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || (b >= 0x09 && b <= 0x0D)
    }

    @inline(__always)
    static func isASCIIWordOrStar(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A)
            || (b >= 0x61 && b <= 0x7A) || b == 0x5F || b == 0x2A
    }

    /// Trims leading/trailing `.whitespaces` (matching Foundation `CharacterSet.whitespaces`) without
    /// NSString bridging on the common ASCII fast path.
    static func trimWhitespaces(_ slice: Substring) -> Substring {
        let utf8 = slice.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex
        while start < end {
            let b = utf8[start]
            if b == 0x20 || b == 0x09 {
                utf8.formIndex(after: &start)
            } else if b >= 0x80 {
                return Substring(slice.trimmingCharacters(in: .whitespaces))
            } else {
                break
            }
        }
        while end > start {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if b == 0x20 || b == 0x09 {
                end = prev
            } else if b >= 0x80 {
                return Substring(slice[start..<end].trimmingCharacters(in: .whitespaces))
            } else {
                break
            }
        }
        return slice[start..<end]
    }

    /// Trims leading/trailing `.whitespacesAndNewlines` without Foundation bridging on ASCII edges.
    static func trimWhitespacesAndNewlines(_ text: String) -> String {
        let utf8 = text.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex
        while start < end {
            let b = utf8[start]
            if isASCIIWhitespace(b) {
                utf8.formIndex(after: &start)
            } else if b >= 0x80 {
                return text.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                break
            }
        }
        while end > start {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if isASCIIWhitespace(b) {
                end = prev
            } else if b >= 0x80 {
                return String(text[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                break
            }
        }
        if start == utf8.startIndex && end == utf8.endIndex { return text }
        return String(text[start..<end])
    }

    static func trimWhitespacesAndNewlines(_ slice: Substring) -> String {
        let utf8 = slice.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex
        while start < end {
            let b = utf8[start]
            if isASCIIWhitespace(b) {
                utf8.formIndex(after: &start)
            } else if b >= 0x80 {
                return slice.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                break
            }
        }
        while end > start {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if isASCIIWhitespace(b) {
                end = prev
            } else if b >= 0x80 {
                return slice[start..<end].trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                break
            }
        }
        return String(slice[start..<end])
    }

    /// Matches ICU `\s` at `index` in `text`, returning the index past the whitespace scalar if matched.
    @inline(__always)
    static func consumeICUSpace(in text: Substring, from index: String.Index) -> String.Index? {
        guard index < text.endIndex else { return nil }
        let b = text.utf8[index]
        if b < 0x80 {
            return isASCIIWhitespace(b) ? text.utf8.index(after: index) : nil
        }
        let scalar = text.unicodeScalars[index]
        return CharacterSet.whitespacesAndNewlines.contains(scalar) ? text.unicodeScalars.index(after: index) : nil
    }

    /// Replaces `^#{1,6}\s+` with `""`.
    static func stripHeading(_ slice: Substring) -> Substring {
        var i = slice.startIndex
        var hashes = 0
        while i < slice.endIndex && hashes < 6 && slice.utf8[i] == 0x23 {
            slice.utf8.formIndex(after: &i)
            hashes += 1
        }
        guard hashes > 0, var next = consumeICUSpace(in: slice, from: i) else { return slice }
        while let after = consumeICUSpace(in: slice, from: next) { next = after }
        return slice[next...]
    }

    /// Replaces `^(>\s?)+` with `""`.
    static func stripQuote(_ slice: Substring) -> Substring {
        var i = slice.startIndex
        while i < slice.endIndex && slice.utf8[i] == 0x3E {
            slice.utf8.formIndex(after: &i)
            if let after = consumeICUSpace(in: slice, from: i) { i = after }
        }
        return slice[i...]
    }

    /// Replaces `^[-*+]\s+` with `"• "` if matched, else nil.
    static func replaceBullet(_ slice: Substring) -> String? {
        guard let first = slice.utf8.first, first == 0x2D || first == 0x2A || first == 0x2B else { return nil }
        let afterMark = slice.utf8.index(after: slice.startIndex)
        guard var next = consumeICUSpace(in: slice, from: afterMark) else { return nil }
        while let after = consumeICUSpace(in: slice, from: next) { next = after }
        var out = "• "
        out.append(contentsOf: slice[next...])
        return out
    }

    /// Replaces `!\[([^\]]*)\]\([^)]*\)` with `$1` in UTF-8 bytes (exact for all Unicode).
    static func stripImages(_ bytes: [UInt8]) -> [UInt8] {
        let n = bytes.count
        var out: [UInt8] = []
        out.reserveCapacity(n)
        var i = 0
        while i < n {
            if bytes[i] == 0x21 && i + 1 < n && bytes[i + 1] == 0x5B {
                var j = i + 2
                while j < n && bytes[j] != 0x5D { j += 1 }
                if j + 1 < n && bytes[j] == 0x5D && bytes[j + 1] == 0x28 {
                    var k = j + 2
                    while k < n && bytes[k] != 0x29 { k += 1 }
                    if k < n && bytes[k] == 0x29 {
                        out.append(contentsOf: bytes[(i + 2)..<j])
                        i = k + 1
                        continue
                    }
                }
            }
            out.append(bytes[i])
            i += 1
        }
        return out
    }

    /// Replaces `\[([^\]]+)\]\([^)]*\)` with `$1` in UTF-8 bytes (exact for all Unicode).
    static func stripLinks(_ bytes: [UInt8]) -> [UInt8] {
        let n = bytes.count
        var out: [UInt8] = []
        out.reserveCapacity(n)
        var i = 0
        while i < n {
            if bytes[i] == 0x5B {
                var j = i + 1
                while j < n && bytes[j] != 0x5D { j += 1 }
                if j > i + 1 && j + 1 < n && bytes[j] == 0x5D && bytes[j + 1] == 0x28 {
                    var k = j + 2
                    while k < n && bytes[k] != 0x29 { k += 1 }
                    if k < n && bytes[k] == 0x29 {
                        out.append(contentsOf: bytes[(i + 1)..<j])
                        i = k + 1
                        continue
                    }
                }
            }
            out.append(bytes[i])
            i += 1
        }
        return out
    }

    /// Replaces `(\*\*|__)(\S(?:.*?\S)?)\1` with `$2` on pure ASCII lines (without `\r`/`\u{0B}`/`\u{0C}`).
    static func stripBoldASCII(_ bytes: [UInt8]) -> [UInt8] {
        let n = bytes.count
        var out: [UInt8] = []
        out.reserveCapacity(n)
        var i = 0
        while i < n {
            let d = bytes[i]
            if (d == 0x2A || d == 0x5F) && i + 3 < n && bytes[i + 1] == d && !isASCIIWhitespace(bytes[i + 2]) {
                var j = i + 3
                var found = -1
                while j + 1 < n {
                    if bytes[j] == d && bytes[j + 1] == d && !isASCIIWhitespace(bytes[j - 1]) {
                        found = j
                        break
                    }
                    j += 1
                }
                if found >= 0 {
                    out.append(contentsOf: bytes[(i + 2)..<found])
                    i = found + 2
                    continue
                }
            }
            out.append(bytes[i])
            i += 1
        }
        return out
    }

    /// Replaces `(^|[^\w*])\*(\S(?:[^*]*?\S)?)\*(?![\w*])` with `$1$2` on pure ASCII lines.
    static func stripItalicASCII(_ bytes: [UInt8]) -> [UInt8] {
        let n = bytes.count
        var out: [UInt8] = []
        out.reserveCapacity(n)
        var i = 0
        while i < n {
            if bytes[i] == 0x2A && (i == 0 || !isASCIIWordOrStar(bytes[i - 1]))
                && i + 2 < n && !isASCIIWhitespace(bytes[i + 1]) {
                var k = i + 2
                while k < n && bytes[k] != 0x2A { k += 1 }
                if k < n {
                    if !isASCIIWhitespace(bytes[k - 1]) && (k + 1 == n || !isASCIIWordOrStar(bytes[k + 1])) {
                        out.append(contentsOf: bytes[(i + 1)..<k])
                        i = k + 1
                        continue
                    }
                    if k + 1 < n && bytes[k + 1] == 0x2A && (k + 2 == n || !isASCIIWordOrStar(bytes[k + 2])) {
                        out.append(contentsOf: bytes[(i + 1)..<(k + 1)])
                        i = k + 2
                        continue
                    }
                }
            }
            out.append(bytes[i])
            i += 1
        }
        return out
    }

    /// Replaces `~~(.+?)~~` with `$1` on lines without `\r` / vertical-tab / form-feed / Unicode line breaks.
    static func stripStrikeNoLineBreaks(_ bytes: [UInt8]) -> [UInt8] {
        let n = bytes.count
        var out: [UInt8] = []
        out.reserveCapacity(n)
        var i = 0
        while i < n {
            if bytes[i] == 0x7E && i + 4 < n && bytes[i + 1] == 0x7E {
                var j = i + 3
                var found = -1
                while j + 1 < n {
                    if bytes[j] == 0x7E && bytes[j + 1] == 0x7E {
                        found = j
                        break
                    }
                    j += 1
                }
                if found >= 0 {
                    out.append(contentsOf: bytes[(i + 2)..<found])
                    i = found + 2
                    continue
                }
            }
            out.append(bytes[i])
            i += 1
        }
        return out
    }
}
