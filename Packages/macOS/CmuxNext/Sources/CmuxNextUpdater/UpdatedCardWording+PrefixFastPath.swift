import Foundation

/// Zero-regex ASCII prefix, conventional-commit, label, verb, and past-tense fast paths for `UpdatedCardWording`.
nonisolated extension WordingFastPath {
    /// Exact fast path for `P.englishCode` (`^en\b`, case-insensitive).
    static func isEnglishCode(_ text: String) -> Bool {
        withUTF8Bytes(text) { bytes in
            let n = bytes.count
            guard n >= 2, toLowerASCII(bytes[0]) == 0x65, toLowerASCII(bytes[1]) == 0x6E else { return false }
            if n == 2 { return true }
            let next = bytes[2]
            if next >= 0x80 { return P.englishCode.test(text) }
            return !isASCIIWord(next)
        }
    }

    /// Exact fast path for `P.leadingBrand` / `P.fragmentBrand` (`^(?:macOS|iOS|iPadOS|iCloud|iPhone|iPad)\b`).
    static func hasLeadingBrand(_ text: String) -> Bool {
        withUTF8Bytes(text) { bytes in
            let n = bytes.count
            guard n >= 3 else { return false }
            let brandLen: Int
            switch bytes[0] {
            case 0x6D:
                guard n >= 5, bytes[1] == 0x61, bytes[2] == 0x63, bytes[3] == 0x4F, bytes[4] == 0x53 else { return false }
                brandLen = 5
            case 0x69:
                if n >= 3 && bytes[1] == 0x4F && bytes[2] == 0x53 {
                    brandLen = 3
                } else if n >= 6 && bytes[1] == 0x50 && bytes[2] == 0x61 && bytes[3] == 0x64 && bytes[4] == 0x4F && bytes[5] == 0x53 {
                    brandLen = 6
                } else if n >= 6 && bytes[1] == 0x43 && bytes[2] == 0x6C && bytes[3] == 0x6F && bytes[4] == 0x75 && bytes[5] == 0x64 {
                    brandLen = 6
                } else if n >= 6 && bytes[1] == 0x50 && bytes[2] == 0x68 && bytes[3] == 0x6F && bytes[4] == 0x6E && bytes[5] == 0x65 {
                    brandLen = 6
                } else if n >= 4 && bytes[1] == 0x50 && bytes[2] == 0x61 && bytes[3] == 0x64 {
                    brandLen = 4
                } else {
                    return false
                }
            default:
                return false
            }
            if brandLen == n { return true }
            let next = bytes[brandLen]
            if next >= 0x80 { return P.leadingBrand.test(text) }
            return !isASCIIWord(next)
        }
    }

    /// Exact fast path for `P.plainWordStart` (`^[A-Z][a-z]*\s+[^A-Z\s]`).
    static func isPlainWordStart(_ text: String) -> Bool {
        let fast: Bool? = withUTF8Bytes(text) { bytes in
            let n = bytes.count
            guard n >= 3, bytes[0] >= 0x41 && bytes[0] <= 0x5A else { return false }
            var i = 1
            while i < n && bytes[i] >= 0x61 && bytes[i] <= 0x7A { i += 1 }
            let wsStart = i
            while i < n {
                let b = bytes[i]
                if b >= 0x80 { return nil }
                if isASCIISpace(b) { i += 1 } else { break }
            }
            guard i > wsStart, i < n else { return false }
            let next = bytes[i]
            if next >= 0x80 { return nil }
            return !(next >= 0x41 && next <= 0x5A) && !isASCIISpace(next)
        }
        return fast ?? P.plainWordStart.test(text)
    }

    static func isMergeRevertBead(_ text: String) -> Bool {
        withUTF8Bytes(text) { bytes in
            let n = bytes.count
            guard n >= 5 else { return false }
            switch toLowerASCII(bytes[0]) {
            case 0x6D: return n >= 6 && eqLower(bytes, 0, "merge ")
            case 0x72: return n >= 7 && eqLower(bytes, 0, "revert ")
            case 0x62: return eqLower(bytes, 0, "bead:")
            default: return false
            }
        }
    }

    static func revertedSubject(_ subject: String) -> String? {
        let text = trimFast(subject)
        let startsWithRevertQuote: Bool = withUTF8Bytes(text) { bytes in
            bytes.count >= 10 && bytes[0] == 0x52 && bytes[1] == 0x65 && bytes[2] == 0x76
                && bytes[3] == 0x65 && bytes[4] == 0x72 && bytes[5] == 0x74
                && bytes[6] == 0x20 && bytes[7] == 0x22
        }
        guard startsWithRevertQuote else { return nil }
        return P.revert.first(text).flatMap { P.revert.group($0, 1, in: text) }
    }

    static func leadingVerbGroup(_ text: String) -> UpdatedCardWording.ChangeGroup {
        let fast: UpdatedCardWording.ChangeGroup? = withUTF8Bytes(text) { bytes in
            let n = bytes.count
            guard n >= 3 else { return .changed }
            var end = 0
            while end < n {
                let b = bytes[end]
                if b >= 0x80 { return nil }
                if isASCIIWord(b) { end += 1 } else { break }
            }
            guard end >= 3 && end <= 9 else { return .changed }
            switch toLowerASCII(bytes[0]) {
            case 0x61:
                if end == 3 && eqLower(bytes, 0, "add") { return .new }
                if end == 4 && eqLower(bytes, 0, "adds") { return .new }
            case 0x6E:
                if end == 3 && eqLower(bytes, 0, "new") { return .new }
            case 0x69:
                if end == 9 && eqLower(bytes, 0, "introduce") { return .new }
            case 0x73:
                if end == 7 && eqLower(bytes, 0, "support") { return .new }
                if end == 4 && eqLower(bytes, 0, "show") { return .new }
                if end == 4 && eqLower(bytes, 0, "stop") { return .fixed }
            case 0x66:
                if end == 3 && eqLower(bytes, 0, "fix") { return .fixed }
                if end == 5 && eqLower(bytes, 0, "fixes") { return .fixed }
            case 0x72:
                if end == 6 && eqLower(bytes, 0, "repair") { return .fixed }
            case 0x6B:
                if end == 4 && eqLower(bytes, 0, "keep") { return .fixed }
            default:
                break
            }
            return .changed
        }
        if let fast { return fast }
        if P.newVerb.test(text) { return .new }
        if P.fixVerb.test(text) { return .fixed }
        return .changed
    }

    static func pastTense(_ text: String) -> String {
        let fast: String? = withUTF8Bytes(text) { bytes in
            let n = bytes.count
            var end = 0
            while end < n && isASCIIAlpha(bytes[end]) { end += 1 }
            guard end > 0 else { return text }
            if end < n {
                let next = bytes[end]
                if next >= 0x80 { return nil }
                if isASCIIWord(next) { return text }
            }
            guard end >= 3 && end <= 7 else { return text }
            var lowerBuf = [UInt8](repeating: 0, count: end)
            for i in 0..<end { lowerBuf[i] = toLowerASCII(bytes[i]) }
            let key = String(decoding: lowerBuf, as: UTF8.self)
            guard let form = UpdatedCardWording.pastForms[key] else { return text }
            return end == n ? form : form + sliceString(bytes, end, n)
        }
        if let fast { return fast }
        guard let match = P.leadingWord.first(text), let word = P.leadingWord.group(match, 1, in: text),
              let form = UpdatedCardWording.pastForms[word.lowercased()] else { return text }
        return form + (text as NSString).substring(from: UpdatedCardWording.length(word))
    }

    @inline(__always)
    static func stripCmuxArea(_ text: String) -> String {
        guard text.utf8.contains(0x3A) else { return text }
        let mayMatch: Bool = withUTF8Bytes(text) { bytes in
            bytes.count >= 5 && eqLower(bytes, 0, "cmux")
        }
        return mayMatch ? P.cmuxArea.replacingFirst(in: text) : text
    }

    @inline(__always)
    static func stripAreaPrefix(_ text: String) -> String {
        guard text.utf8.contains(0x3A) else { return text }
        let mayMatch: Bool = withUTF8Bytes(text) { bytes in
            guard bytes.count >= 4 else { return false }
            let c = toLowerASCII(bytes[0])
            return c == 0x63 || c == 0x61 || c == 0x62 || c == 0x67 || c == 0x72 || c == 0x66
        }
        return mayMatch ? P.areaPrefix.replacingFirst(in: text) : text
    }

    @inline(__always)
    static func stripProductLabel(_ text: String) -> String {
        guard text.utf8.contains(0x3A) else { return text }
        let mayMatch: Bool = withUTF8Bytes(text) { bytes in
            bytes.count >= 9 && eqLower(bytes, 0, "cmux")
        }
        return mayMatch ? P.productLabel.replacingFirst(in: text) : text
    }

    static func matchConventional(_ text: String) -> (type: String, scope: String, rest: String)? {
        guard text.utf8.contains(0x3A) else { return nil }
        let fast: (matched: Bool, type: String, scope: String, rest: String)? = withUTF8Bytes(text) { bytes in
            let n = bytes.count
            for i in 0..<n {
                let b = bytes[i]
                if b >= 0x80 || b == 0x0A || b == 0x0D { return nil }
            }
            var i = 0
            while i < n && (isASCIIAlpha(bytes[i]) || bytes[i] == 0x2D) { i += 1 }
            guard i > 0, i < n else { return (false, "", "", "") }
            let typeEnd = i
            var scopeStart = 0
            var scopeEnd = 0
            if bytes[i] == 0x28 {
                scopeStart = i + 1
                var j = scopeStart
                while j < n && bytes[j] != 0x29 { j += 1 }
                guard j < n else { return (false, "", "", "") }
                scopeEnd = j
                i = j + 1
            }
            if i < n && bytes[i] == 0x21 { i += 1 }
            guard i < n && bytes[i] == 0x3A else { return (false, "", "", "") }
            i += 1
            while i < n && isASCIISpace(bytes[i]) { i += 1 }
            guard i < n else { return (false, "", "", "") }
            return (true, sliceString(bytes, 0, typeEnd), sliceString(bytes, scopeStart, scopeEnd), sliceString(bytes, i, n))
        }
        if let fast { return fast.matched ? (fast.type, fast.scope, fast.rest) : nil }
        guard let match = P.conventional.first(text) else { return nil }
        return (
            P.conventional.group(match, "type", in: text) ?? "",
            P.conventional.group(match, "scope", in: text) ?? "",
            P.conventional.group(match, "rest", in: text) ?? ""
        )
    }

    static func matchLabel(_ text: String) -> (area: String, scope: String, rest: String)? {
        guard text.utf8.contains(0x3A) else { return nil }
        let fast: (matched: Bool, area: String, scope: String, rest: String)? = withUTF8Bytes(text) { bytes in
            let n = bytes.count
            for i in 0..<n {
                let b = bytes[i]
                if b >= 0x80 || b == 0x0A || b == 0x0D { return nil }
            }
            guard n > 0, isASCIIAlpha(bytes[0]) else { return (false, "", "", "") }
            var i = 1
            while i < n && (isASCIIWord(bytes[i]) || bytes[i] == 0x2D) { i += 1 }
            var words = 1
            while words < 3 && i + 1 < n && bytes[i] == 0x20 && isASCIIAlpha(bytes[i + 1]) {
                var j = i + 2
                while j < n && (isASCIIWord(bytes[j]) || bytes[j] == 0x2D) { j += 1 }
                i = j
                words += 1
            }
            let areaEnd = i
            var scopeStart = 0
            var scopeEnd = 0
            if i < n && bytes[i] == 0x28 {
                scopeStart = i + 1
                var j = scopeStart
                while j < n && bytes[j] != 0x29 { j += 1 }
                guard j < n else { return (false, "", "", "") }
                scopeEnd = j
                i = j + 1
            }
            if i < n && bytes[i] == 0x21 { i += 1 }
            guard i < n && bytes[i] == 0x3A else { return (false, "", "", "") }
            i += 1
            let wsStart = i
            while i < n && isASCIISpace(bytes[i]) { i += 1 }
            guard i > wsStart, i < n else { return (false, "", "", "") }
            return (true, sliceString(bytes, 0, areaEnd), sliceString(bytes, scopeStart, scopeEnd), sliceString(bytes, i, n))
        }
        if let fast { return fast.matched ? (fast.area, fast.scope, fast.rest) : nil }
        guard let match = P.label.first(text) else { return nil }
        return (
            P.label.group(match, "area", in: text) ?? "",
            P.label.group(match, "scope", in: text) ?? "",
            P.label.group(match, "rest", in: text) ?? ""
        )
    }
}
