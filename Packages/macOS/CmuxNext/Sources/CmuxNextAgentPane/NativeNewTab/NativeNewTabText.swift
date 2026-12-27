#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Pre-folded search query used across all Native New Tab ranking passes so
/// the query is trimmed and case-folded once per keystroke instead of once per item.
nonisolated struct NativeNewTabNeedle: Sendable {
    let isSafeASCII: Bool
    let asciiBytes: [UInt8]
    let charCount: Int
    let allowSubstring: Bool
    let firstByte: UInt8
    let firstByteIsLetter: Bool
    private let unicodeLowered: String

    init(trimmedQuery: String) {
        if NativeNewTabText.isSafeASCII(trimmedQuery) {
            var bytes = [UInt8]()
            bytes.reserveCapacity(trimmedQuery.utf8.count)
            for byte in trimmedQuery.utf8 {
                bytes.append(NativeNewTabText.asciiLower(byte))
            }
            self.isSafeASCII = true
            self.asciiBytes = bytes
            self.charCount = bytes.count
            self.allowSubstring = bytes.count >= 3
            let first = bytes.first ?? 0
            self.firstByte = first
            self.firstByteIsLetter = first >= 0x61 && first <= 0x7A
            self.unicodeLowered = ""
        } else {
            let lowered = trimmedQuery.lowercased()
            self.isSafeASCII = false
            self.asciiBytes = []
            self.charCount = lowered.count
            self.allowSubstring = lowered.count >= 3
            self.firstByte = 0
            self.firstByteIsLetter = false
            self.unicodeLowered = lowered
        }
    }

    var isEmpty: Bool { charCount == 0 }

    /// Lowercased `String` representation for Unicode fallback paths.
    var loweredString: String {
        isSafeASCII ? String(decoding: asciiBytes, as: UTF8.self) : unicodeLowered
    }
}

