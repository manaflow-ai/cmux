import Foundation

/// Constructable UTF-8 fast-path scanner for `CmuxNextRemote` ASCII byte checks,
/// zero-Foundation trimming, line extraction, and identifier/path validation.
struct RemoteUTF8Scanner: Sendable {
    static let shared = RemoteUTF8Scanner()

    init() {}

    @inline(__always)
    func isASCIIAlnum(_ b: UInt8) -> Bool {
        (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122)
    }

    @inline(__always)
    func isASCIIHex(_ b: UInt8) -> Bool {
        (b >= 48 && b <= 57) || (b >= 65 && b <= 70) || (b >= 97 && b <= 102)
    }

    @inline(__always)
    func isASCIILowerHex(_ b: UInt8) -> Bool {
        (b >= 48 && b <= 57) || (b >= 97 && b <= 102)
    }

    @inline(__always)
    func isASCIIDigit(_ b: UInt8) -> Bool {
        b >= 48 && b <= 57
    }

    @inline(__always)
    func isASCIILetter(_ b: UInt8) -> Bool {
        (b >= 65 && b <= 90) || (b >= 97 && b <= 122)
    }

    @inline(__always)
    func asciiLower(_ b: UInt8) -> UInt8 {
        (b >= 65 && b <= 90) ? (b &+ 32) : b
    }

