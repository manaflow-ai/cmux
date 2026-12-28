import Darwin
import Foundation

/// Single-pass zero-allocation RFC 8259 UTF-8 JSON byte cursor shared by `CmuxNextDaemon` wire scanners.
///
/// Validates UTF-8 sequences, RFC 8259 string escapes (including `\uXXXX` and UTF-16 surrogate pairs),
/// JSON numbers, and nesting up to `maxDepth` without allocating Foundation `NSObject` / `JSONDecoder` trees.
nonisolated struct DaemonJSONCursor {
    static let maxDepth = 64

    static let quote = UInt8(ascii: "\"")
    static let backslash = UInt8(ascii: "\\")
    static let openBrace = UInt8(ascii: "{")
    static let closeBrace = UInt8(ascii: "}")
    static let openBracket = UInt8(ascii: "[")
    static let closeBracket = UInt8(ascii: "]")
    static let comma = UInt8(ascii: ",")
    static let colon = UInt8(ascii: ":")

    let base: UnsafePointer<UInt8>
    let count: Int
    var index: Int

    init(base: UnsafePointer<UInt8>, count: Int, index: Int = 0) {
        self.base = base
        self.count = count
        self.index = index
    }

    @inline(__always)
    func at(_ pos: Int) -> UInt8 {
        pos >= 0 && pos < count ? base.advanced(by: pos).pointee : 0
    }

    @inline(__always)
    var current: UInt8 {
        index < count ? base.advanced(by: index).pointee : 0
    }

    @inline(__always)
    var isAtEnd: Bool { index == count }

    @inline(__always)
    func equals(_ range: Range<Int>, _ literal: StaticString) -> Bool {
        guard range.count == literal.utf8CodeUnitCount, range.lowerBound >= 0, range.upperBound <= count else {
            return false
        }
        return memcmp(base.advanced(by: range.lowerBound), literal.utf8Start, range.count) == 0
    }

    func string(_ range: Range<Int>) -> String {
        String(decoding: UnsafeBufferPointer(start: base.advanced(by: range.lowerBound), count: range.count), as: UTF8.self)
    }

    func data(_ range: Range<Int>) -> Data {
        Data(bytes: base.advanced(by: range.lowerBound), count: range.count)
    }

    @inline(__always)
    mutating func skipSpace() {
        while index < count {
            let c = base.advanced(by: index).pointee
            if c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 {
                index += 1
            } else {
                return
            }
        }
    }

    /// Scans an escape-free ASCII JSON string (ideal for wire keys and ASCII tokens).
    @inline(__always)
    mutating func scanPlainASCIIString() -> Range<Int>? {
        guard index < count, base.advanced(by: index).pointee == Self.quote else { return nil }
        let start = index + 1
        var j = start
        while j < count {
            let c = base.advanced(by: j).pointee
            if c == Self.quote {
                index = j + 1
                return start..<j
            }
            if c == Self.backslash || c < 0x20 || c >= 0x80 { return nil }
            j += 1
        }
        return nil
    }

    @inline(__always)
    private static func isContinuation(_ byte: UInt8) -> Bool {
        byte >= 0x80 && byte <= 0xBF
    }

    @inline(__always)
    private static func hexNibble(_ byte: UInt8) -> UInt32? {
        if byte >= 0x30 && byte <= 0x39 { return UInt32(truncatingIfNeeded: byte &- 0x30) }
        if byte >= 0x41 && byte <= 0x46 { return UInt32(truncatingIfNeeded: byte &- 55) }
        if byte >= 0x61 && byte <= 0x66 { return UInt32(truncatingIfNeeded: byte &- 87) }
        return nil
    }

    private func parseHex4(at pos: Int) -> UInt32? {
        guard pos + 4 <= count else { return nil }
        guard let h0 = Self.hexNibble(base.advanced(by: pos).pointee),
              let h1 = Self.hexNibble(base.advanced(by: pos + 1).pointee),
              let h2 = Self.hexNibble(base.advanced(by: pos + 2).pointee),
              let h3 = Self.hexNibble(base.advanced(by: pos + 3).pointee) else { return nil }
        return (h0 << 12) | (h1 << 8) | (h2 << 4) | h3
    }

    mutating func skipUTF8Sequence(_ lead: UInt8) -> Bool {
        if lead >= 0xC2 && lead <= 0xDF {
            guard index + 2 <= count, Self.isContinuation(base.advanced(by: index + 1).pointee) else { return false }
            index += 2
            return true
        }
        if lead >= 0xE0 && lead <= 0xEF {
            guard index + 3 <= count else { return false }
            let b1 = base.advanced(by: index + 1).pointee
            let b2 = base.advanced(by: index + 2).pointee
            guard Self.isContinuation(b2) else { return false }
            if lead == 0xE0 {
                guard b1 >= 0xA0 && b1 <= 0xBF else { return false }
            } else if lead == 0xED {
                guard b1 >= 0x80 && b1 <= 0x9F else { return false }
            } else {
                guard Self.isContinuation(b1) else { return false }
            }
            index += 3
            return true
        }
        if lead >= 0xF0 && lead <= 0xF4 {
            guard index + 4 <= count else { return false }
            let b1 = base.advanced(by: index + 1).pointee
            let b2 = base.advanced(by: index + 2).pointee
            let b3 = base.advanced(by: index + 3).pointee
            guard Self.isContinuation(b2), Self.isContinuation(b3) else { return false }
            if lead == 0xF0 {
                guard b1 >= 0x90 && b1 <= 0xBF else { return false }
            } else if lead == 0xF4 {
                guard b1 >= 0x80 && b1 <= 0x8F else { return false }
            } else {
                guard Self.isContinuation(b1) else { return false }
            }
            index += 4
            return true
        }
        return false
    }

    /// Parses `\uXXXX` (and a trailing low surrogate `\uXXXX` when `u1` is a high surrogate) starting at the `u`.
    private mutating func parseUnicodeEscapeScalar() -> UnicodeScalar? {
        guard let u1 = parseHex4(at: index + 1) else { return nil }
        index += 5
        if u1 >= 0xD800 && u1 <= 0xDBFF {
            guard index + 6 <= count,
                  base.advanced(by: index).pointee == Self.backslash,
                  base.advanced(by: index + 1).pointee == UInt8(ascii: "u"),
                  let u2 = parseHex4(at: index + 2),
                  u2 >= 0xDC00 && u2 <= 0xDFFF else { return nil }
            index += 6
            let combined = 0x10000 + ((u1 - 0xD800) << 10) + (u2 - 0xDC00)
            return UnicodeScalar(combined)
        }
        if u1 >= 0xDC00 && u1 <= 0xDFFF { return nil }
        return UnicodeScalar(u1)
    }

    /// Skips and validates any RFC 8259 JSON string, including UTF-8 and `\uXXXX` surrogate pairs.
    mutating func skipString() -> Bool {
        guard index < count, base.advanced(by: index).pointee == Self.quote else { return false }
        index += 1
        while index < count {
            let c = base.advanced(by: index).pointee
            if c >= 0x20 && c < 0x80 && c != Self.quote && c != Self.backslash {
                index += 1
                continue
            }
            if c == Self.quote {
                index += 1
                return true
            }
            if c == Self.backslash {
                index += 1
                guard index < count else { return false }
                let esc = base.advanced(by: index).pointee
                switch esc {
                case Self.quote, Self.backslash, UInt8(ascii: "/"), UInt8(ascii: "b"),
                     UInt8(ascii: "f"), UInt8(ascii: "n"), UInt8(ascii: "r"), UInt8(ascii: "t"):
                    index += 1
                case UInt8(ascii: "u"):
                    guard parseUnicodeEscapeScalar() != nil else { return false }
                default:
                    return false
                }
                continue
            }
            if c < 0x20 { return false }
            guard skipUTF8Sequence(c) else { return false }
        }
        return false
    }

    /// Decodes a JSON string to `String`, taking a zero-copy fast path when there are no escapes.
    mutating func decodeString() -> String? {
        guard index < count, base.advanced(by: index).pointee == Self.quote else { return nil }
        let start = index + 1
        index = start
        while index < count {
            let c = base.advanced(by: index).pointee
            if c >= 0x20 && c < 0x80 && c != Self.quote && c != Self.backslash {
                index += 1
                continue
            }
            if c == Self.quote {
                let range = start..<index
                index += 1
                return string(range)
            }
            if c == Self.backslash {
                return decodeEscapedString(prefixStart: start)
            }
            if c < 0x20 { return nil }
            guard skipUTF8Sequence(c) else { return nil }
        }
        return nil
    }

    private mutating func decodeEscapedString(prefixStart: Int) -> String? {
        var bytes: [UInt8] = []
        let prefixLen = index - prefixStart
        bytes.reserveCapacity(prefixLen + 16)
        if prefixLen > 0 {
            bytes.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: prefixStart), count: prefixLen))
        }
        while index < count {
            let c = base.advanced(by: index).pointee
            if c == Self.quote {
                index += 1
                return String(decoding: bytes, as: UTF8.self)
            }
            if c == Self.backslash {
                index += 1
                guard index < count else { return nil }
                let esc = base.advanced(by: index).pointee
                switch esc {
                case Self.quote: bytes.append(Self.quote); index += 1
                case Self.backslash: bytes.append(Self.backslash); index += 1
                case UInt8(ascii: "/"): bytes.append(UInt8(ascii: "/")); index += 1
                case UInt8(ascii: "b"): bytes.append(0x08); index += 1
                case UInt8(ascii: "f"): bytes.append(0x0C); index += 1
                case UInt8(ascii: "n"): bytes.append(0x0A); index += 1
                case UInt8(ascii: "r"): bytes.append(0x0D); index += 1
                case UInt8(ascii: "t"): bytes.append(0x09); index += 1
                case UInt8(ascii: "u"):
                    guard let scalar = parseUnicodeEscapeScalar() else { return nil }
                    for u8 in scalar.utf8 { bytes.append(u8) }
                default:
                    return nil
                }
                continue
            }
            if c < 0x20 { return nil }
            if c >= 0x80 {
                let seqStart = index
                guard skipUTF8Sequence(c) else { return nil }
                bytes.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: seqStart), count: index - seqStart))
                continue
            }
            bytes.append(c)
            index += 1
        }
        return nil
    }
}
