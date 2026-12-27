import Foundation

/// Zero-regex UTF-8 candidate code scanner (`G-` sender prefix stripping, lookbehind/lookahead
/// verification, and 4-digit year exclusion) for `VerificationMessageParser`.
nonisolated extension VerificationMessageParserFastPath {
    /// Lookup table for `(?<![A-Za-z0-9#$=/._?&@:+-])` (ASCII subset; `€£¥` checked in UTF-8).
    private static let forbiddenLookbehind: [Bool] = {
        var table = [Bool](repeating: false, count: 128)
        for c in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789#$=/._?&@:+-".utf8 {
            table[Int(c)] = true
        }
        return table
    }()

    /// Lookup table for `(?![A-Za-z0-9_/=%+-])`.
    private static let forbiddenLookahead: [Bool] = {
        var table = [Bool](repeating: false, count: 128)
        for c in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_/=%+-".utf8 {
            table[Int(c)] = true
        }
        return table
    }()

    package static func codes(in rawLine: Substring) -> [String] {
        if let result = rawLine.utf8.withContiguousStorageIfAvailable({ extractCodes(from: $0) }) {
            return result
        }
        let bytes = Array(rawLine.utf8)
        return bytes.withUnsafeBufferPointer { extractCodes(from: $0) }
    }

    private static func extractCodes(from raw: UnsafeBufferPointer<UInt8>) -> [String] {
        guard raw.count >= 4 else { return [] }
        if containsSenderPrefixCandidate(raw) {
            let stripped = stripSenderPrefix(raw)
            return stripped.withUnsafeBufferPointer { scanCandidates(in: $0) }
        }
        return scanCandidates(in: raw)
    }

    private static func containsSenderPrefixCandidate(_ buf: UnsafeBufferPointer<UInt8>) -> Bool {
        let count = buf.count
        guard count >= 6 else { return false }
        for i in 0..<(count - 5) {
            if buf[i] == 0x47 && buf[i + 1] == 0x2D { return true }
        }
        return false
    }

    /// Strips `(?<![A-Za-z0-9])G-(?=[0-9]{4,8}(?![0-9]))`.
    private static func stripSenderPrefix(_ buf: UnsafeBufferPointer<UInt8>) -> [UInt8] {
        let count = buf.count
        var out: [UInt8] = []
        out.reserveCapacity(count)
        var i = 0
        while i < count {
            if buf[i] == 0x47 && i + 1 < count && buf[i + 1] == 0x2D,
               (i == 0 || !isASCIIAlnum(buf[i - 1])) {
                var d = i + 2
                while d < count && isASCIIDigit(buf[d]) { d += 1 }
                let digitCount = d - (i + 2)
                if digitCount >= 4 && digitCount <= 8 {
                    i += 2
                    continue
                }
            }
            out.append(buf[i])
            i += 1
        }
        return out
    }

    private static func scanCandidates(in buf: UnsafeBufferPointer<UInt8>) -> [String] {
        let count = buf.count
        guard count >= 4 else { return [] }
        var out: [String] = []
        var i = 0

        while i < count {
            let b = buf[i]
            guard isUpperOrDigit(b), passesLookbehind(buf, at: i) else {
                i += 1
                continue
            }

            // Alt 1: [0-9]{3}[ -][0-9]{3}
            if i + 7 <= count,
               isASCIIDigit(b), isASCIIDigit(buf[i + 1]), isASCIIDigit(buf[i + 2]),
               (buf[i + 3] == 0x20 || buf[i + 3] == 0x2D),
               isASCIIDigit(buf[i + 4]), isASCIIDigit(buf[i + 5]), isASCIIDigit(buf[i + 6]),
               passesLookahead(buf, at: i + 7) {
                let code = String(unsafeUninitializedCapacity: 6) { dst in
                    dst[0] = buf[i]; dst[1] = buf[i + 1]; dst[2] = buf[i + 2]
                    dst[3] = buf[i + 4]; dst[4] = buf[i + 5]; dst[5] = buf[i + 6]
                    return 6
                }
                out.append(code)
                i += 7
                continue
            }

            // Alt 2: [0-9]{4,8}
            if isASCIIDigit(b) {
                var dEnd = i + 1
                while dEnd < count && isASCIIDigit(buf[dEnd]) { dEnd += 1 }
                let dLen = dEnd - i
                if dLen >= 4 && dLen <= 8 && passesLookahead(buf, at: dEnd) {
                    if !isFourDigitYear(buf, start: i, length: dLen) {
                        out.append(asciiString(buf, start: i, count: dLen))
                    }
                    i = dEnd
                    continue
                }
            }

            // Alt 3: (?=[A-Z0-9]*[0-9])(?=[A-Z0-9]*[A-Z])[A-Z0-9]{6,8}
            do {
                var aEnd = i
                var hasDigit = false
                var hasUpper = false
                while aEnd < count && isUpperOrDigit(buf[aEnd]) {
                    if isASCIIDigit(buf[aEnd]) { hasDigit = true } else { hasUpper = true }
                    aEnd += 1
                }
                let aLen = aEnd - i
                if aLen >= 6 && aLen <= 8 && hasDigit && hasUpper && passesLookahead(buf, at: aEnd) {
                    out.append(asciiString(buf, start: i, count: aLen))
                    i = aEnd
                    continue
                }
            }

            // Alt 4: [A-Z0-9]{3}-[A-Z0-9]{3}
            if i + 7 <= count,
               isUpperOrDigit(buf[i + 1]), isUpperOrDigit(buf[i + 2]),
               buf[i + 3] == 0x2D,
               isUpperOrDigit(buf[i + 4]), isUpperOrDigit(buf[i + 5]), isUpperOrDigit(buf[i + 6]),
               passesLookahead(buf, at: i + 7) {
                let code = String(unsafeUninitializedCapacity: 6) { dst in
                    dst[0] = buf[i]; dst[1] = buf[i + 1]; dst[2] = buf[i + 2]
                    dst[3] = buf[i + 4]; dst[4] = buf[i + 5]; dst[5] = buf[i + 6]
                    return 6
                }
                out.append(code)
                i += 7
                continue
            }

            i += 1
        }
        return out
    }

    @inline(__always)
    private static func passesLookbehind(_ buf: UnsafeBufferPointer<UInt8>, at i: Int) -> Bool {
        if i == 0 { return true }
        let prev = buf[i - 1]
        if prev < 0x80 {
            if forbiddenLookbehind[Int(prev)] { return false }
            if prev == 0x20 && i >= 2 && isASCIIDigit(buf[i - 2]) { return false }
            return true
        }
        if i >= 2 && buf[i - 2] == 0xC2 && (prev == 0xA3 || prev == 0xA5) { return false }
        if i >= 3 && buf[i - 3] == 0xE2 && buf[i - 2] == 0x82 && prev == 0xAC { return false }
        return true
    }

    @inline(__always)
    private static func passesLookahead(_ buf: UnsafeBufferPointer<UInt8>, at end: Int) -> Bool {
        if end >= buf.count { return true }
        let next = buf[end]
        if next < 0x80 && forbiddenLookahead[Int(next)] { return false }
        if (next == 0x2E || next == 0x2C || next == 0x20) && end + 1 < buf.count && isASCIIDigit(buf[end + 1]) {
            return false
        }
        return true
    }

    @inline(__always)
    private static func isFourDigitYear(_ buf: UnsafeBufferPointer<UInt8>, start: Int, length: Int) -> Bool {
        guard length == 4 else { return false }
        let value = Int(buf[start] - 0x30) * 1000
            + Int(buf[start + 1] - 0x30) * 100
            + Int(buf[start + 2] - 0x30) * 10
            + Int(buf[start + 3] - 0x30)
        return value >= 1900 && value <= 2099
    }
}