    @inline(__always)
    func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09
    }

    @inline(__always)
    func isASCIIWhitespaceOrNewline(_ b: UInt8) -> Bool {
        b == 0x20 || (b >= 0x09 && b <= 0x0D)
    }

    @inline(__always)
    func isASCIINewline(_ b: UInt8) -> Bool {
        b >= 0x0A && b <= 0x0D
    }

    /// Trims leading and trailing `.whitespaces` without Foundation bridging on ASCII boundaries.
    func trimASCIIWhitespaces(_ text: String) -> String {
        let utf8 = text.utf8
        var lo = utf8.startIndex
        var hi = utf8.endIndex
        while lo < hi && isASCIIWhitespace(utf8[lo]) {
            utf8.formIndex(after: &lo)
        }
        if lo == hi { return "" }
        if utf8[lo] >= 0x80 { return text.trimmingCharacters(in: .whitespaces) }
        while hi > lo {
            let prev = utf8.index(before: hi)
            let b = utf8[prev]
            if isASCIIWhitespace(b) {
                hi = prev
            } else if b >= 0x80 {
                return text.trimmingCharacters(in: .whitespaces)
            } else {
                break
            }
        }
        if lo == utf8.startIndex && hi == utf8.endIndex { return text }
        return String(text[lo..<hi])
    }

    /// Trims leading and trailing `.whitespacesAndNewlines` without Foundation bridging on ASCII boundaries.
    func trimASCIIWhitespacesAndNewlines(_ text: String) -> String {
        let utf8 = text.utf8
        var lo = utf8.startIndex
        var hi = utf8.endIndex
        while lo < hi && isASCIIWhitespaceOrNewline(utf8[lo]) {
            utf8.formIndex(after: &lo)
        }
        if lo == hi { return "" }
        if utf8[lo] >= 0x80 { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        while hi > lo {
            let prev = utf8.index(before: hi)
            let b = utf8[prev]
            if isASCIIWhitespaceOrNewline(b) {
                hi = prev
            } else if b >= 0x80 {
                return text.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                break
            }
        }
        if lo == utf8.startIndex && hi == utf8.endIndex { return text }
        return String(text[lo..<hi])
    }

    /// Parity with `text.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) }`, nil if empty.
    func firstLineTrimmed(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        let fast: String?? = text.utf8.withContiguousStorageIfAvailable { buf -> String?? in
            let count = buf.count
            var i = 0
            while i < count {
                let b = buf[i]
                if b >= 0x80 { return nil }
                if !isASCIINewline(b) { break }
                i += 1
            }
            if i == count { return Optional<String?>.some(nil) }
            var end = i
            while end < count {
                let b = buf[end]
                if b >= 0x80 { return nil }
                if isASCIINewline(b) { break }
                end += 1
            }
            var lo = i
            var hi = end
            while lo < hi && isASCIIWhitespace(buf[lo]) { lo += 1 }
            while hi > lo && isASCIIWhitespace(buf[hi - 1]) { hi -= 1 }
            if lo == hi { return Optional<String?>.some(nil) }
            if lo == 0 && hi == count { return Optional<String?>.some(text) }
            return Optional<String?>.some(String(decoding: buf[lo..<hi], as: UTF8.self))
        }.flatMap { $0 }
        if let result = fast { return result }
        let line = text.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) }
        return line?.isEmpty == false ? line : nil
    }

    /// Parity with `text.split(whereSeparator: \.isNewline).last.map { String($0).trimmingCharacters(in: .whitespaces) } ?? fallback`.
    func lastLineTrimmed(_ text: String, fallback: String) -> String {
        if text.isEmpty { return fallback }
        let fast: String? = text.utf8.withContiguousStorageIfAvailable { buf -> String? in
            var end = buf.count
            while end > 0 {
                let b = buf[end - 1]
                if b >= 0x80 { return nil }
                if !isASCIINewline(b) { break }
                end -= 1
            }
            if end == 0 { return fallback }
            var start = end
            while start > 0 {
                let b = buf[start - 1]
                if b >= 0x80 { return nil }
                if isASCIINewline(b) { break }
                start -= 1
            }
            var lo = start
            var hi = end
            while lo < hi && isASCIIWhitespace(buf[lo]) { lo += 1 }
            while hi > lo && isASCIIWhitespace(buf[hi - 1]) { hi -= 1 }
            if lo == hi { return "" }
            if lo == 0 && hi == buf.count { return text }
            return String(decoding: buf[lo..<hi], as: UTF8.self)
        }.flatMap { $0 }
        if let result = fast { return result }
        return text.split(whereSeparator: \.isNewline).last.map { String($0).trimmingCharacters(in: .whitespaces) } ?? fallback
    }

    func isSSHUser(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Bool {
        let len = end - start
        guard len > 0 && len <= 64 && buf[start] != 0x2D else { return false }
        var i = start
        while i < end {
            let b = buf[i]
            if !(isASCIIAlnum(b) || b == 0x5F || b == 0x2E || b == 0x2B || b == 0x2D) { return false }
            i += 1
        }
        return true
    }

    func isSSHUser(_ name: String) -> Bool {
        let utf8 = name.utf8
        let len = utf8.count
        guard len > 0 && len <= 64 else { return false }
        var first = true
        for b in utf8 {
            if first {
                if b == 0x2D { return false }
                first = false
            }
            if !(isASCIIAlnum(b) || b == 0x5F || b == 0x2E || b == 0x2B || b == 0x2D) { return false }
        }
        return true
    }

    func isSSHHost(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Bool {
        let len = end - start
        guard len > 0 && len <= 253 && buf[start] != 0x2D else { return false }
        var i = start
        while i < end {
            let b = buf[i]
            if !(isASCIIAlnum(b) || b == 0x2E || b == 0x5F || b == 0x2D) { return false }
            i += 1
        }
        return true
    }

    func isSSHHost(_ host: String) -> Bool {
        let utf8 = host.utf8
        let len = utf8.count
        guard len > 0 && len <= 253 else { return false }
        var first = true
        for b in utf8 {
            if first {
                if b == 0x2D { return false }
                first = false
            }
            if !(isASCIIAlnum(b) || b == 0x2E || b == 0x5F || b == 0x2D) { return false }
        }
        return true
    }

    func isRemoteSessionName(_ name: String) -> Bool {
        let utf8 = name.utf8
        let len = utf8.count
        guard len > 0 && len <= 64 else { return false }
        var first = true
        for b in utf8 {
            if first {
                if b == 0x2D || b == 0x2E { return false }
                first = false
            }
            if !(isASCIIAlnum(b) || b == 0x2E || b == 0x5F || b == 0x2D) { return false }
        }
        return true
    }

    func isSafeRemotePath(_ path: String) -> Bool {
        let utf8 = path.utf8
        let len = utf8.count
        guard len > 0 && len <= 512 else { return false }
        var first = true
        for b in utf8 {
            if first {
                if b == 0x2D { return false }
                first = false
            }
            if !(isASCIIAlnum(b) || b == 0x2F || b == 0x2E || b == 0x5F || b == 0x7E || b == 0x2B || b == 0x2D) { return false }
        }
        return true
    }

    func isLocalSocketPath(_ path: String) -> Bool {
        let utf8 = path.utf8
        let len = utf8.count
        guard len > 0 && len <= 1024 else { return false }
        var first = true
        var segLen = 0
        var segAllDots = true
        for b in utf8 {
            if first {
                if b != 0x2F { return false }
                first = false
                continue
            }
            if b == 0x2F {
                if segLen == 2 && segAllDots { return false }
                segLen = 0
                segAllDots = true
            } else {
                if !(isASCIIAlnum(b) || b == 0x2E || b == 0x5F || b == 0x7E || b == 0x2B || b == 0x2D || b == 0x20) { return false }
                segLen += 1
                if b != 0x2E { segAllDots = false }
            }
        }
        return !(segLen == 2 && segAllDots)
    }

    func isServerID(_ text: String, prefix: String) -> Bool {
        let pCount = prefix.utf8.count
        let restCount = text.utf8.count - pCount
        guard restCount >= 8 && restCount <= 64, text.hasPrefix(prefix) else { return false }
        var idx = text.utf8.index(text.utf8.startIndex, offsetBy: pCount)
        let end = text.utf8.endIndex
        while idx < end {
            if !isASCIIAlnum(text.utf8[idx]) { return false }
            text.utf8.formIndex(after: &idx)
        }
        return true
    }

    func isSecretCommandWord(_ word: String) -> Bool {
        let utf8 = word.utf8
        guard !utf8.isEmpty else { return false }
        for b in utf8 {
            if !(isASCIIAlnum(b) || b == 0x24 || b == 0x2F || b == 0x2E || b == 0x5F || b == 0x2D) { return false }
        }
        return true
    }

    func isHexCommitPrefix(_ text: Substring) -> Bool {
        let utf8 = text.utf8
        guard utf8.count == 12 else { return false }
        for b in utf8 {
            if !isASCIIHex(b) { return false }
        }
        return true
    }

    func isLocalChiefHomeID(_ homeID: String) -> Bool {
        let utf8 = homeID.utf8
        guard utf8.count == 8 else { return false }
        for b in utf8 {
            if !isASCIILowerHex(b) { return false }
        }
        return true
    }

    func equalsASCIICaseInsensitive(_ a: String, _ b: String) -> Bool {
        let ua = a.utf8
        let ub = b.utf8
        guard ua.count == ub.count else {
            return a.caseInsensitiveCompare(b) == .orderedSame
        }
        var ia = ua.startIndex
        var ib = ub.startIndex
        let endA = ua.endIndex
        while ia < endA {
            let ca = ua[ia]
            let cb = ub[ib]
            if ca >= 0x80 || cb >= 0x80 {
                return a.caseInsensitiveCompare(b) == .orderedSame
            }
            if asciiLower(ca) != asciiLower(cb) { return false }
            ua.formIndex(after: &ia)
            ub.formIndex(after: &ib)
        }
        return true
    }

    func hasASCIICaseInsensitivePrefix(_ text: String, _ lowerPrefix: StaticString) -> Bool {
        let prefixLen = lowerPrefix.utf8CodeUnitCount
        let utf8 = text.utf8
        guard utf8.count >= prefixLen else { return false }
        let pBase = lowerPrefix.utf8Start
        var idx = utf8.startIndex
        for i in 0..<prefixLen {
            if asciiLower(utf8[idx]) != pBase[i] { return false }
            utf8.formIndex(after: &idx)
        }
        return true
    }
}
