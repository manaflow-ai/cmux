import Foundation

nonisolated extension TerminalLinkResolver {
    @inline(__always)
    static func containsWhitespace(_ text: String) -> Bool {
        let fast: Bool? = text.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
            for b in buf {
                if b >= 0x80 { return nil }
                if BrowserUTF8FastPaths.isWS(b) { return true }
            }
            return false
        } ?? nil
        if let fast { return fast }
        return text.unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.contains)
    }

    @inline(__always)
    private static func isASCIIOpener(_ b: UInt8) -> Bool {
        b == 0x22 || b == 0x27 || b == 0x60 || b == 0x3C || b == 0x5B || b == 0x7B || b == 0x28
    }

    @inline(__always)
    private static func isASCIICloser(_ b: UInt8) -> Bool {
        b == 0x22 || b == 0x27 || b == 0x60 || b == 0x3E || b == 0x5D || b == 0x7D
            || b == 0x2E || b == 0x2C || b == 0x3B || b == 0x3A || b == 0x21 || b == 0x3F
    }

    /// O(N) pure-Swift UTF-8 trim matching `trim(_:)` without `CharacterSet` or `Set<Character>`.
    static func fastTrim(_ text: String) -> String? {
        text.utf8.withContiguousStorageIfAvailable { buf -> String? in
            let n = buf.count
            if n == 0 { return text }
            var lo = 0
            while lo < n {
                let b = buf[lo]
                if b >= 0x80 { return nil }
                if !BrowserUTF8FastPaths.isWS(b) { break }
                lo += 1
            }
            var hi = n
            while hi > lo {
                let b = buf[hi - 1]
                if b >= 0x80 { return nil }
                if !BrowserUTF8FastPaths.isWS(b) { break }
                hi -= 1
            }
            // Strip leading ASCII openers and UTF-8 curly quotes (`“` = E2 80 9C, `‘` = E2 80 98).
            while lo < hi {
                let b = buf[lo]
                if b < 0x80 {
                    if isASCIIOpener(b) { lo += 1; continue }
                    break
                }
                if lo + 2 < hi && b == 0xE2 && buf[lo + 1] == 0x80 && (buf[lo + 2] == 0x9C || buf[lo + 2] == 0x98) {
                    lo += 3; continue
                }
                // Check for combining mark attached to opener edge case: fall back if non-ASCII at boundary.
                break
            }
            // If a combining mark immediately follows the trimmed opener, let Character-level fallback handle it.
            if lo > 0 && lo < hi && buf[lo] >= 0x80 { return nil }
            // Count parentheses once in `[lo..<hi]` so trailing `)` balance check is O(1) per character.
            var openParens = 0, closeParens = 0
            for i in lo..<hi {
                let b = buf[i]
                if b == 0x28 { openParens += 1 }
                else if b == 0x29 { closeParens += 1 }
            }
            while hi > lo {
                let b = buf[hi - 1]
                if b < 0x80 {
                    if isASCIICloser(b) { hi -= 1; continue }
                    if b == 0x29 && openParens < closeParens { closeParens -= 1; hi -= 1; continue }
                    break
                }
                if hi - lo >= 3 && buf[hi - 3] == 0xE2 && buf[hi - 2] == 0x80 && (b == 0x9D || b == 0x99) {
                    hi -= 3; continue
                }
                // Non-ASCII at end could be a combining mark on a closer: fall back only if non-ASCII closer candidate.
                if hi - 1 > lo && (isASCIICloser(buf[hi - 2]) || buf[hi - 2] == 0x29) { return nil }
                break
            }
            if lo == 0 && hi == n { return text }
            return String(decoding: UnsafeBufferPointer(rebasing: buf[lo..<hi]), as: UTF8.self)
        } ?? nil
    }

    static func fastHasScheme(_ text: String) -> Bool? {
        text.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
            let n = buf.count
            guard n >= 3, BrowserUTF8FastPaths.isAlpha(buf[0]) else { return false }
            var i = 1
            while i < n {
                let b = buf[i]
                if b == 0x3A {
                    guard i > 1, i + 1 < n else { return false }
                    let next = buf[i + 1]
                    if next >= 0x80 { return nil }
                    return !BrowserUTF8FastPaths.isDigit(next)
                }
                guard BrowserUTF8FastPaths.isAlnum(b) || b == 0x2B || b == 0x2E || b == 0x2D else { return false }
                i += 1
            }
            return false
        } ?? nil
    }

    static func fastLocation(_ trimmed: String) -> (line: Int, column: Int?)?? {
        trimmed.utf8.withContiguousStorageIfAvailable { buf -> (line: Int, column: Int?)?? in
            let n = buf.count
            var end = n
            var firstVal = -1, secondVal = -1, found = 0
            for _ in 0..<2 {
                var colon = -1
                for i in stride(from: end - 1, through: 0, by: -1) where buf[i] == 0x3A {
                    colon = i; break
                }
                guard colon > 0 else { break }
                let dStart = colon + 1
                let dLen = end - dStart
                guard dLen > 0 && dLen < 10 else { break }
                guard let number = BrowserUTF8FastPaths.parseASCIIDecimalInt(buf, start: dStart, end: end) else { break }
                if found == 0 { firstVal = number } else { secondVal = number }
                found += 1
                end = colon
            }
            if found == 0 { return .some(nil) }
            let line = found == 1 ? firstVal : secondVal
            guard line > 0 else { return .some(nil) }
            return .some((line, found > 1 ? firstVal : nil))
        } ?? nil
    }

    static func fastWithoutLocation(_ path: String) -> String? {
        path.utf8.withContiguousStorageIfAvailable { buf -> String? in
            let n = buf.count
            var end = n
            for _ in 0..<2 {
                var colon = -1
                for i in stride(from: end - 1, through: 0, by: -1) where buf[i] == 0x3A {
                    colon = i; break
                }
                guard colon > 0 else { break }
                let dStart = colon + 1
                guard dStart < end else { break }
                var allDigits = true
                for i in dStart..<end where !BrowserUTF8FastPaths.isDigit(buf[i]) { allDigits = false; break }
                guard allDigits else { break }
                end = colon
            }
            if end == n { return path }
            return String(decoding: UnsafeBufferPointer(rebasing: buf[0..<end]), as: UTF8.self)
        } ?? nil
    }

    static func fastLexical(_ path: String) -> String? {
        path.utf8.withContiguousStorageIfAvailable { buf -> String? in
            let n = buf.count
            var starts: [Int] = []
            var ends: [Int] = []
            starts.reserveCapacity(12)
            ends.reserveCapacity(12)
            var i = 0
            var totalBytes = 0
            while i < n {
                while i < n && buf[i] == 0x2F { i += 1 }
                guard i < n else { break }
                let s = i
                while i < n && buf[i] != 0x2F { i += 1 }
                let len = i - s
                if len == 1 && buf[s] == 0x2E { continue }
                if len == 2 && buf[s] == 0x2E && buf[s + 1] == 0x2E {
                    if let prevS = starts.popLast(), let prevE = ends.popLast() {
                        totalBytes -= (prevE - prevS)
                    }
                    continue
                }
                starts.append(s)
                ends.append(i)
                totalBytes += len
            }
            if starts.isEmpty { return "/" }
            let outLen = starts.count + totalBytes // leading `/` per segment
            return String(unsafeUninitializedCapacity: outLen) { out in
                var dst = 0
                for k in 0..<starts.count {
                    out[dst] = 0x2F; dst += 1
                    for j in starts[k]..<ends[k] { out[dst] = buf[j]; dst += 1 }
                }
                return dst
            }
        } ?? nil
    }

    static func fastWebURL(_ text: String, isTopLevelDomain: (String) -> Bool) -> URL?? {
        text.utf8.withContiguousStorageIfAvailable { buf -> URL?? in
            let n = buf.count
            guard n > 0 else { return .some(nil) }
            var authEnd = n
            for i in 0..<n {
                let b = buf[i]
                if b >= 0x80 { return nil }
                if BrowserUTF8FastPaths.isWS(b) { return .some(nil) }
                if authEnd == n && (b == 0x2F || b == 0x3F || b == 0x23) { authEnd = i }
            }
            guard authEnd > 0 else { return .some(nil) }
            var lastColon = -1
            for i in 0..<authEnd {
                let b = buf[i]
                if b == 0x40 { return .some(nil) }
                if b == 0x3A { lastColon = i }
            }
            var hostEnd = authEnd
            var hasPort = false
            if lastColon >= 0 {
                let pStart = lastColon + 1
                guard pStart < authEnd else { return .some(nil) }
                for i in pStart..<authEnd where !BrowserUTF8FastPaths.isDigit(buf[i]) { return .some(nil) }
                hostEnd = lastColon
                hasPort = true
            }
            // localhost or *.localhost
            if BrowserUTF8FastPaths.equalsLowerASCII(buf, start: 0, end: hostEnd, "localhost")
                || (hostEnd > 10 && BrowserUTF8FastPaths.equalsLowerASCII(buf, start: hostEnd - 10, end: hostEnd, ".localhost")) {
                return .some(URL(string: "http://" + text))
            }
            // Check IPv4 `a.b.c.d` where every octet is valid UInt8 (0...255, matching `UInt8(Substring)`).
            if isStrictIPv4(buf, start: 0, end: hostEnd) {
                return .some(hasPort ? URL(string: "http://" + text) : nil)
            }
            let startsWWW = BrowserUTF8FastPaths.hasPrefixLowerASCII(buf, start: 0, end: hostEnd, "www.")
            guard authEnd < n || hasPort || startsWWW else { return .some(nil) }
            // Validate labels: >= 2 non-empty ASCII alnum/hyphen labels.
            var lastDot = -1
            var labelStart = 0
            for i in 0..<hostEnd {
                let b = buf[i]
                if b == 0x2E {
                    if i == labelStart { return .some(nil) }
                    lastDot = i
                    labelStart = i + 1
                } else {
                    guard BrowserUTF8FastPaths.isAlnum(b) || b == 0x2D else { return .some(nil) }
                }
            }
            guard lastDot >= 0, labelStart < hostEnd else { return .some(nil) }
            let lastLabel = BrowserUTF8FastPaths.lowercasedASCII(buf, start: labelStart, end: hostEnd)
            guard isTopLevelDomain(lastLabel) else { return .some(nil) }
            return .some(URL(string: "https://" + text))
        } ?? nil
    }

    @inline(__always)
    private static func isStrictIPv4(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Bool {
        var parts = 0
        var i = start
        while parts < 4 {
            var val = 0
            var digits = 0
            var hasSign = false
            if i < end && buf[i] == 0x2B { hasSign = true; i += 1 }
            while i < end && buf[i] != 0x2E {
                let b = buf[i]
                guard BrowserUTF8FastPaths.isDigit(b) else { return false }
                val = val * 10 + Int(b &- 0x30)
                if val > 255 { return false }
                digits += 1
                i += 1
            }
            guard digits > 0 && !(hasSign && digits == 0) else { return false }
            parts += 1
            if i == end { return parts == 4 }
            if parts == 4 { return false }
            i += 1 // skip '.'
        }
        return false
    }
}