/// Zero-allocation ASCII/UTF-8 text helpers for Native New Tab ranking.
///
/// Every helper guarantees exact parity with Foundation/Swift `String` semantics:
/// inputs containing non-ASCII bytes or CR (`0x0D`, which can pair with LF into a
/// single grapheme cluster) fall back to the exact Unicode path.
nonisolated struct NativeNewTabText: Sendable {
    init() {}

    @inline(__always)
    static func asciiLower(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte
    }

    @inline(__always)
    static func isWordSeparator(_ byte: UInt8) -> Bool {
        // " /._:@#-"
        switch byte {
        case 0x20, 0x2F, 0x2E, 0x5F, 0x3A, 0x40, 0x23, 0x2D: true
        default: false
        }
    }

    @inline(__always)
    static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09
    }

    @inline(__always)
    static func isASCIIWhitespaceOrNewline(_ byte: UInt8) -> Bool {
        byte == 0x20 || (byte >= 0x09 && byte <= 0x0D)
    }

    /// True when every byte is strictly `< 0x80` and not CR (`0x0D`).
    /// For safe-ASCII strings, every UTF-8 byte is a single Unicode grapheme cluster
    /// and `String.lowercased()` maps only `A-Z` to `a-z`.
    @inline(__always)
    static func isSafeASCIIBuffer(_ buf: UnsafeBufferPointer<UInt8>) -> Bool {
        let count = buf.count
        guard count > 0, let base = buf.baseAddress else { return true }
        var i = 0
        if count >= 8 {
            let raw = UnsafeRawPointer(base)
            let crMask: UInt64 = 0x0D0D_0D0D_0D0D_0D0D
            let ones: UInt64 = 0x0101_0101_0101_0101
            let highs: UInt64 = 0x8080_8080_8080_8080
            while i + 8 <= count {
                let word = raw.loadUnaligned(fromByteOffset: i, as: UInt64.self)
                if (word & highs) != 0 { return false }
                let x = word ^ crMask
                if ((x &- ones) & ~x & highs) != 0 { return false }
                i += 8
            }
        }
        while i < count {
            let b = base[i]
            if b >= 0x80 || b == 0x0D { return false }
            i += 1
        }
        return true
    }

    static func isSafeASCII(_ text: String) -> Bool {
        if let result = text.utf8.withContiguousStorageIfAvailable({ isSafeASCIIBuffer($0) }) {
            return result
        }
        for b in text.utf8 {
            if b >= 0x80 || b == 0x0D { return false }
        }
        return true
    }

    /// Exact equivalent of `text.trimmingCharacters(in: .whitespacesAndNewlines)`.
    static func trimWhitespacesAndNewlines(_ text: String) -> String {
        let result: String?? = text.utf8.withContiguousStorageIfAvailable { buf -> String? in
            let count = buf.count
            guard count > 0, let base = buf.baseAddress else { return "" }
            var start = 0
            while start < count {
                let b = base[start]
                if b >= 0x80 { return nil }
                if !isASCIIWhitespaceOrNewline(b) { break }
                start += 1
            }
            if start == count { return "" }
            var end = count
            while end > start {
                let b = base[end - 1]
                if b >= 0x80 { return nil }
                if !isASCIIWhitespaceOrNewline(b) { break }
                end -= 1
            }
            if start == 0 && end == count { return text }
            return String(decoding: UnsafeBufferPointer(start: base + start, count: end - start), as: UTF8.self)
        }
        return (result ?? nil) ?? text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Exact equivalent of `text.trimmingCharacters(in: .whitespaces)`.
    static func trimWhitespaces(_ text: Substring) -> String {
        let result: String?? = text.utf8.withContiguousStorageIfAvailable { buf -> String? in
            let count = buf.count
            guard count > 0, let base = buf.baseAddress else { return "" }
            var start = 0
            while start < count {
                let b = base[start]
                if b >= 0x80 { return nil }
                if !isASCIIWhitespace(b) { break }
                start += 1
            }
            if start == count { return "" }
            var end = count
            while end > start {
                let b = base[end - 1]
                if b >= 0x80 { return nil }
                if !isASCIIWhitespace(b) { break }
                end -= 1
            }
            if start == 0 && end == count { return String(text) }
            return String(decoding: UnsafeBufferPointer(start: base + start, count: end - start), as: UTF8.self)
        }
        return (result ?? nil) ?? text.trimmingCharacters(in: .whitespaces)
    }

    /// True iff `trimWhitespacesAndNewlines(text).isEmpty`, without allocating.
    static func isTrimmedEmpty(_ text: String) -> Bool {
        if let fast = text.utf8.withContiguousStorageIfAvailable({ buf -> Bool? in
            let count = buf.count
            guard count > 0, let base = buf.baseAddress else { return true }
            for i in 0..<count {
                let b = base[i]
                if b >= 0x80 { return nil }
                if !isASCIIWhitespaceOrNewline(b) { return false }
            }
            return true
        }), let fast {
            return fast
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Exact equivalent of `text.contains(where: \.isWhitespace)`.
    static func containsWhitespace(_ text: String) -> Bool {
        if let fast = text.utf8.withContiguousStorageIfAvailable({ buf -> Bool? in
            let count = buf.count
            guard count > 0, let base = buf.baseAddress else { return false }
            for i in 0..<count {
                let b = base[i]
                if b >= 0x80 { return nil }
                if isASCIIWhitespaceOrNewline(b) { return true }
            }
            return false
        }), let fast {
            return fast
        }
        return text.contains(where: \.isWhitespace)
    }

    /// Exact equivalent of `text.lowercased().range(of: needle)` scored by:
    /// 3 for prefix, 2 for word start (`" /._:@#-"`), 1 for substring (when `needle.charCount >= 3`), 0 for none.
    ///
    /// When `minScore >= 3`, checks prefix only (returning 3 or 0) without scanning the rest of `text`.
    static func matchScore(_ needle: NativeNewTabNeedle, in text: String, minScore: Int = 1) -> Int {
        guard !needle.isEmpty else { return 0 }
        if needle.isSafeASCII {
            let fast: Int?? = text.utf8.withContiguousStorageIfAvailable { buf -> Int? in
                let hayLen = buf.count
                let nLen = needle.charCount
                guard hayLen >= nLen, let hayBase = buf.baseAddress else { return 0 }

                if minScore >= 3 {
                    let b0 = hayBase[0]
                    if b0 < 0x80 {
                        let firstMatch = needle.firstByteIsLetter
                            ? ((b0 | 0x20) == needle.firstByte)
                            : (b0 == needle.firstByte)
                        if !firstMatch { return 0 }
                    } else {
                        return nil
                    }
                    return needle.asciiBytes.withUnsafeBufferPointer { nBuf -> Int? in
                        guard let nBase = nBuf.baseAddress else { return 0 }
                        for j in 1..<nLen {
                            let b = hayBase[j]
                            if b >= 0x80 || b == 0x0D { return nil }
                            if asciiLower(b) != nBase[j] { return 0 }
                        }
                        if hayLen > nLen {
                            let next = hayBase[nLen]
                            if next >= 0x80 || next == 0x0A { return nil }
                        }
                        return 3
                    }
                }

                guard isSafeASCIIBuffer(buf) else { return nil }
                return needle.asciiBytes.withUnsafeBufferPointer { nBuf -> Int in
                    guard let nBase = nBuf.baseAddress else { return 0 }
                    return matchScoreRawASCII(nBase: nBase, nLen: nLen, firstByte: needle.firstByte,
                                              firstIsLetter: needle.firstByteIsLetter, allowSub: needle.allowSubstring,
                                              hayBase: hayBase, hayLen: hayLen, minScore: minScore)
                }
            }
            if let fast, let score = fast { return score }
        }
        return matchScorePreloweredUnicode(needle, in: text.lowercased())
    }

    @inline(__always)
    static func matchScoreRawASCII(
        nBase: UnsafePointer<UInt8>, nLen: Int, firstByte: UInt8, firstIsLetter: Bool, allowSub: Bool,
        hayBase: UnsafePointer<UInt8>, hayLen: Int, minScore: Int
    ) -> Int {
        guard hayLen >= nLen, nLen > 0 else { return 0 }
        var prefixMatches = true
        for j in 0..<nLen {
            if asciiLower(hayBase[j]) != nBase[j] {
                prefixMatches = false
                break
            }
        }
        if prefixMatches { return 3 }
        if minScore >= 3 { return 0 }

        let lastStart = hayLen - nLen
        guard lastStart >= 1 else { return 0 }
        var i = 1
        while i <= lastStart {
            let b = hayBase[i]
            let hit = firstIsLetter ? ((b | 0x20) == firstByte) : (b == firstByte)
            if hit {
                var matched = true
                var j = 1
                while j < nLen {
                    if asciiLower(hayBase[i + j]) != nBase[j] {
                        matched = false
                        break
                    }
                    j += 1
                }
                if matched {
                    return isWordSeparator(hayBase[i - 1]) ? 2 : (allowSub ? 1 : 0)
                }
            }
            i += 1
        }
        return 0
    }

    /// Scores a pre-lowercased, safe-ASCII byte slice using `memchr` + `memcmp`.
    @inline(__always)
    static func matchScoreFoldedASCII(
        nBase: UnsafePointer<UInt8>, nLen: Int, firstByte: UInt8, allowSub: Bool,
        hayBase: UnsafePointer<UInt8>, hayLen: Int, minScore: Int
    ) -> Int {
        guard hayLen >= nLen, nLen > 0 else { return 0 }
        if hayBase[0] == firstByte && (nLen == 1 || memcmp(hayBase + 1, nBase + 1, nLen - 1) == 0) {
            return 3
        }
        if minScore >= 3 { return 0 }
        let lastStart = hayLen - nLen
        guard lastStart >= 1 else { return 0 }
        let needleInt = Int32(firstByte)
        var pos = 1
        while pos <= lastStart {
            let searchLen = lastStart - pos + 1
            guard let found = memchr(hayBase + pos, needleInt, searchLen) else { return 0 }
            let idx = hayBase.distance(to: found.assumingMemoryBound(to: UInt8.self))
            if nLen == 1 || memcmp(hayBase + idx + 1, nBase + 1, nLen - 1) == 0 {
                return isWordSeparator(hayBase[idx - 1]) ? 2 : (allowSub ? 1 : 0)
            }
            pos = idx + 1
        }
        return 0
    }

    /// Exact Unicode fallback on an already-lowercased haystack `String`.
    static func matchScorePreloweredUnicode(_ needle: NativeNewTabNeedle, in hay: String) -> Int {
        let lowerNeedle = needle.loweredString
        guard let range = hay.range(of: lowerNeedle) else { return 0 }
        if range.lowerBound == hay.startIndex { return 3 }
        let before = hay[hay.index(before: range.lowerBound)]
        if " /._:@#-".contains(before) { return 2 }
        return needle.allowSubstring ? 1 : 0
    }
}
