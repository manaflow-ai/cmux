import Foundation

/// Zero-regex UTF-8 scanners for `VerificationMessageParser` line splitting,
/// code-word detection, origin-bound lines, and HTTPS link pre-filtering.
package nonisolated struct VerificationMessageParserFastPath: Sendable {
    package nonisolated init() {}

    // MARK: - Line splitting

    /// Splits `body` on newlines, trims whitespace per line, and drops empty lines — matching
    /// `body.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }`.
    /// Returns nil when a Unicode newline (`U+0085`, `U+2028`, `U+2029`) or non-ASCII boundary
    /// whitespace is present so the caller falls back to the Foundation reference implementation.
    package static func splitNonEmptyLines(_ body: String) -> [Substring]? {
        guard !body.isEmpty else { return [] }
        let utf8 = body.utf8
        let startIdx = utf8.startIndex
        let endIdx = utf8.endIndex
        var lines: [Substring] = []

        var lineStart = startIdx
        var cursor = startIdx

        func flushLine(end: String.UTF8View.Index) -> Bool {
            var s = lineStart
            var e = end
            while s < e {
                let b = utf8[s]
                if b == 0x20 || b == 0x09 {
                    utf8.formIndex(after: &s)
                } else if b >= 0x80 {
                    if let scalar = body[s..<e].unicodeScalars.first, CharacterSet.whitespaces.contains(scalar) { return false }
                    break
                } else {
                    break
                }
            }
            while e > s {
                let prev = utf8.index(before: e)
                let b = utf8[prev]
                if b == 0x20 || b == 0x09 {
                    e = prev
                } else if b >= 0x80 {
                    if let scalar = body[s..<e].unicodeScalars.last, CharacterSet.whitespaces.contains(scalar) { return false }
                    break
                } else {
                    break
                }
            }
            if s < e { lines.append(body[s..<e]) }
            return true
        }

        while cursor < endIdx {
            let b = utf8[cursor]
            if b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C {
                guard flushLine(end: cursor) else { return nil }
                utf8.formIndex(after: &cursor)
                lineStart = cursor
                continue
            }
            if b == 0xC2 {
                let next = utf8.index(after: cursor)
                if next < endIdx && utf8[next] == 0x85 { return nil }
            } else if b == 0xE2 {
                let n1 = utf8.index(after: cursor)
                if n1 < endIdx && utf8[n1] == 0x80 {
                    let n2 = utf8.index(after: n1)
                    if n2 < endIdx && (utf8[n2] == 0xA8 || utf8[n2] == 0xA9) { return nil }
                }
            }
            utf8.formIndex(after: &cursor)
        }
        guard flushLine(end: endIdx) else { return nil }
        return lines
    }

    // MARK: - Code-word detection

    /// Pure-ASCII fast path for `VerificationMessageParser.hasCodeWord(_:)`.
    /// Returns nil when `line` contains any non-ASCII byte so the caller uses the exact Unicode regex.
    package static func hasCodeWordASCII(_ line: Substring) -> Bool? {
        if let result = line.utf8.withContiguousStorageIfAvailable({ hasCodeWordASCIIBytes($0) }) {
            return result
        }
        let bytes = Array(line.utf8)
        return bytes.withUnsafeBufferPointer { hasCodeWordASCIIBytes($0) }
    }

    private static func hasCodeWordASCIIBytes(_ buf: UnsafeBufferPointer<UInt8>) -> Bool? {
        let count = buf.count
        for i in 0..<count where buf[i] >= 0x80 { return nil }
        guard count >= 3 else { return false }

        var all = 0
        var i = 0
        while i < count {
            let b = lowerASCII(buf[i])
            var matchedLen = 0
            switch b {
            case 0x63: // 'c': code, codigo, codice
                if matchLower(buf, at: i, literal: "code") {
                    matchedLen = 4
                } else if matchLower(buf, at: i, literal: "codigo") || matchLower(buf, at: i, literal: "codice") {
                    matchedLen = 6
                }
            case 0x6B: // 'k': \bkod
                if (i == 0 || !isASCIIWord(buf[i - 1])) && matchLower(buf, at: i, literal: "kod") {
                    matchedLen = 3
                }
            case 0x76: // 'v': verif
                if matchLower(buf, at: i, literal: "verif") {
                    matchedLen = 5
                }
            case 0x6F: // 'o': one-time, one time password, \botp\b
                if matchLower(buf, at: i, literal: "one-time") {
                    matchedLen = 8
                } else if matchLower(buf, at: i, literal: "one time password") {
                    matchedLen = 17
                } else if (i == 0 || !isASCIIWord(buf[i - 1]))
                            && matchLower(buf, at: i, literal: "otp")
                            && (i + 3 == count || !isASCIIWord(buf[i + 3])) {
                    matchedLen = 3
                }
            case 0x70: // 'p': passcode, \bpin\b
                if matchLower(buf, at: i, literal: "passcode") {
                    matchedLen = 8
                } else if (i == 0 || !isASCIIWord(buf[i - 1]))
                            && matchLower(buf, at: i, literal: "pin")
                            && (i + 3 == count || !isASCIIWord(buf[i + 3])) {
                    matchedLen = 3
                }
            case 0x32: // '2': \b2fa\b
                if (i == 0 || !isASCIIWord(buf[i - 1]))
                    && matchLower(buf, at: i, literal: "2fa")
                    && (i + 3 == count || !isASCIIWord(buf[i + 3])) {
                    matchedLen = 3
                }
            default:
                break
            }
            if matchedLen > 0 {
                all += 1
                i += matchedLen
            } else {
                i += 1
            }
        }
        guard all > 0 else { return false }

        var excluded = 0
        i = 0
        while i < count {
            if i == 0 || !isASCIIWord(buf[i - 1]) {
                let prefixLen = matchExcludedPrefix(buf, at: i)
                if prefixLen > 0 {
                    let afterPrefix = i + prefixLen
                    if matchLower(buf, at: afterPrefix, literal: "code") {
                        excluded += 1
                        i = afterPrefix + 4
                        continue
                    }
                    if afterPrefix < count && isASCIIRegexSpace(buf[afterPrefix])
                        && matchLower(buf, at: afterPrefix + 1, literal: "code") {
                        excluded += 1
                        i = afterPrefix + 5
                        continue
                    }
                }
            }
            i += 1
        }
        return all > excluded
    }

    private static func matchExcludedPrefix(_ buf: UnsafeBufferPointer<UInt8>, at i: Int) -> Int {
        switch lowerASCII(buf[i]) {
        case 0x7A: return matchLower(buf, at: i, literal: "zip") ? 3 : 0
        case 0x70:
            if matchLower(buf, at: i, literal: "postal") { return 6 }
            if matchLower(buf, at: i, literal: "post") { return 4 }
            if matchLower(buf, at: i, literal: "promo") { return 5 }
            return 0
        case 0x64: return matchLower(buf, at: i, literal: "discount") ? 8 : 0
        case 0x63:
            if matchLower(buf, at: i, literal: "coupon") { return 6 }
            if matchLower(buf, at: i, literal: "country") { return 7 }
            return 0
        case 0x67: return matchLower(buf, at: i, literal: "gift") ? 4 : 0
        case 0x61: return matchLower(buf, at: i, literal: "area") ? 4 : 0
        case 0x74: return matchLower(buf, at: i, literal: "tracking") ? 8 : 0
        case 0x73: return matchLower(buf, at: i, literal: "source") ? 6 : 0
        case 0x71: return matchLower(buf, at: i, literal: "qr") ? 2 : 0
        case 0x62: return matchLower(buf, at: i, literal: "bar") ? 3 : 0
        default: return 0
        }
    }

    // MARK: - Origin-bound line

    /// Matches `^@([A-Za-z0-9.-]+) #([A-Za-z0-9]{4,12})$`.
    package static func originBoundCode(_ line: Substring) -> OriginBoundCode? {
        if let result = line.utf8.withContiguousStorageIfAvailable({ parseOriginBound($0) }) {
            return result
        }
        let bytes = Array(line.utf8)
        return bytes.withUnsafeBufferPointer { parseOriginBound($0) }
    }

    private static func parseOriginBound(_ buf: UnsafeBufferPointer<UInt8>) -> OriginBoundCode? {
        let count = buf.count
        guard count >= 8, buf[0] == 0x40 else { return nil }
        var spaceIdx = 1
        while spaceIdx < count && buf[spaceIdx] != 0x20 {
            let b = buf[spaceIdx]
            guard isASCIIAlnum(b) || b == 0x2E || b == 0x2D else { return nil }
            spaceIdx += 1
        }
        let hostLen = spaceIdx - 1
        guard hostLen >= 1, spaceIdx + 2 < count, buf[spaceIdx + 1] == 0x23 else { return nil }
        let codeStart = spaceIdx + 2
        let codeLen = count - codeStart
        guard codeLen >= 4 && codeLen <= 12 else { return nil }
        for idx in codeStart..<count {
            guard isASCIIAlnum(buf[idx]) else { return nil }
        }
        let host = String(unsafeUninitializedCapacity: hostLen) { dst in
            for idx in 0..<hostLen { dst[idx] = lowerASCII(buf[1 + idx]) }
            return hostLen
        }
        let code = asciiString(buf, start: codeStart, count: codeLen)
        return OriginBoundCode(host: host, code: code)
    }

    // MARK: - HTTPS pre-filter

    /// True when `text` contains ASCII `"https:"` case-insensitively.
    package static func containsHTTPSMarker(_ text: String) -> Bool {
        if let result = text.utf8.withContiguousStorageIfAvailable({ containsHTTPSMarkerBytes($0) }) {
            return result
        }
        let bytes = Array(text.utf8)
        return bytes.withUnsafeBufferPointer { containsHTTPSMarkerBytes($0) }
    }

    private static func containsHTTPSMarkerBytes(_ buf: UnsafeBufferPointer<UInt8>) -> Bool {
        let count = buf.count
        guard count >= 6 else { return false }
        let limit = count - 5
        var i = 0
        while i < limit {
            if (buf[i] | 0x20) == 0x68,
               (buf[i + 1] | 0x20) == 0x74,
               (buf[i + 2] | 0x20) == 0x74,
               (buf[i + 3] | 0x20) == 0x70,
               (buf[i + 4] | 0x20) == 0x73,
               buf[i + 5] == 0x3A {
                return true
            }
            i += 1
        }
        return false
    }

    // MARK: - Shared ASCII byte helpers

    @inline(__always)
    static func lowerASCII(_ b: UInt8) -> UInt8 {
        (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
    }

    @inline(__always)
    static func isASCIIDigit(_ b: UInt8) -> Bool {
        b >= 0x30 && b <= 0x39
    }

    @inline(__always)
    static func isUpperOrDigit(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A)
    }

    @inline(__always)
    static func isASCIIAlnum(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
    }

    @inline(__always)
    static func isASCIIWord(_ b: UInt8) -> Bool {
        isASCIIAlnum(b) || b == 0x5F
    }

    @inline(__always)
    static func isASCIIRegexSpace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C
    }

    @inline(__always)
    static func matchLower(_ buf: UnsafeBufferPointer<UInt8>, at offset: Int, literal: StaticString) -> Bool {
        let len = literal.utf8CodeUnitCount
        guard offset + len <= buf.count else { return false }
        let lit = literal.utf8Start
        for k in 0..<len {
            if lowerASCII(buf[offset + k]) != lit[k] { return false }
        }
        return true
    }

    @inline(__always)
    static func asciiString(_ buf: UnsafeBufferPointer<UInt8>, start: Int, count: Int) -> String {
        String(unsafeUninitializedCapacity: count) { dst in
            for k in 0..<count { dst[k] = buf[start + k] }
            return count
        }
    }
}
