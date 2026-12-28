import CmuxNextDesign
import Foundation

/// Zero-allocation UTF-8 fast paths for sidebar filtering, trimming, color/hex parsing, and URL/path formatting.
/// Every ASCII path preserves exact Foundation/ICU semantics and falls back on non-ASCII boundary inputs.
nonisolated enum SidebarUTF8Helpers {
    @inline(__always)
    static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09
    }

    @inline(__always)
    static func isASCIIWhitespaceOrNewline(_ b: UInt8) -> Bool {
        b == 0x20 || (b >= 0x09 && b <= 0x0D)
    }

    @inline(__always)
    static func asciiLower(_ b: UInt8) -> UInt8 {
        (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b
    }

    static func isASCII(_ text: String) -> Bool {
        var copy = text
        return copy.withUTF8 { buf in
            for b in buf where b >= 0x80 { return false }
            return true
        }
    }

    static func hasNonWhitespace(_ text: String) -> Bool {
        var copy = text
        let result: Bool? = copy.withUTF8 { buf in
            for b in buf {
                if b >= 0x80 { return nil }
                if !isASCIIWhitespaceOrNewline(b) { return true }
            }
            return false
        }
        return result ?? text.contains(where: { !$0.isWhitespace })
    }

    /// Case-insensitive ASCII substring search against a pre-lowercased ASCII `needle`.
    /// Returns `false` for empty `needle`, matching Swift `String.contains("")`.
    static func asciiContainsLowercased(_ haystack: String, needle: [UInt8]) -> Bool {
        let m = needle.count
        guard m > 0 else { return false }
        var copy = haystack
        return copy.withUTF8 { hay in
            let n = hay.count
            guard m <= n else { return false }
            let first = needle[0]
            if m == 1 {
                for i in 0..<n where asciiLower(hay[i]) == first { return true }
                return false
            }
            let last = needle[m - 1]
            let limit = n - m
            var i = 0
            while i <= limit {
                if asciiLower(hay[i]) == first && asciiLower(hay[i + m - 1]) == last {
                    var j = 1
                    while j < m - 1 && asciiLower(hay[i + j]) == needle[j] { j += 1 }
                    if j == m - 1 { return true }
                }
                i += 1
            }
            return false
        }
    }

    /// Fast `trimmingCharacters(in: .whitespacesAndNewlines)` avoiding NSString bridging and allocation on ASCII inputs.
    static func trimmedWhitespaceAndNewlines(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        var copy = text
        let fast: String? = copy.withUTF8 { buf in
            var start = 0
            var end = buf.count
            while start < end {
                let b = buf[start]
                if b >= 0x80 { return nil }
                if !isASCIIWhitespaceOrNewline(b) { break }
                start += 1
            }
            if start == end { return "" }
            while end > start {
                let b = buf[end - 1]
                if b >= 0x80 { return nil }
                if !isASCIIWhitespaceOrNewline(b) { break }
                end -= 1
            }
            if start == 0 && end == buf.count { return text }
            return String(decoding: UnsafeBufferPointer(rebasing: buf[start..<end]), as: UTF8.self)
        }
        return fast ?? text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Zero-allocation check for `!a.trimmed.isEmpty && a.trimmed == b.trimmed` (whitespace & newlines).
    static func trimmedEqualNonEmpty(_ a: String, _ b: String) -> Bool {
        var copyA = a
        var copyB = b
        let fast: Bool? = copyA.withUTF8 { bufA in
            var aStart = 0, aEnd = bufA.count
            while aStart < aEnd {
                let ch = bufA[aStart]
                if ch >= 0x80 { return nil }
                if !isASCIIWhitespaceOrNewline(ch) { break }
                aStart += 1
            }
            if aStart == aEnd { return false }
            while aEnd > aStart {
                let ch = bufA[aEnd - 1]
                if ch >= 0x80 { return nil }
                if !isASCIIWhitespaceOrNewline(ch) { break }
                aEnd -= 1
            }
            return copyB.withUTF8 { bufB in
                var bStart = 0, bEnd = bufB.count
                while bStart < bEnd {
                    let ch = bufB[bStart]
                    if ch >= 0x80 { return nil }
                    if !isASCIIWhitespaceOrNewline(ch) { break }
                    bStart += 1
                }
                if bStart == bEnd { return false }
                while bEnd > bStart {
                    let ch = bufB[bEnd - 1]
                    if ch >= 0x80 { return nil }
                    if !isASCIIWhitespaceOrNewline(ch) { break }
                    bEnd -= 1
                }
                let len = aEnd - aStart
                guard len == bEnd - bStart else { return false }
                for i in 0..<len where bufA[aStart + i] != bufB[bStart + i] { return false }
                return true
            }
        }
        if let fast { return fast }
        let name = a.trimmingCharacters(in: .whitespacesAndNewlines)
        return !name.isEmpty && b.trimmingCharacters(in: .whitespacesAndNewlines) == name
    }

    @inline(__always)
    static func hexNibble(_ b: UInt8) -> UInt32? {
        switch b {
        case 0x30...0x39: UInt32(b &- 0x30)
        case 0x41...0x46: UInt32(b &- 0x37)
        case 0x61...0x66: UInt32(b &- 0x57)
        default: nil
        }
    }

    /// Parses `count` ASCII hex bytes (6 or 8) starting at `offset` in `buf`, matching `UInt32(_, radix: 16)`.
    private static func parseHex(_ buf: UnsafeBufferPointer<UInt8>, start: Int, count: Int) -> UInt32? {
        guard count > 0, start + count <= buf.count else { return nil }
        var i = start
        let end = start + count
        if buf[i] == 0x2B { // Swift UInt32(_, radix: 16) accepts a leading `+` followed by >= 1 hex digit.
            i += 1
            guard i < end else { return nil }
        }
        var value: UInt32 = 0
        while i < end {
            guard let nibble = hexNibble(buf[i]) else { return nil }
            value = (value << 4) | nibble
            i += 1
        }
        return value
    }

    /// Parses `#RRGGBB` or `RRGGBB` into 24-bit RGB without allocating.
    static func parseHex6(_ text: String, allowLeadingHash: Bool) -> UInt32? {
        var copy = text
        return copy.withUTF8 { buf in
            let start = (allowLeadingHash && buf.first == 0x23) ? 1 : 0
            let len = buf.count - start
            guard len == 6 else { return nil }
            return parseHex(buf, start: start, count: 6)
        }
    }

    /// Parses `#RRGGBB` or `#RRGGBBAA` into 0xRRGGBBAA without allocating.
    static func parseHashHexRGBA(_ text: String) -> UInt32? {
        var copy = text
        return copy.withUTF8 { buf in
            guard buf.first == 0x23 else { return nil }
            let len = buf.count - 1
            guard len == 6 || len == 8, let raw = parseHex(buf, start: 1, count: len) else { return nil }
            return len == 6 ? (raw << 8 | 0xFF) : raw
        }
    }

    /// Zero-allocation ASCII case-insensitive lookup of `GroupColor` (plus `"gray"` -> `.grey`), with Unicode fallback.
    static func parsePaletteColor(_ text: String) -> GroupColor? {
        var copy = text
        let fast: GroupColor?? = copy.withUTF8 { buf in
            for b in buf where b >= 0x80 { return nil }
            switch buf.count {
            case 3:
                if asciiLower(buf[0]) == 0x72 && asciiLower(buf[1]) == 0x65 && asciiLower(buf[2]) == 0x64 { return .some(.red) }
                return .some(nil)
            case 4:
                let b0 = asciiLower(buf[0]), b1 = asciiLower(buf[1]), b2 = asciiLower(buf[2]), b3 = asciiLower(buf[3])
                if b0 == 0x67 && b1 == 0x72 && (b2 == 0x65 || b2 == 0x61) && b3 == 0x79 { return .some(.grey) }
                if b0 == 0x62 && b1 == 0x6C && b2 == 0x75 && b3 == 0x65 { return .some(.blue) }
                if b0 == 0x70 && b1 == 0x69 && b2 == 0x6E && b3 == 0x6B { return .some(.pink) }
                if b0 == 0x63 && b1 == 0x79 && b2 == 0x61 && b3 == 0x6E { return .some(.cyan) }
                return .some(nil)
            case 5:
                if asciiLower(buf[0]) == 0x67 && asciiLower(buf[1]) == 0x72 && asciiLower(buf[2]) == 0x65
                    && asciiLower(buf[3]) == 0x65 && asciiLower(buf[4]) == 0x6E { return .some(.green) }
                return .some(nil)
            case 6:
                let b0 = asciiLower(buf[0]), b1 = asciiLower(buf[1]), b2 = asciiLower(buf[2])
                let b3 = asciiLower(buf[3]), b4 = asciiLower(buf[4]), b5 = asciiLower(buf[5])
                if b0 == 0x79 && b1 == 0x65 && b2 == 0x6C && b3 == 0x6C && b4 == 0x6F && b5 == 0x77 { return .some(.yellow) }
                if b0 == 0x70 && b1 == 0x75 && b2 == 0x72 && b3 == 0x70 && b4 == 0x6C && b5 == 0x65 { return .some(.purple) }
                if b0 == 0x6F && b1 == 0x72 && b2 == 0x61 && b3 == 0x6E && b4 == 0x67 && b5 == 0x65 { return .some(.orange) }
                return .some(nil)
            default:
                return .some(nil)
            }
        }
        if let fast { return fast }
        let lower = text.lowercased()
        return GroupColor(rawValue: lower) ?? (lower == "gray" ? .grey : nil)
    }

    /// Zero-allocation ASCII case-insensitive check for `"http"` or `"https"`.
    static func isHTTPOrHTTPS(_ scheme: String) -> Bool {
        var copy = scheme
        return copy.withUTF8 { buf in
            guard buf.count == 4 || buf.count == 5 else { return false }
            guard asciiLower(buf[0]) == 0x68 && asciiLower(buf[1]) == 0x74
                && asciiLower(buf[2]) == 0x74 && asciiLower(buf[3]) == 0x70 else { return false }
            return buf.count == 4 || asciiLower(buf[4]) == 0x73
        }
    }
}
