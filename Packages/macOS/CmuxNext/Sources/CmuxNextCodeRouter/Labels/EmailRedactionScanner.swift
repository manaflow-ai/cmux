import Foundation

/// Constructable single-pass UTF-8 email marker scanner and redactor for `EmailRedaction`.
struct EmailRedactionScanner: Sendable {
    private let utf8 = CodeRouterUTF8Scanner()

    init() {}

    /// Single-pass UTF-8 check for `@`, `\u{FF20}`, `\u{FE6B}`, `%40`, or `%2540`.
    func containsEmail(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        return utf8.withUTF8Bytes(text) { buf in
            firstMarker(in: buf, start: 0, end: buf.count) != nil
        }
    }

    /// Single-pass UTF-8 scan for HTML/JSON `@` escapes (`\u0040`, `&#64;`, `&#x40;`,
    /// `&#X40;`, `&commat;`) followed by email redaction. Returns `text` unchanged with
    /// zero allocations when neither escapes nor email markers are present.
    func redactEmails(inBody text: String) -> String {
        guard !text.isEmpty else { return text }
        enum BodyAction { case unchanged, redactOnly, decodeASCII, decodeUTF8 }
        let action: BodyAction = utf8.withUTF8Bytes(text) { buf in
            var hasEscapeLead = false, hasMarkerLead = false, orAll: UInt8 = 0
            for i in 0..<buf.count {
                let b = buf[i]
                orAll |= b
                if b == 0x5C || b == 0x26 { hasEscapeLead = true }
                else if b == 0x40 || b == 0x25 || b == 0xEF { hasMarkerLead = true }
            }
            if !hasEscapeLead { return hasMarkerLead ? .redactOnly : .unchanged }
            return (orAll & 0x80) == 0 ? .decodeASCII : .decodeUTF8
        }
        switch action {
        case .unchanged: return text
        case .redactOnly: return redactEmails(in: text)
        case .decodeASCII:
            let decoded = decodeBodyEscapes(text, checkCombiningAfter: false) ?? text
            return redactEmails(in: decoded)
        case .decodeUTF8:
            guard let decoded = decodeBodyEscapes(text, checkCombiningAfter: true) else {
                return fallbackRedactBody(text)
            }
            return redactEmails(in: decoded)
        }
    }

    /// Every email-like run inside `text` shortened; the rest unchanged.
    func redactEmails(in text: String) -> String {
        guard !text.isEmpty else { return text }
        enum RedactMode { case unchanged, ascii, unicode }
        let mode: RedactMode = utf8.withUTF8Bytes(text) { buf in
            var hasMarker = false, orAll: UInt8 = 0
            for i in 0..<buf.count {
                let b = buf[i]
                orAll |= b
                if !hasMarker {
                    if b == 0x40 { hasMarker = true }
                    else if b == 0x25, matchPercentMarkerLength(buf, at: i, end: buf.count) > 0 { hasMarker = true }
                    else if b == 0xEF, matchFullwidthMarkerLength(buf, at: i, end: buf.count) > 0 { hasMarker = true }
                }
            }
            if !hasMarker { return .unchanged }
            return (orAll & 0x80) == 0 ? .ascii : .unicode
        }
        switch mode {
        case .unchanged: return text
        case .ascii: return utf8.withUTF8Bytes(text) { redactASCII($0) }
        case .unicode: return redactUnicode(text)
        }
    }

    /// Redacts a single identity display value (spaces included as one run).
    func redact(identity: String) -> String {
        let trimmed = utf8.trimWhitespaceAndNewlines(identity)
        if containsEmail(trimmed) { return shorten(run: trimmed, keepingPunctuation: false) }
        return trimmed.first.map { "\($0)…" } ?? "…"
    }

