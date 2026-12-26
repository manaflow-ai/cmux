import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Fast UTF-8 / ASCII text helpers shared by Search All Windows (`GlobalSearchCorpus`,
/// `GlobalSearchChatSource`, `AgentTranscriptText`).
///
/// Every ASCII fast path falls back verbatim to Swift/Foundation Unicode semantics whenever
/// any non-ASCII byte (or `\r` where `\r\n` grapheme clustering could differ) is present.
package nonisolated struct GlobalSearchText {
    package nonisolated init() {}
    /// True when every byte is `< 0x80` and neither NUL (`0x00`) nor CR (`0x0D`).
    /// Safe for byte-level `memmem`/`memchr` against NUL-delimited flat buffers with exact
    /// parity to Swift `String.contains` (no `\r\n` grapheme cluster, no NUL collision).
    @inline(__always)
    package static func isFlatASCIISafe(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        for b in bytes {
            if b >= 0x80 || b == 0 || b == 0x0D { return false }
        }
        return true
    }

    /// True when every byte is `< 0x80` and not CR (`0x0D`).
    @inline(__always)
    package static func isSafeASCII(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        for b in bytes {
            if b >= 0x80 || b == 0x0D { return false }
        }
        return true
    }

    @inline(__always)
    package static func isASCII(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        for b in bytes where b >= 0x80 { return false }
        return true
    }

    /// ASCII subset of `CharacterSet.whitespaces` (`0x20` space, `0x09` tab).
    @inline(__always)
    package static func isASCIIWhitespaceTrim(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09
    }

    /// ASCII subset of `Character.isWhitespace` (`\t`, `\n`, `\v`, `\f`, `\r`, ` `).
    @inline(__always)
    package static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || (byte >= 0x09 && byte <= 0x0D)
    }

    /// ASCII subset of `Character.isNewline` (`\n`, `\v`, `\f`, `\r`).
    @inline(__always)
    package static func isASCIINewline(_ byte: UInt8) -> Bool {
        byte >= 0x0A && byte <= 0x0D
    }

    @inline(__always)
    package static func lowerASCII(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte
    }

    /// Fast equivalent of `text.trimmingCharacters(in: .whitespaces)` without Foundation bridging
    /// whenever leading/trailing bytes are ASCII. Returns `text` directly when nothing is trimmed.
    package static func trimWhitespaces(_ text: String) -> String {
        var utf8 = text
        let result: String? = utf8.withUTF8 { buf in
            let count = buf.count
            if count == 0 { return "" }
            var lo = 0
            while lo < count, isASCIIWhitespaceTrim(buf[lo]) { lo += 1 }
            if lo == count { return "" }
            if buf[lo] >= 0x80 { return nil }
            var hi = count
            while hi > lo, isASCIIWhitespaceTrim(buf[hi - 1]) { hi -= 1 }
            if buf[hi - 1] >= 0x80 { return nil }
            if lo == 0 && hi == count { return text }
            return String(decoding: UnsafeBufferPointer(rebasing: buf[lo..<hi]), as: UTF8.self)
        }
        return result ?? text.trimmingCharacters(in: .whitespaces)
    }

    /// Fast equivalent of `text.trimmingCharacters(in: .whitespacesAndNewlines)` for ASCII edges.
    package static func trimWhitespacesAndNewlines(_ text: String) -> String {
        var utf8 = text
        let result: String? = utf8.withUTF8 { buf in
            let count = buf.count
            if count == 0 { return "" }
            var lo = 0
            while lo < count, isASCIIWhitespace(buf[lo]) { lo += 1 }
            if lo == count { return "" }
            if buf[lo] >= 0x80 { return nil }
            var hi = count
            while hi > lo, isASCIIWhitespace(buf[hi - 1]) { hi -= 1 }
            if buf[hi - 1] >= 0x80 { return nil }
            if lo == 0 && hi == count { return text }
            return String(decoding: UnsafeBufferPointer(rebasing: buf[lo..<hi]), as: UTF8.self)
        }
        return result ?? text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Fast equivalent of `text.lowercased()` for pure ASCII strings, also reporting whether
    /// the string is flat-ASCII-safe (`< 0x80`, no NUL, no CR).
    package static func fastLowercased(_ text: String) -> (lowered: String, isFlatASCII: Bool) {
        var copy = text
        let fast: (String, Bool)? = copy.withUTF8 { buf in
            var hasUpper = false
            var flatSafe = true
            for b in buf {
                if b >= 0x80 { return nil }
                if b == 0 || b == 0x0D { flatSafe = false }
                if b >= 0x41 && b <= 0x5A { hasUpper = true }
            }
            if !hasUpper { return (text, flatSafe) }
            let lowered = String(unsafeUninitializedCapacity: buf.count) { out in
                for i in 0..<buf.count { out[i] = lowerASCII(buf[i]) }
                return buf.count
            }
            return (lowered, flatSafe)
        }
        if let fast { return fast }
        return (text.lowercased(), false)
    }

    /// Splits `text` on newlines and appends every non-empty whitespace-trimmed line into `out`.
    /// Matches `text.split(whereSeparator: \.isNewline)` + `trimmingCharacters(in: .whitespaces)`
    /// with zero intermediate arrays for ASCII text.
    package static func appendTrimmedLines(from text: String, into out: inout [String]) {
        var copy = text
        let handled: Bool = copy.withUTF8 { buf in
            guard isASCII(buf) else { return false }
            let count = buf.count
            var i = 0
            while i < count {
                while i < count, isASCIINewline(buf[i]) { i += 1 }
                if i >= count { break }
                let lineStart = i
                while i < count, !isASCIINewline(buf[i]) { i += 1 }
                var lo = lineStart
                var hi = i
                while lo < hi, isASCIIWhitespaceTrim(buf[lo]) { lo += 1 }
                while hi > lo, isASCIIWhitespaceTrim(buf[hi - 1]) { hi -= 1 }
                if lo < hi {
                    if lo == 0 && hi == count {
                        out.append(text)
                    } else {
                        out.append(String(decoding: UnsafeBufferPointer(rebasing: buf[lo..<hi]), as: UTF8.self))
                    }
                }
            }
            return true
        }
        if !handled {
            for row in text.split(whereSeparator: \.isNewline) {
                let trimmed = trimWhitespaces(String(row))
                if !trimmed.isEmpty { out.append(trimmed) }
            }
        }
    }

    /// Exact byte-level substring search inside `[base, base + length)` using `memchr`/`memmem`.
    @inline(__always)
    package static func findBytes(
        in base: UnsafePointer<UInt8>,
        length: Int,
        needle: UnsafePointer<UInt8>,
        needleLength: Int
    ) -> Int? {
        guard needleLength > 0, needleLength <= length else { return nil }
        if needleLength == 1 {
            guard let ptr = memchr(base, Int32(needle[0]), length) else { return nil }
            return base.distance(to: ptr.assumingMemoryBound(to: UInt8.self))
        }
        guard let ptr = memmem(base, length, needle, needleLength) else { return nil }
        return base.distance(to: ptr.assumingMemoryBound(to: UInt8.self))
    }

    /// Byte search where haystack ASCII bytes are lowercased on the fly and compared against
    /// `needle` AS-IS (exact parity with `hay.lowercased().contains(needle)` on ASCII).
    @inline(__always)
    package static func findLoweredNeedleInRawASCII(
        base: UnsafePointer<UInt8>,
        length: Int,
        needle: UnsafePointer<UInt8>,
        needleLength: Int
    ) -> Int? {
        guard needleLength > 0, needleLength <= length else { return nil }
        let first = needle[0]
        if first >= 0x41 && first <= 0x5A { return nil }
        let isLetter = first >= 0x61 && first <= 0x7A
        let lastStart = length - needleLength
        var i = 0
        if !isLetter {
            while i <= lastStart {
                guard let hit = memchr(base + i, Int32(first), lastStart - i + 1) else { return nil }
                let pos = base.distance(to: hit.assumingMemoryBound(to: UInt8.self))
                var k = 1
                while k < needleLength, lowerASCII(base[pos + k]) == needle[k] { k += 1 }
                if k == needleLength { return pos }
                i = pos + 1
            }
            return nil
        }
        while i <= lastStart {
            if (base[i] | 0x20) == first {
                var k = 1
                while k < needleLength, lowerASCII(base[i + k]) == needle[k] { k += 1 }
                if k == needleLength { return i }
            }
            i += 1
        }
        return nil
    }

    /// Case-insensitive ASCII byte search (both haystack and needle case-folded),
    /// matching `String.range(of: word, options: .caseInsensitive)` for safe-ASCII strings.
    @inline(__always)
    package static func findCaseInsensitiveASCII(
        base: UnsafePointer<UInt8>,
        length: Int,
        needle: UnsafePointer<UInt8>,
        needleLength: Int
    ) -> Int? {
        guard needleLength > 0, needleLength <= length else { return nil }
        let firstLower = lowerASCII(needle[0])
        let isLetter = firstLower >= 0x61 && firstLower <= 0x7A
        let lastStart = length - needleLength
        var i = 0
        if !isLetter {
            while i <= lastStart {
                guard let hit = memchr(base + i, Int32(firstLower), lastStart - i + 1) else { return nil }
                let pos = base.distance(to: hit.assumingMemoryBound(to: UInt8.self))
                var k = 1
                while k < needleLength, lowerASCII(base[pos + k]) == lowerASCII(needle[k]) { k += 1 }
                if k == needleLength { return pos }
                i = pos + 1
            }
            return nil
        }
        while i <= lastStart {
            if (base[i] | 0x20) == firstLower {
                var k = 1
                while k < needleLength, lowerASCII(base[i + k]) == lowerASCII(needle[k]) { k += 1 }
                if k == needleLength { return i }
            }
            i += 1
        }
        return nil
    }
}
