import Foundation

nonisolated extension UpdatedCardWordingFastPath {
    /// Matches `P.whitespaceRun.replacingAll(in: text, with: " ")` (`\s+` -> `" "`).
    static func collapseWhitespace(_ text: String) -> String {
        let bytes = Array(text.utf8)
        let n = bytes.count
        var needsChange = false
        var prevSpace = false
        for b in bytes {
            if b >= 0x80 { return P.whitespaceRun.replacingAll(in: text, with: " ") }
            if isASCIIWhitespace(b) {
                if b != 0x20 || prevSpace { needsChange = true; break }
                prevSpace = true
            } else {
                prevSpace = false
            }
        }
        guard needsChange else { return text }
        var out: [UInt8] = []
        out.reserveCapacity(n)
        var inSpace = false
        for b in bytes {
            if isASCIIWhitespace(b) {
                if !inSpace { out.append(0x20); inSpace = true }
            } else {
                out.append(b)
                inSpace = false
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Matches `P.whitespaceRun.split(t).count` without allocating `[String]`.
    static func whitespaceSplitCount(_ text: String) -> Int {
        var count = 1
        var inSpace = false
        for b in text.utf8 {
            if b >= 0x80 { return P.whitespaceRun.split(text).count }
            if isASCIIWhitespace(b) {
                if !inSpace { count += 1; inSpace = true }
            } else {
                inSpace = false
            }
        }
        return count
    }

    /// Matches `P.spaceBeforeStop.replacingAll(in: text, with: "$1")` (` ([.,;:!?])` -> `$1`).
    static func stripSpaceBeforeStop(_ text: String) -> String {
        let bytes = Array(text.utf8)
        let n = bytes.count
        guard n >= 2 else { return text }
        var i = 0
        var firstHit = -1
        while i + 1 < n {
            if bytes[i] == 0x20 {
                let b1 = bytes[i + 1]
                if b1 == 0x2E || b1 == 0x2C || b1 == 0x3B || b1 == 0x3A || b1 == 0x21 || b1 == 0x3F {
                    firstHit = i
                    break
                }
            }
            i += 1
        }
        guard firstHit >= 0 else { return text }
        var out: [UInt8] = []
        out.reserveCapacity(n - 1)
        out.append(contentsOf: bytes[0..<firstHit])
        i = firstHit
        while i < n {
            if bytes[i] == 0x20 && i + 1 < n {
                let b1 = bytes[i + 1]
                if b1 == 0x2E || b1 == 0x2C || b1 == 0x3B || b1 == 0x3A || b1 == 0x21 || b1 == 0x3F {
                    i += 1
                    continue
                }
            }
            out.append(bytes[i])
            i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Matches `P.plainWordStart` (`^[A-Z][a-z]*\s+[^A-Z\s]`).
    static func isPlainWordStart(_ text: String) -> Bool {
        let utf8 = text.utf8
        var i = utf8.startIndex
        guard i < utf8.endIndex, utf8[i] >= 0x41 && utf8[i] <= 0x5A else { return false }
        utf8.formIndex(after: &i)
        while i < utf8.endIndex && utf8[i] >= 0x61 && utf8[i] <= 0x7A { utf8.formIndex(after: &i) }
        guard i < utf8.endIndex else { return false }
        if utf8[i] >= 0x80 { return P.plainWordStart.test(text) }
        guard isASCIIWhitespace(utf8[i]) else { return false }
        while i < utf8.endIndex {
            let b = utf8[i]
            if isASCIIWhitespace(b) { utf8.formIndex(after: &i) }
            else if b >= 0x80 { return P.plainWordStart.test(text) }
            else { return !(b >= 0x41 && b <= 0x5A) }
        }
        return false
    }

    /// Matches `P.leadingBrand` / `P.fragmentBrand` (`^(?:macOS|iOS|iPadOS|iCloud|iPhone|iPad)\b`).
    static func isLeadingBrand(_ text: String) -> Bool {
        let matchedLen: Int
        if text.hasPrefix("macOS") { matchedLen = 5 }
        else if text.hasPrefix("iOS") { matchedLen = 3 }
        else if text.hasPrefix("iPadOS") { matchedLen = 6 }
        else if text.hasPrefix("iCloud") { matchedLen = 6 }
        else if text.hasPrefix("iPhone") { matchedLen = 6 }
        else if text.hasPrefix("iPad") { matchedLen = 4 }
        else { return false }
        let utf8 = text.utf8
        if utf8.count == matchedLen { return true }
        let next = utf8[utf8.index(utf8.startIndex, offsetBy: matchedLen)]
        if next >= 0x80 { return P.leadingBrand.test(text) }
        return !isASCIIWord(next)
    }

    /// Matches `P.sentenceEnd` (`[.!?。！？]$`).
    static func isSentenceEnd(_ text: String) -> Bool {
        let utf8 = text.utf8
        guard !utf8.isEmpty else { return false }
        let last = utf8[utf8.index(before: utf8.endIndex)]
        if last == 0x2E || last == 0x21 || last == 0x3F { return true }
        if last < 0x80 { return false }
        guard utf8.count >= 3 else { return false }
        let p2 = utf8.index(before: utf8.endIndex)
        let p1 = utf8.index(before: p2)
        let p0 = utf8.index(before: p1)
        let b0 = utf8[p0], b1 = utf8[p1], b2 = utf8[p2]
        return (b0 == 0xE3 && b1 == 0x80 && b2 == 0x82)
            || (b0 == 0xEF && b1 == 0xBC && (b2 == 0x81 || b2 == 0x9F))
    }

    /// Matches `P.machineID` (`^(?:summary|appcast)-\d+$`).
    static func isMachineID(_ id: String) -> Bool {
        let prefixLen: Int
        if id.hasPrefix("summary-") || id.hasPrefix("appcast-") { prefixLen = 8 } else { return false }
        let utf8 = id.utf8
        guard utf8.count > prefixLen else { return false }
        var i = utf8.index(utf8.startIndex, offsetBy: prefixLen)
        while i < utf8.endIndex {
            let b = utf8[i]
            if b >= 0x30 && b <= 0x39 { utf8.formIndex(after: &i) }
            else if b >= 0x80 { return P.machineID.test(id) }
            else { return false }
        }
        return true
    }

    /// Matches `P.prSuffix` (`\s*\(#\d+\)\s*$`) removal followed by `trim`.
    static func bareSubject(_ text: String) -> String {
        let trimmed = trim(text)
        let utf8 = trimmed.utf8
        guard let last = utf8.last, last == 0x29 else { return trimmed }
        var i = utf8.index(before: utf8.endIndex)
        var digits = 0
        while i > utf8.startIndex {
            let prev = utf8.index(before: i)
            let b = utf8[prev]
            if b >= 0x30 && b <= 0x39 { i = prev; digits += 1 }
            else if b >= 0x80 { return trim(P.prSuffix.replacingAll(in: text)) }
            else { break }
        }
        guard digits > 0, i > utf8.startIndex else { return trimmed }
        let hashIdx = utf8.index(before: i)
        guard utf8[hashIdx] == 0x23, hashIdx > utf8.startIndex else { return trimmed }
        let openIdx = utf8.index(before: hashIdx)
        guard utf8[openIdx] == 0x28 else { return trimmed }
        return trim(String(trimmed[..<openIdx]))
    }

    /// Matches `P.leadingArticle.replacingFirst(in: text)` (`^(?:the|a|an)\s+`).
    static func stripLeadingArticle(_ text: String) -> String {
        let utf8 = text.utf8
        let prefixLen: Int
        if text.hasPrefix("the") { prefixLen = 3 }
        else if text.hasPrefix("an") { prefixLen = 2 }
        else if text.hasPrefix("a") { prefixLen = 1 }
        else { return text }
        guard utf8.count > prefixLen else { return text }
        var i = utf8.index(utf8.startIndex, offsetBy: prefixLen)
        if utf8[i] >= 0x80 { return P.leadingArticle.replacingFirst(in: text) }
        guard isASCIIWhitespace(utf8[i]) else { return text }
        while i < utf8.endIndex {
            let b = utf8[i]
            if isASCIIWhitespace(b) { utf8.formIndex(after: &i) }
            else if b >= 0x80 { return P.leadingArticle.replacingFirst(in: text) }
            else { break }
        }
        return String(text[i...])
    }

    /// Matches `P.mergeRevertBead` (`^(merge |revert |bead:)`, case-insensitive).
    static func isMergeRevertBead(_ text: String) -> Bool {
        let utf8 = text.utf8
        guard utf8.count >= 5 else { return false }
        var i = utf8.startIndex
        let b0 = utf8[i] | 0x20; utf8.formIndex(after: &i)
        let b1 = utf8[i] | 0x20; utf8.formIndex(after: &i)
        let b2 = utf8[i] | 0x20; utf8.formIndex(after: &i)
        let b3 = utf8[i] | 0x20; utf8.formIndex(after: &i)
        let b4 = utf8[i]
        if b0 == 0x62 && b1 == 0x65 && b2 == 0x61 && b3 == 0x64 && b4 == 0x3A { return true }
        guard utf8.count >= 6 else { return false }
        let b4Low = b4 | 0x20
        utf8.formIndex(after: &i)
        let b5 = utf8[i]
        if b0 == 0x6D && b1 == 0x65 && b2 == 0x72 && b3 == 0x67 && b4Low == 0x65 && b5 == 0x20 { return true }
        guard utf8.count >= 7 else { return false }
        let b5Low = b5 | 0x20
        utf8.formIndex(after: &i)
        let b6 = utf8[i]
        return b0 == 0x72 && b1 == 0x65 && b2 == 0x76 && b3 == 0x65 && b4Low == 0x72 && b5Low == 0x74 && b6 == 0x20
    }

    /// Matches `P.englishCode` (`^en\b`, case-insensitive).
    static func isEnglishCode(_ language: String) -> Bool {
        let utf8 = language.utf8
        guard utf8.count >= 2 else { return false }
        var i = utf8.startIndex
        guard (utf8[i] | 0x20) == 0x65 else { return false }; utf8.formIndex(after: &i)
        guard (utf8[i] | 0x20) == 0x6E else { return false }; utf8.formIndex(after: &i)
        if i == utf8.endIndex { return true }
        let next = utf8[i]
        if next >= 0x80 { return P.englishCode.test(language) }
        return !isASCIIWord(next)
    }

    /// Matches `P.leadingWord` (`^([A-Za-z]+)\b`).
    static func leadingWord(_ text: String) -> Substring? {
        let utf8 = text.utf8
        var i = utf8.startIndex
        while i < utf8.endIndex {
            let b = utf8[i]
            if (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) {
                utf8.formIndex(after: &i)
            } else if b >= 0x80 {
                return P.leadingWord.first(text).flatMap { P.leadingWord.group($0, 1, in: text).map { Substring($0) } }
            } else {
                break
            }
        }
        guard i > utf8.startIndex else { return nil }
        if i < utf8.endIndex && isASCIIWord(utf8[i]) { return nil }
        return text[..<i]
    }

    /// Matches `P.revert` (`^Revert "(.+)"(?:\s*\(#\d+\))?$`) on trimmed text.
    static func extractRevert(_ text: String) -> String? {
        guard text.hasPrefix("Revert \"") else { return nil }
        let utf8 = text.utf8
        let innerStart = utf8.index(utf8.startIndex, offsetBy: 8)
        guard innerStart < utf8.endIndex else { return nil }
        // Reject multiline strings since regex `.` does not match line breaks.
        for b in utf8[innerStart...] {
            if b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C { return nil }
            if b >= 0x80 { return P.revert.first(text).flatMap { P.revert.group($0, 1, in: text) } }
        }
        // Optional trailing `\s*\(#\d+\)`.
        var end = utf8.endIndex
        if utf8[utf8.index(before: end)] == 0x29 {
            var j = utf8.index(before: end)
            var digits = 0
            while j > innerStart {
                let prev = utf8.index(before: j)
                let b = utf8[prev]
                if b >= 0x30 && b <= 0x39 { j = prev; digits += 1 } else { break }
            }
            if digits > 0 && j > innerStart {
                let h = utf8.index(before: j)
                if utf8[h] == 0x23 && h > innerStart {
                    let op = utf8.index(before: h)
                    if utf8[op] == 0x28 {
                        var sp = op
                        while sp > innerStart && isASCIIWhitespace(utf8[utf8.index(before: sp)]) {
                            utf8.formIndex(before: &sp)
                        }
                        if sp > innerStart && utf8[utf8.index(before: sp)] == 0x22 {
                            end = sp
                        }
                    }
                }
            }
        }
        guard end > innerStart else { return nil }
        let quoteIdx = utf8.index(before: end)
        guard utf8[quoteIdx] == 0x22 && quoteIdx > innerStart else { return nil }
        return String(text[innerStart..<quoteIdx])
    }

    /// Fast `titleKey` skipping NFKC compatibility normalization and regex passes for pure ASCII.
    static func titleKey(_ title: String) -> String {
        var isASCII = true
        for b in title.utf8 where b >= 0x80 { isASCII = false; break }
        if isASCII {
            let collapsed = trim(collapseWhitespace(title))
            return stripEndStops(collapsed).lowercased()
        }
        let text = P.curlySingle.replacingAll(in: title.precomposedStringWithCompatibilityMapping, with: "'")
        return stripEndStops(trim(collapseWhitespace(text))).lowercased()
    }

    /// Counts occurrences of ASCII space (`" "`) + 1, matching `head.components(separatedBy: " ").count >= 3`.
    static func hasAtLeastThreeSpaceParts(_ text: String) -> Bool {
        var spaces = 0
        for b in text.utf8 where b == 0x20 {
            spaces += 1
            if spaces >= 2 { return true }
        }
        return false
    }
}