    /// `(someone@example.com).` -> `(s…@e…).`.
    func shorten(run: String, keepingPunctuation: Bool = true) -> String {
        let isASCII: Bool = utf8.withUTF8Bytes(run) { buf in
            var orAll: UInt8 = 0
            for i in 0..<buf.count { orAll |= buf[i] }
            return (orAll & 0x80) == 0
        }
        if isASCII {
            return utf8.withUTF8Bytes(run) { buf in
                var out: [UInt8] = []
                out.reserveCapacity(min(buf.count, 32) + 12)
                appendShortenedASCII(buf, start: 0, end: buf.count, keepingPunctuation: keepingPunctuation, to: &out)
                return String(decoding: out, as: UTF8.self)
            }
        }
        return shortenUnicode(Substring(run), keepingPunctuation: keepingPunctuation)
    }

    // MARK: - ASCII Fast Paths

    private func redactASCII(_ buf: UnsafeBufferPointer<UInt8>) -> String {
        let count = buf.count
        var out: [UInt8] = []
        out.reserveCapacity(count + 16)
        var runStart = 0, runHasMarker = false, quoted = false
        for i in 0..<count {
            let b = buf[i]
            if b == 0x22 {
                quoted.toggle()
            } else if !quoted, utf8.isASCIIWhitespace(b) {
                if runStart < i {
                    if runHasMarker {
                        appendShortenedASCII(buf, start: runStart, end: i, keepingPunctuation: true, to: &out)
                    } else {
                        out.append(contentsOf: buf[runStart..<i])
                    }
                }
                out.append(b)
                runStart = i + 1; runHasMarker = false
                continue
            } else if !runHasMarker {
                if b == 0x40 { runHasMarker = true }
                else if b == 0x25, matchPercentMarkerLength(buf, at: i, end: count) > 0 { runHasMarker = true }
            }
        }
        if runStart < count {
            if runHasMarker {
                appendShortenedASCII(buf, start: runStart, end: count, keepingPunctuation: true, to: &out)
            } else {
                out.append(contentsOf: buf[runStart..<count])
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private func appendShortenedASCII(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int,
                                      keepingPunctuation: Bool, to out: inout [UInt8]) {
        var coreStart = start
        while coreStart < end, isASCIIOpener(buf[coreStart]) { coreStart += 1 }
        var coreEnd = end
        while coreEnd > coreStart, isASCIICloser(buf[coreEnd - 1]) { coreEnd -= 1 }
        let marker = firstMarker(in: buf, start: coreStart, end: coreEnd)
        let localEnd = marker?.start ?? coreEnd
        let domainStart = marker?.end ?? coreEnd
        if keepingPunctuation, coreStart > start { out.append(contentsOf: buf[start..<coreStart]) }
        if let initial = firstASCIIAlnum(in: buf, start: coreStart, end: localEnd) { out.append(initial) }
        out.append(0xE2); out.append(0x80); out.append(0xA6); out.append(0x40) // "…@"
        if let initial = firstASCIIAlnum(in: buf, start: domainStart, end: coreEnd) { out.append(initial) }
        out.append(0xE2); out.append(0x80); out.append(0xA6) // "…"
        if keepingPunctuation, coreEnd < end { out.append(contentsOf: buf[coreEnd..<end]) }
    }

    // MARK: - Unicode Paths

    private func redactUnicode(_ text: String) -> String {
        var output = ""
        output.reserveCapacity(text.utf8.count)
        var runStart = text.startIndex, quoted = false, idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            if ch == "\"" { quoted.toggle() }
            if ch.isWhitespace, !quoted {
                if runStart < idx {
                    let run = text[runStart..<idx]
                    if containsEmail(substring: run) { output.append(shortenUnicode(run, keepingPunctuation: true)) }
                    else { output.append(contentsOf: run) }
                }
                output.append(ch)
                idx = text.index(after: idx); runStart = idx
                continue
            }
            idx = text.index(after: idx)
        }
        if runStart < text.endIndex {
            let run = text[runStart..<text.endIndex]
            if containsEmail(substring: run) { output.append(shortenUnicode(run, keepingPunctuation: true)) }
            else { output.append(contentsOf: run) }
        }
        return output
    }

    private func shortenUnicode(_ run: Substring, keepingPunctuation: Bool) -> String {
        var coreStart = run.startIndex
        while coreStart < run.endIndex, isOpenerCharacter(run[coreStart]) { coreStart = run.index(after: coreStart) }
        var coreEnd = run.endIndex
        while coreEnd > coreStart {
            let prev = run.index(before: coreEnd)
            if isCloserCharacter(run[prev]) { coreEnd = prev } else { break }
        }
        let core = run[coreStart..<coreEnd]
        let marker = firstMarkerIndices(in: core)
        let local = marker.map { core[..<$0.lowerBound] } ?? core
        let domain = marker.map { core[$0.upperBound...] } ?? ""
        let short = initialCharacter(local) + "…@" + initialCharacter(domain) + "…"
        guard keepingPunctuation else { return short }
        return String(run[run.startIndex..<coreStart]) + short + String(run[coreEnd..<run.endIndex])
    }

    // MARK: - Body Escape Decoding

    private func decodeBodyEscapes(_ text: String, checkCombiningAfter: Bool) -> String? {
        enum DecodeResult { case unchanged, needsFallback, decoded(String) }
        let result: DecodeResult = utf8.withUTF8Bytes(text) { buf in
            let count = buf.count
            var out: [UInt8] = [], copyFrom = 0, i = 0
            while i < count {
                let b = buf[i]
                var matchLen = 0
                if b == 0x5C { matchLen = matchBackslashU0040(buf, at: i, end: count) }
                else if b == 0x26 { matchLen = matchAmpersandAtEscape(buf, at: i, end: count) }
                if matchLen > 0 {
                    if checkCombiningAfter, i + matchLen < count, buf[i + matchLen] >= 0x80 { return .needsFallback }
                    if out.isEmpty { out.reserveCapacity(count) }
                    if copyFrom < i { out.append(contentsOf: buf[copyFrom..<i]) }
                    out.append(0x40)
                    i += matchLen; copyFrom = i
                } else { i += 1 }
            }
            if copyFrom == 0 { return .unchanged }
            if copyFrom < count { out.append(contentsOf: buf[copyFrom..<count]) }
            return .decoded(String(decoding: out, as: UTF8.self))
        }
        switch result {
        case .unchanged: return text
        case .needsFallback: return nil
        case .decoded(let s): return s
        }
    }

    private func fallbackRedactBody(_ text: String) -> String {
        var decoded = text
        for escape in ["\\u0040", "&#64;", "&#x40;", "&#X40;", "&commat;"] {
            decoded = decoded.replacingOccurrences(of: escape, with: "@", options: .caseInsensitive)
        }
        return redactEmails(in: decoded)
    }

    @inline(__always)
    private func matchBackslashU0040(_ buf: UnsafeBufferPointer<UInt8>, at i: Int, end: Int) -> Int {
        guard i + 6 <= end, (buf[i + 1] | 0x20) == 0x75,
              buf[i + 2] == 0x30, buf[i + 3] == 0x30, buf[i + 4] == 0x34, buf[i + 5] == 0x30 else { return 0 }
        return 6
    }

    @inline(__always)
    private func matchAmpersandAtEscape(_ buf: UnsafeBufferPointer<UInt8>, at i: Int, end: Int) -> Int {
        guard i + 5 <= end else { return 0 }
        let b1 = buf[i + 1]
        if b1 == 0x23 {
            if buf[i + 2] == 0x36, buf[i + 3] == 0x34, buf[i + 4] == 0x3B { return 5 }
            if i + 6 <= end, (buf[i + 2] | 0x20) == 0x78,
               buf[i + 3] == 0x34, buf[i + 4] == 0x30, buf[i + 5] == 0x3B { return 6 }
            return 0
        }
        if i + 8 <= end, (b1 | 0x20) == 0x63, (buf[i + 2] | 0x20) == 0x6F,
           (buf[i + 3] | 0x20) == 0x6D, (buf[i + 4] | 0x20) == 0x6D,
           (buf[i + 5] | 0x20) == 0x61, (buf[i + 6] | 0x20) == 0x74, buf[i + 7] == 0x3B { return 8 }
        return 0
    }

    // MARK: - Marker & Character Helpers

    private func containsEmail(substring: Substring) -> Bool {
        if let found = substring.utf8.withContiguousStorageIfAvailable({ firstMarker(in: $0, start: 0, end: $0.count) != nil }) {
            return found
        }
        return firstMarkerIndices(in: substring) != nil
    }

    @inline(__always)
    private func firstMarker(in buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> (start: Int, end: Int)? {
        var i = start
        while i < end {
            let b = buf[i]
            if b == 0x40 { return (i, i + 1) }
            if b == 0x25 {
                let len = matchPercentMarkerLength(buf, at: i, end: end)
                if len > 0 { return (i, i + len) }
            } else if b == 0xEF {
                let len = matchFullwidthMarkerLength(buf, at: i, end: end)
                if len > 0 { return (i, i + len) }
            }
            i += 1
        }
        return nil
    }

    private func firstMarkerIndices(in core: Substring) -> Range<Substring.Index>? {
        let utf8View = core.utf8
        let offsets: (start: Int, end: Int)? = utf8View.withContiguousStorageIfAvailable {
            firstMarker(in: $0, start: 0, end: $0.count)
        } ?? Array(utf8View).withUnsafeBufferPointer { firstMarker(in: $0, start: 0, end: $0.count) }
        guard let offsets else { return nil }
        return utf8View.index(utf8View.startIndex, offsetBy: offsets.start)..<utf8View.index(utf8View.startIndex, offsetBy: offsets.end)
    }

    @inline(__always)
    private func matchPercentMarkerLength(_ buf: UnsafeBufferPointer<UInt8>, at i: Int, end: Int) -> Int {
        if i + 3 <= end, buf[i + 1] == 0x34, buf[i + 2] == 0x30 { return 3 }
        if i + 5 <= end, buf[i + 1] == 0x32, buf[i + 2] == 0x35, buf[i + 3] == 0x34, buf[i + 4] == 0x30 { return 5 }
        return 0
    }

    @inline(__always)
    private func matchFullwidthMarkerLength(_ buf: UnsafeBufferPointer<UInt8>, at i: Int, end: Int) -> Int {
        guard i + 3 <= end else { return 0 }
        let b1 = buf[i + 1], b2 = buf[i + 2]
        return ((b1 == 0xBC && b2 == 0xA0) || (b1 == 0xB9 && b2 == 0xAB)) ? 3 : 0
    }

    @inline(__always)
    private func isASCIIOpener(_ b: UInt8) -> Bool { b == 0x28 || b == 0x5B || b == 0x7B || b == 0x3C }

    @inline(__always)
    private func isASCIICloser(_ b: UInt8) -> Bool {
        switch b {
        case 0x29, 0x5D, 0x7D, 0x3E, 0x27, 0x2E, 0x2C, 0x3B, 0x3A, 0x21, 0x3F: true
        default: false
        }
    }

    @inline(__always)
    private func isOpenerCharacter(_ ch: Character) -> Bool {
        switch ch { case "(", "[", "{", "<": true; default: false }
    }

    @inline(__always)
    private func isCloserCharacter(_ ch: Character) -> Bool {
        switch ch { case ")", "]", "}", ">", "'", ".", ",", ";", ":", "!", "?": true; default: false }
    }

    @inline(__always)
    private func firstASCIIAlnum(in buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> UInt8? {
        var i = start
        while i < end {
            let b = buf[i]
            if (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) { return b }
            i += 1
        }
        return nil
    }

    private func initialCharacter(_ part: Substring) -> String {
        part.first { $0.isLetter || $0.isNumber }.map(String.init) ?? ""
    }
}
