#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Pure-Swift UTF-8 byte scanners and ASCII case-insensitive helpers for hot paths in
/// `CmuxNextBrowser`. Every helper falls back to Foundation/Unicode semantics whenever non-ASCII
/// bytes appear, preserving exact behavior while avoiding `CharacterSet`, `NSString` bridging,
/// and intermediate `String` allocations on ASCII inputs.
nonisolated enum BrowserUTF8FastPaths {
    @inline(__always)
    static func lower(_ b: UInt8) -> UInt8 {
        (b &- 0x41) < 26 ? (b | 0x20) : b
    }

    @inline(__always)
    static func isDigit(_ b: UInt8) -> Bool {
        (b &- 0x30) < 10
    }

    @inline(__always)
    static func isAlpha(_ b: UInt8) -> Bool {
        ((b | 0x20) &- 0x61) < 26
    }

    @inline(__always)
    static func isAlnum(_ b: UInt8) -> Bool {
        isDigit(b) || isAlpha(b)
    }

    @inline(__always)
    static func isHexLower(_ b: UInt8) -> Bool {
        isDigit(b) || (b &- 0x61) < 6
    }

    @inline(__always)
    static func hexValue(_ b: UInt8) -> UInt8? {
        if (b &- 0x30) < 10 { return b &- 0x30 }
        let lo = b | 0x20
        if (lo &- 0x61) < 6 { return lo &- 0x57 }
        return nil
    }

    /// Matches `CharacterSet.whitespaces` on ASCII (`0x09`, `0x20`).
    @inline(__always)
    static func isHorizontalWS(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09
    }

    /// Matches `CharacterSet.newlines` and `Character.isNewline` on ASCII (`0x0A...0x0D`).
    @inline(__always)
    static func isNewline(_ b: UInt8) -> Bool {
        b >= 0x0A && b <= 0x0D
    }

    /// Matches `CharacterSet.whitespacesAndNewlines` and `Character.isWhitespace` on ASCII.
    @inline(__always)
    static func isWS(_ b: UInt8) -> Bool {
        b == 0x20 || (b >= 0x09 && b <= 0x0D)
    }

    /// Matches `CharacterSet.controlCharacters` on ASCII (`0x00...0x1F`, `0x7F`).
    @inline(__always)
    static func isControl(_ b: UInt8) -> Bool {
        b < 0x20 || b == 0x7F
    }

    @inline(__always)
    static func isPureASCII(_ buf: UnsafeBufferPointer<UInt8>) -> Bool {
        for b in buf where b >= 0x80 { return false }
        return true
    }

    /// Pure ASCII without `\r`, so UTF-8 byte count == `String.count` == UTF-16 count.
    @inline(__always)
    static func isSafeASCII(_ buf: UnsafeBufferPointer<UInt8>) -> Bool {
        for b in buf where b >= 0x80 || b == 0x0D { return false }
        return true
    }

    /// Trims leading/trailing `whitespacesAndNewlines` without allocating when already trimmed ASCII.
    @inline(__always)
    static func trimWhitespace(_ text: String) -> String {
        let fast: String? = text.utf8.withContiguousStorageIfAvailable { buf -> String? in
            let n = buf.count
            if n == 0 { return text }
            var lo = 0
            while lo < n {
                let b = buf[lo]
                if b >= 0x80 { return nil }
                if !isWS(b) { break }
                lo += 1
            }
            if lo == n { return "" }
            var hi = n
            while hi > lo {
                let b = buf[hi - 1]
                if b >= 0x80 { return nil }
                if !isWS(b) { break }
                hi -= 1
            }
            if lo == 0 && hi == n { return text }
            return String(decoding: UnsafeBufferPointer(rebasing: buf[lo..<hi]), as: UTF8.self)
        } ?? nil
        return fast ?? text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Trims leading/trailing `whitespaces` (`0x20`, `0x09`) without allocating when already trimmed ASCII.
    @inline(__always)
    static func trimHorizontalWhitespace(_ text: String) -> String {
        let fast: String? = text.utf8.withContiguousStorageIfAvailable { buf -> String? in
            let n = buf.count
            if n == 0 { return text }
            var lo = 0
            while lo < n {
                let b = buf[lo]
                if b >= 0x80 { return nil }
                if !isHorizontalWS(b) { break }
                lo += 1
            }
            if lo == n { return "" }
            var hi = n
            while hi > lo {
                let b = buf[hi - 1]
                if b >= 0x80 { return nil }
                if !isHorizontalWS(b) { break }
                hi -= 1
            }
            if lo == 0 && hi == n { return text }
            return String(decoding: UnsafeBufferPointer(rebasing: buf[lo..<hi]), as: UTF8.self)
        } ?? nil
        return fast ?? text.trimmingCharacters(in: .whitespaces)
    }

    /// ASCII case-insensitive equality against a lowercased ASCII literal byte array.
    @inline(__always)
    static func equalsLowerASCII(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int, _ lowerLiteral: StaticString) -> Bool {
        let len = end - start
        guard len == lowerLiteral.utf8CodeUnitCount else { return false }
        let ptr = lowerLiteral.utf8Start
        for i in 0..<len where lower(buf[start + i]) != ptr[i] { return false }
        return true
    }

    /// ASCII case-insensitive prefix check against a lowercased ASCII literal.
    @inline(__always)
    static func hasPrefixLowerASCII(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int, _ lowerLiteral: StaticString) -> Bool {
        let len = lowerLiteral.utf8CodeUnitCount
        guard end - start >= len else { return false }
        let ptr = lowerLiteral.utf8Start
        for i in 0..<len where lower(buf[start + i]) != ptr[i] { return false }
        return true
    }

    /// ASCII case-insensitive equality of two UTF-8 buffer slices.
    @inline(__always)
    static func equalsCI(_ a: UnsafeBufferPointer<UInt8>, _ aStart: Int, _ aEnd: Int,
                         _ b: UnsafeBufferPointer<UInt8>, _ bStart: Int, _ bEnd: Int) -> Bool {
        let len = aEnd - aStart
        guard len == bEnd - bStart else { return false }
        for i in 0..<len where lower(a[aStart + i]) != lower(b[bStart + i]) { return false }
        return true
    }

    /// ASCII case-insensitive substring search of a lowercased ASCII literal in `buf[start..<end]`.
    @inline(__always)
    static func containsLowerASCII(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int, _ lowerLiteral: StaticString) -> Bool {
        let m = lowerLiteral.utf8CodeUnitCount
        if m == 0 { return true }
        let limit = end - m
        guard start <= limit else { return false }
        let ptr = lowerLiteral.utf8Start
        let first = ptr[0]
        var i = start
        while i <= limit {
            if lower(buf[i]) == first {
                var j = 1
                while j < m && lower(buf[i + j]) == ptr[j] { j += 1 }
                if j == m { return true }
            }
            i += 1
        }
        return false
    }

    /// ASCII case-insensitive string equality against a lowercased ASCII literal.
    @inline(__always)
    static func equalsLowerASCII(_ text: String, _ lowerLiteral: StaticString) -> Bool {
        let fast: Bool? = text.utf8.withContiguousStorageIfAvailable { buf in
            equalsLowerASCII(buf, start: 0, end: buf.count, lowerLiteral)
        }
        if let fast { return fast }
        return text.lowercased() == lowerLiteral.description
    }

    /// Lowercased ASCII string from `buf[start..<end]` (allocates at most once).
    @inline(__always)
    static func lowercasedASCII(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> String {
        let len = end - start
        if len <= 0 { return "" }
        var hasUpper = false
        for i in start..<end where (buf[i] &- 0x41) < 26 {
            hasUpper = true
            break
        }
        if !hasUpper {
            return String(decoding: UnsafeBufferPointer(rebasing: buf[start..<end]), as: UTF8.self)
        }
        return String(unsafeUninitializedCapacity: len) { out in
            for i in 0..<len { out[i] = lower(buf[start + i]) }
            return len
        }
    }

    /// Finds the first occurrence of `"://"` in `buf[start..<end]`, or `-1`.
    @inline(__always)
    static func indexOfSchemeSeparator(_ buf: UnsafeBufferPointer<UInt8>, start: Int = 0, end: Int? = nil) -> Int {
        let limit = (end ?? buf.count) - 2
        var i = start
        while i < limit {
            if buf[i] == 0x3A && buf[i + 1] == 0x2F && buf[i + 2] == 0x2F { return i }
            i += 1
        }
        return -1
    }

    /// Parses an unsigned decimal ASCII integer from `buf[start..<end]`, returning nil on empty/non-digit/overflow.
    @inline(__always)
    static func parseASCIIDecimalInt(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Int? {
        guard start < end else { return nil }
        var value = 0
        for i in start..<end {
            let b = buf[i]
            guard isDigit(b) else { return nil }
            let (mul, o1) = value.multipliedReportingOverflow(by: 10)
            let (add, o2) = mul.addingReportingOverflow(Int(b &- 0x30))
            if o1 || o2 { return nil }
            value = add
        }
        return value
    }

    /// Parses a possibly signed decimal ASCII integer from `buf[start..<end]`.
    @inline(__always)
    static func parseSignedASCIIDecimalInt(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Int? {
        guard start < end else { return nil }
        var i = start
        var negative = false
        if buf[i] == 0x2D {
            negative = true
            i += 1
        } else if buf[i] == 0x2B {
            i += 1
        }
        guard i < end else { return nil }
        var value = 0
        while i < end {
            let b = buf[i]
            guard isDigit(b) else { return nil }
            let digit = Int(b &- 0x30)
            let (mul, o1) = value.multipliedReportingOverflow(by: 10)
            let (next, o2) = negative
                ? mul.subtractingReportingOverflow(digit)
                : mul.addingReportingOverflow(digit)
            if o1 || o2 { return nil }
            value = next
            i += 1
        }
        return value
    }
}
