import Darwin
import Foundation

extension DaemonJSONCursor {
    @inline(__always)
    mutating func consumeLiteral(_ literal: StaticString) -> Bool {
        let len = literal.utf8CodeUnitCount
        guard index + len <= count, memcmp(base.advanced(by: index), literal.utf8Start, len) == 0 else { return false }
        index += len
        return true
    }

    @inline(__always)
    mutating func consumeNull() -> Bool { consumeLiteral("null") }

    mutating func scanBool() -> Bool? {
        if current == UInt8(ascii: "t") { return consumeLiteral("true") ? true : nil }
        if current == UInt8(ascii: "f") { return consumeLiteral("false") ? false : nil }
        return nil
    }

    /// Parses an exact JSON unsigned integer (`0` or `[1-9][0-9]*`, no fraction/exponent).
    mutating func scanUInt64() -> UInt64? {
        guard index < count else { return nil }
        let first = base.advanced(by: index).pointee
        guard first >= 0x30 && first <= 0x39 else { return nil }
        var value: UInt64 = 0
        if first == 0x30 {
            index += 1
            if index < count {
                let next = base.advanced(by: index).pointee
                if (next >= 0x30 && next <= 0x39) || next == UInt8(ascii: ".")
                    || next == UInt8(ascii: "e") || next == UInt8(ascii: "E") { return nil }
            }
            return 0
        }
        while index < count {
            let c = base.advanced(by: index).pointee
            guard c >= 0x30 && c <= 0x39 else {
                if c == UInt8(ascii: ".") || c == UInt8(ascii: "e") || c == UInt8(ascii: "E") { return nil }
                break
            }
            let (m, o1) = value.multipliedReportingOverflow(by: 10)
            let (s, o2) = m.addingReportingOverflow(UInt64(truncatingIfNeeded: c &- 0x30))
            if o1 || o2 { return nil }
            value = s
            index += 1
        }
        return value
    }

    /// Parses an exact JSON signed `Int` (no fraction/exponent).
    mutating func scanInt() -> Int? {
        guard index < count else { return nil }
        var negative = false
        if base.advanced(by: index).pointee == UInt8(ascii: "-") {
            negative = true
            index += 1
        }
        guard let magnitude = scanUInt64() else { return nil }
        if !negative {
            guard magnitude <= UInt64(truncatingIfNeeded: Int.max) else { return nil }
            return Int(truncatingIfNeeded: magnitude)
        }
        if magnitude == 0 { return 0 }
        let minMagnitude = UInt64(truncatingIfNeeded: Int.max) &+ 1
        guard magnitude <= minMagnitude else { return nil }
        return magnitude == minMagnitude ? Int.min : -Int(truncatingIfNeeded: magnitude)
    }

    /// Parses a decimal `UInt64` inside a plain JSON string (`"12345"`).
    mutating func scanDecimalStringUInt64() -> UInt64? {
        guard let range = scanPlainASCIIString(), !range.isEmpty else { return nil }
        var value: UInt64 = 0
        var pos = range.lowerBound
        while pos < range.upperBound {
            let c = base.advanced(by: pos).pointee
            guard c >= 0x30 && c <= 0x39 else { return nil }
            let (m, o1) = value.multipliedReportingOverflow(by: 10)
            let (s, o2) = m.addingReportingOverflow(UInt64(truncatingIfNeeded: c &- 0x30))
            if o1 || o2 { return nil }
            value = s
            pos += 1
        }
        return value
    }

    mutating func skipNumber() -> Bool {
        let start = index
        if current == UInt8(ascii: "-") { index += 1 }
        let digitsStart = index
        if current == 0x30 {
            index += 1
            let next = current
            if next >= 0x30 && next <= 0x39 { return false }
        } else {
            while index < count {
                let c = base.advanced(by: index).pointee
                guard c >= 0x30 && c <= 0x39 else { break }
                index += 1
            }
        }
        guard index > digitsStart else { return false }
        if current == UInt8(ascii: ".") {
            index += 1
            let fracStart = index
            while index < count {
                let c = base.advanced(by: index).pointee
                guard c >= 0x30 && c <= 0x39 else { break }
                index += 1
            }
            guard index > fracStart else { return false }
        }
        let exp = current
        if exp == UInt8(ascii: "e") || exp == UInt8(ascii: "E") {
            index += 1
            let sign = current
            if sign == UInt8(ascii: "+") || sign == UInt8(ascii: "-") { index += 1 }
            let expStart = index
            while index < count {
                let c = base.advanced(by: index).pointee
                guard c >= 0x30 && c <= 0x39 else { break }
                index += 1
            }
            guard index > expStart else { return false }
        }
        return index > start
    }

    mutating func skipValue(depth: Int) -> Bool {
        guard depth <= Self.maxDepth else { return false }
        skipSpace()
        let c = current
        if c == Self.quote { return skipString() }
        if c == Self.openBrace { return skipObject(depth: depth) }
        if c == Self.openBracket { return skipArray(depth: depth) }
        if c == UInt8(ascii: "t") { return consumeLiteral("true") }
        if c == UInt8(ascii: "f") { return consumeLiteral("false") }
        if c == UInt8(ascii: "n") { return consumeLiteral("null") }
        return skipNumber()
    }

    mutating func skipObject(depth: Int) -> Bool {
        guard depth <= Self.maxDepth, current == Self.openBrace else { return false }
        index += 1
        skipSpace()
        if current == Self.closeBrace {
            index += 1
            return true
        }
        while index < count {
            skipSpace()
            guard skipString() else { return false }
            skipSpace()
            guard current == Self.colon else { return false }
            index += 1
            guard skipValue(depth: depth + 1) else { return false }
            skipSpace()
            let sep = current
            if sep == Self.comma { index += 1; continue }
            if sep == Self.closeBrace { index += 1; return true }
            return false
        }
        return false
    }

    mutating func skipArray(depth: Int) -> Bool {
        guard depth <= Self.maxDepth, current == Self.openBracket else { return false }
        index += 1
        skipSpace()
        if current == Self.closeBracket {
            index += 1
            return true
        }
        while index < count {
            guard skipValue(depth: depth + 1) else { return false }
            skipSpace()
            let sep = current
            if sep == Self.comma { index += 1; continue }
            if sep == Self.closeBracket { index += 1; return true }
            return false
        }
        return false
    }

    /// Scans a validated JSON object `{...}` or array `[...]` and returns its exact byte range.
    mutating func scanContainerRange(depth: Int) -> Range<Int>? {
        skipSpace()
        let c = current
        guard c == Self.openBrace || c == Self.openBracket else { return nil }
        let start = index
        guard skipValue(depth: depth) else { return nil }
        return start..<index
    }
}
