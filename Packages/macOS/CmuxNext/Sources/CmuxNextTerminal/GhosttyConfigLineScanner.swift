import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Zero-Foundation-bridging UTF-8 helpers shared by Ghostty config text parsers
/// (`GhosttyKeyClaims`, `GhosttyConfigDiagnostics`, `GhosttyConfigFontFamily`,
/// `GhosttyConfigWorkingDirectory`, `GhosttyColorOverride+TurnOff`).
nonisolated enum GhosttyConfigLineScanner {
    @inline(__always)
    static func isASCIIWhitespaceTrim(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09
    }

    @inline(__always)
    static func isASCIILineTrim(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0D
    }

    @inline(__always)
    static func isASCIINewline(_ b: UInt8) -> Bool {
        b >= 0x0A && b <= 0x0D
    }

    /// True if `buf` contains no Unicode non-ASCII newline (U+0085, U+2028, U+2029).
    /// Almost every config file is ASCII or UTF-8 without NEL/LS/PS.
    @inline(__always)
    static func hasNonASCIINewline(_ buf: UnsafeBufferPointer<UInt8>) -> Bool {
        let count = buf.count
        var i = 0
        while i < count {
            let b = buf[i]
            if b == 0xC2, i + 1 < count, buf[i + 1] == 0x85 { return true }
            if b == 0xE2, i + 2 < count, buf[i + 1] == 0x80, (buf[i + 2] == 0xA8 || buf[i + 2] == 0xA9) { return true }
            i += 1
        }
        return false
    }

    /// Trims ASCII spaces/tabs in `[lo, hi)`. Returns `nil` if a non-ASCII byte sits on a boundary
    /// so callers fall back to Foundation `.whitespaces` for Unicode whitespace parity.
    @inline(__always)
    static func trimASCIIWhitespaces(_ buf: UnsafeBufferPointer<UInt8>, lo start: Int, hi end: Int) -> (Int, Int)? {
        var lo = start
        var hi = end
        while lo < hi, isASCIIWhitespaceTrim(buf[lo]) { lo += 1 }
        if lo == hi { return (lo, hi) }
        if buf[lo] >= 0x80 { return nil }
        while hi > lo, isASCIIWhitespaceTrim(buf[hi - 1]) { hi -= 1 }
        if buf[hi - 1] >= 0x80 { return nil }
        return (lo, hi)
    }

    /// Trims `" \t\r"` in `[lo, hi)` (exact match to `GhosttyColorOverride.lineTrimSet`, always pure ASCII).
    @inline(__always)
    static func trimLineSet(_ buf: UnsafeBufferPointer<UInt8>, lo start: Int, hi end: Int) -> (Int, Int) {
        var lo = start
        var hi = end
        while lo < hi, isASCIILineTrim(buf[lo]) { lo += 1 }
        while hi > lo, isASCIILineTrim(buf[hi - 1]) { hi -= 1 }
        return (lo, hi)
    }

    @inline(__always)
    static func equals(_ buf: UnsafeBufferPointer<UInt8>, lo: Int, hi: Int, _ literal: StaticString) -> Bool {
        let len = hi - lo
        guard len == literal.utf8CodeUnitCount, let base = buf.baseAddress else { return false }
        return memcmp(base + lo, literal.utf8Start, len) == 0
    }

    @inline(__always)
    static func findByte(_ buf: UnsafeBufferPointer<UInt8>, lo: Int, hi: Int, byte: UInt8) -> Int? {
        guard lo < hi, let base = buf.baseAddress, let hit = memchr(base + lo, Int32(byte), hi - lo) else { return nil }
        return base.distance(to: hit.assumingMemoryBound(to: UInt8.self))
    }

    @inline(__always)
    static func decode(_ buf: UnsafeBufferPointer<UInt8>, lo: Int, hi: Int) -> String {
        guard lo < hi else { return "" }
        return String(decoding: UnsafeBufferPointer(rebasing: buf[lo..<hi]), as: UTF8.self)
    }
}
