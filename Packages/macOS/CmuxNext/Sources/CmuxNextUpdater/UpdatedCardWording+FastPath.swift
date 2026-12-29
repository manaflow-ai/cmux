import Foundation

/// Zero-bridging UTF-8 fast paths for the high-frequency text helpers and simple patterns in
/// ``UpdatedCardWording``, preserving exact Unicode and ICU parity.
nonisolated enum UpdatedCardWordingFastPath {
    @inline(__always)
    static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || (b >= 0x09 && b <= 0x0D)
    }

    @inline(__always)
    static func isASCIIWord(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A)
            || (b >= 0x61 && b <= 0x7A) || b == 0x5F
    }

    /// Trims leading/trailing `.whitespaces` without Foundation bridging on ASCII edges.
    static func trimSpaces(_ slice: Substring) -> Substring {
        let utf8 = slice.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex
        while start < end {
            let b = utf8[start]
            if b == 0x20 || b == 0x09 { utf8.formIndex(after: &start) }
            else if b >= 0x80 { return Substring(slice.trimmingCharacters(in: .whitespaces)) }
            else { break }
        }
        while end > start {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if b == 0x20 || b == 0x09 { end = prev }
            else if b >= 0x80 { return Substring(slice[start..<end].trimmingCharacters(in: .whitespaces)) }
            else { break }
        }
        return slice[start..<end]
    }

    /// Trims leading/trailing `.whitespacesAndNewlines` without Foundation bridging on ASCII edges.
    static func trim(_ text: String) -> String {
        let utf8 = text.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex
        while start < end {
            let b = utf8[start]
            if isASCIIWhitespace(b) { utf8.formIndex(after: &start) }
            else if b >= 0x80 { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
            else { break }
        }
        while end > start {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if isASCIIWhitespace(b) { end = prev }
            else if b >= 0x80 { return String(text[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines) }
            else { break }
        }
        return start == utf8.startIndex && end == utf8.endIndex ? text : String(text[start..<end])
    }

    /// ASCII fast path for uppercasing the first character.
    static func upperFirst(_ text: String) -> String {
        guard let first = text.utf8.first else { return text }
        if first >= 0x61 && first <= 0x7A {
            var bytes = Array(text.utf8)
            bytes[0] = first &- 32
            return String(decoding: bytes, as: UTF8.self)
        }
        if first < 0x80 { return text }
        guard let ch = text.first else { return text }
        return String(ch).uppercased() + text.dropFirst()
    }

    /// ASCII fast path for lowercasing the first character.
    static func lowerFirst(_ text: String) -> String {
        guard let first = text.utf8.first else { return text }
        if first >= 0x41 && first <= 0x5A {
            var bytes = Array(text.utf8)
            bytes[0] = first | 0x20
            return String(decoding: bytes, as: UTF8.self)
        }
        if first < 0x80 { return text }
        guard let ch = text.first else { return text }
        return String(ch).lowercased() + text.dropFirst()
    }

    /// UTF-8 parenthesis depth (`openParens`).
    static func openParens(_ text: String) -> Int {
        var depth = 0
        for b in text.utf8 {
            if b == 0x28 { depth += 1 } else if b == 0x29 && depth > 0 { depth -= 1 }
        }
        return depth
    }

    /// Matches `P.trailingDots` (`[\s.]+$`) removal.
    static func stripTrailingDots(_ text: String) -> String {
        let utf8 = text.utf8
        var end = utf8.endIndex
        while end > utf8.startIndex {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if b == 0x2E || isASCIIWhitespace(b) { end = prev }
            else if b >= 0x80 { return P.trailingDots.replacingAll(in: text) }
            else { break }
        }
        return end == utf8.endIndex ? text : String(text[..<end])
    }

    /// Matches `P.endStops` (`[.!…\s]+$`) removal.
    static func stripEndStops(_ text: String) -> String {
        let utf8 = text.utf8
        var end = utf8.endIndex
        while end > utf8.startIndex {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if b == 0x2E || b == 0x21 || isASCIIWhitespace(b) {
                end = prev
            } else if b == 0xA6 && prev > utf8.startIndex {
                let p1 = utf8.index(before: prev)
                if utf8[p1] == 0x80 && p1 > utf8.startIndex {
                    let p0 = utf8.index(before: p1)
                    if utf8[p0] == 0xE2 { end = p0; continue }
                }
                return P.endStops.replacingAll(in: text)
            } else if b >= 0x80 {
                return P.endStops.replacingAll(in: text)
            } else {
                break
            }
        }
        return end == utf8.endIndex ? text : String(text[..<end])
    }

    /// Matches `P.outerQuotes` (`^["'“‘«]+|["'”’»]+$`) removal.
    static func stripOuterQuotes(_ text: String) -> String {
        let utf8 = text.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex
        while start < end {
            let b = utf8[start]
            if b == 0x22 || b == 0x27 {
                utf8.formIndex(after: &start)
            } else if b == 0xC2 {
                let s1 = utf8.index(after: start)
                if s1 < end && utf8[s1] == 0xAB { start = utf8.index(after: s1); continue }
                break
            } else if b == 0xE2 {
                let s1 = utf8.index(after: start)
                if s1 < end && utf8[s1] == 0x80 {
                    let s2 = utf8.index(after: s1)
                    if s2 < end && (utf8[s2] == 0x9C || utf8[s2] == 0x98) {
                        start = utf8.index(after: s2)
                        continue
                    }
                }
                break
            } else {
                break
            }
        }
        while end > start {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if b == 0x22 || b == 0x27 {
                end = prev
            } else if b == 0xBB && prev > start {
                let p0 = utf8.index(before: prev)
                if utf8[p0] == 0xC2 { end = p0; continue }
                break
            } else if (b == 0x9D || b == 0x99) && prev > start {
                let p1 = utf8.index(before: prev)
                if utf8[p1] == 0x80 && p1 > start {
                    let p0 = utf8.index(before: p1)
                    if utf8[p0] == 0xE2 { end = p0; continue }
                }
                break
            } else {
                break
            }
        }
        return start == utf8.startIndex && end == utf8.endIndex ? text : String(text[start..<end])
    }

    /// Matches `P.edgeDots` (`^[\s.]+|[\s.]+$`) removal.
    static func stripEdgeDots(_ text: String) -> String {
        let utf8 = text.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex
        while start < end {
            let b = utf8[start]
            if b == 0x2E || isASCIIWhitespace(b) { utf8.formIndex(after: &start) }
            else if b >= 0x80 { return P.edgeDots.replacingAll(in: text) }
            else { break }
        }
        while end > start {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if b == 0x2E || isASCIIWhitespace(b) { end = prev }
            else if b >= 0x80 { return P.edgeDots.replacingAll(in: String(text[start..<end])) }
            else { break }
        }
        return start == utf8.startIndex && end == utf8.endIndex ? text : String(text[start..<end])
    }

    /// Matches `P.edgePunct` (`^[\s:;,—-]+|[\s:;,—-]+$`) removal.
    static func stripEdgePunct(_ text: String) -> String {
        stripJoinPunct(text, leading: true, trailing: true)
    }

    static func stripTrailingJoinPunct(_ text: String) -> String {
        stripJoinPunct(text, leading: false, trailing: true)
    }

    static func stripLeadingJoinPunct(_ text: String) -> String {
        stripJoinPunct(text, leading: true, trailing: false)
    }

    private static func stripJoinPunct(_ text: String, leading: Bool, trailing: Bool) -> String {
        let utf8 = text.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex
        @inline(__always) func isPunct(_ b: UInt8) -> Bool {
            b == 0x3A || b == 0x3B || b == 0x2C || b == 0x2D || isASCIIWhitespace(b)
        }
        if leading {
            while start < end {
                let b = utf8[start]
                if isPunct(b) {
                    utf8.formIndex(after: &start)
                } else if b == 0xE2 {
                    let s1 = utf8.index(after: start)
                    if s1 < end && utf8[s1] == 0x80 {
                        let s2 = utf8.index(after: s1)
                        if s2 < end && utf8[s2] == 0x94 { start = utf8.index(after: s2); continue }
                    }
                    let fallback = trailing ? P.edgePunct : P.leadingJoinPunct
                    return fallback.replacingAll(in: text)
                } else if b >= 0x80 {
                    let fallback = trailing ? P.edgePunct : P.leadingJoinPunct
                    return fallback.replacingAll(in: text)
                } else {
                    break
                }
            }
        }
        if trailing {
            while end > start {
                let prev = utf8.index(before: end)
                let b = utf8[prev]
                if isPunct(b) {
                    end = prev
                } else if b == 0x94 && prev > start {
                    let p1 = utf8.index(before: prev)
                    if utf8[p1] == 0x80 && p1 > start {
                        let p0 = utf8.index(before: p1)
                        if utf8[p0] == 0xE2 { end = p0; continue }
                    }
                    let fallback = leading ? P.edgePunct : P.trailingJoinPunct
                    return fallback.replacingAll(in: String(text[start..<end]))
                } else if b >= 0x80 {
                    let fallback = leading ? P.edgePunct : P.trailingJoinPunct
                    return fallback.replacingAll(in: String(text[start..<end]))
                } else {
                    break
                }
            }
        }
        return start == utf8.startIndex && end == utf8.endIndex ? text : String(text[start..<end])
    }

    /// Matches `P.wholeParen.replacingAll(in: text, with: "$1")` (`^\((.*)\)$`).
    static func unwrapWholeParen(_ text: String) -> String {
        let utf8 = text.utf8
        guard utf8.count >= 2, utf8[utf8.startIndex] == 0x28, utf8[utf8.index(before: utf8.endIndex)] == 0x29 else {
            return text
        }
        for b in utf8 {
            if b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C { return text }
            if b >= 0x80 { return P.wholeParen.replacingAll(in: text, with: "$1") }
        }
        return String(text[utf8.index(after: utf8.startIndex)..<utf8.index(before: utf8.endIndex)])
    }

}
