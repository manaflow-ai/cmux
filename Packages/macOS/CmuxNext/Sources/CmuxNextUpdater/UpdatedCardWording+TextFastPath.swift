import Foundation

/// Value-type UTF-8 text wrapper providing zero-regex trimming, normalization, and byte pre-filter
/// instance operations for `UpdatedCardWording`. Preserves exact ICU `NSRegularExpression` semantics
/// on ASCII inputs and falls back to `P.*` on non-ASCII edge cases.
nonisolated struct WordingText: Sendable {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    @inline(__always)
    func isASCIIWord(_ b: UInt8) -> Bool {
        (b >= 0x61 && b <= 0x7A) || (b >= 0x41 && b <= 0x5A) || (b >= 0x30 && b <= 0x39) || b == 0x5F
    }

    @inline(__always)
    func isASCIIAlpha(_ b: UInt8) -> Bool {
        (b >= 0x61 && b <= 0x7A) || (b >= 0x41 && b <= 0x5A)
    }

    @inline(__always)
    func isASCIIDigit(_ b: UInt8) -> Bool {
        b >= 0x30 && b <= 0x39
    }

    @inline(__always)
    func isASCIISpace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C
    }

    @inline(__always)
    func toLowerASCII(_ b: UInt8) -> UInt8 {
        (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b
    }

    @inline(__always)
    func withUTF8Bytes<R>(_ body: (UnsafeBufferPointer<UInt8>) -> R) -> R {
        if let res = text.utf8.withContiguousStorageIfAvailable(body) {
            return res
        }
        let arr = Array(text.utf8)
        return arr.withUnsafeBufferPointer(body)
    }

    @inline(__always)
    func sliceString(_ bytes: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int) -> String {
        guard start < end, let base = bytes.baseAddress else { return "" }
        return String(decoding: UnsafeBufferPointer(start: base.advanced(by: start), count: end - start), as: UTF8.self)
    }

    @inline(__always)
    func eqLower(_ bytes: UnsafeBufferPointer<UInt8>, _ offset: Int, _ literal: StaticString) -> Bool {
        let len = literal.utf8CodeUnitCount
        guard offset + len <= bytes.count else { return false }
        let lit = literal.utf8Start
        for i in 0..<len where toLowerASCII(bytes[offset + i]) != lit[i] { return false }
        return true
    }

    /// Trims leading and trailing whitespace/newlines without CharacterSet bridging on ASCII.
    func trimmed() -> String {
        let res: String? = withUTF8Bytes { bytes in
            let n = bytes.count
            if n == 0 { return "" }
            var s = 0
            while s < n {
                let b = bytes[s]
                if b >= 0x80 { return nil }
                if isASCIISpace(b) { s += 1 } else { break }
            }
            var e = n
            while e > s {
                let b = bytes[e - 1]
                if b >= 0x80 { return nil }
                if isASCIISpace(b) { e -= 1 } else { break }
            }
            if s == 0 && e == n { return text }
            return sliceString(bytes, s, e)
        }
        return res ?? text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Exact fast path for `P.trailingDots` (`[\s.]+$`).
    func strippingTrailingDots() -> String {
        let fast: String? = withUTF8Bytes { bytes in
            let n = bytes.count
            var e = n
            while e > 0 {
                let b = bytes[e - 1]
                if b >= 0x80 { return nil }
                if b == 0x2E || isASCIISpace(b) { e -= 1 } else { break }
            }
            if e == n { return text }
            return sliceString(bytes, 0, e)
        }
        return fast ?? P.trailingDots.replacingAll(in: text)
    }

    /// Exact fast path for `P.edgeDots` (`^[\s.]+|[\s.]+$`).
    func strippingEdgeDots() -> String {
        let fast: String? = withUTF8Bytes { bytes in
            let n = bytes.count
            var s = 0
            while s < n {
                let b = bytes[s]
                if b >= 0x80 { return nil }
                if b == 0x2E || isASCIISpace(b) { s += 1 } else { break }
            }
            var e = n
            while e > s {
                let b = bytes[e - 1]
                if b >= 0x80 { return nil }
                if b == 0x2E || isASCIISpace(b) { e -= 1 } else { break }
            }
            if s == 0 && e == n { return text }
            return sliceString(bytes, s, e)
        }
        return fast ?? P.edgeDots.replacingAll(in: text)
    }

    /// Exact fast path for `P.edgePunct` (`^[\s:;,—-]+|[\s:;,—-]+$`).
    func strippingEdgePunct() -> String {
        @inline(__always)
        func isASCIIEdgePunct(_ b: UInt8) -> Bool {
            b == 0x3A || b == 0x3B || b == 0x2C || b == 0x2D || isASCIISpace(b)
        }
        let fast: String? = withUTF8Bytes { bytes in
            let n = bytes.count
            var s = 0
            while s < n {
                let b = bytes[s]
                if isASCIIEdgePunct(b) {
                    s += 1
                } else if b == 0xE2 && s + 2 < n && bytes[s + 1] == 0x80 && bytes[s + 2] == 0x94 {
                    s += 3
                } else if b >= 0x80 {
                    return nil
                } else {
                    break
                }
            }
            var e = n
            while e > s {
                let b = bytes[e - 1]
                if isASCIIEdgePunct(b) {
                    e -= 1
                } else if b == 0x94 && e >= s + 3 && bytes[e - 3] == 0xE2 && bytes[e - 2] == 0x80 {
                    e -= 3
                } else if b >= 0x80 {
                    return nil
                } else {
                    break
                }
            }
            if s == 0 && e == n { return text }
            return sliceString(bytes, s, e)
        }
        return fast ?? P.edgePunct.replacingAll(in: text)
    }

    /// Exact fast path for `P.endStops` (`[.!…\s]+$`).
    func strippingEndStops() -> String {
        let fast: String? = withUTF8Bytes { bytes in
            let n = bytes.count
            var e = n
            while e > 0 {
                let b = bytes[e - 1]
                if b == 0x2E || b == 0x21 || isASCIISpace(b) {
                    e -= 1
                } else if b == 0xA6 && e >= 3 && bytes[e - 3] == 0xE2 && bytes[e - 2] == 0x80 {
                    e -= 3
                } else if b >= 0x80 {
                    return nil
                } else {
                    break
                }
            }
            if e == n { return text }
            return sliceString(bytes, 0, e)
        }
        return fast ?? P.endStops.replacingAll(in: text)
    }

    /// Exact fast path for `P.outerQuotes` (`^["'“‘«]+|["'”’»]+$`).
    func strippingOuterQuotes() -> String {
        let fast: String? = withUTF8Bytes { bytes in
            let n = bytes.count
            if n == 0 { return text }
            var s = 0
            while s < n {
                let b = bytes[s]
                if b == 0x22 || b == 0x27 { s += 1 }
                else if b >= 0x80 { return nil }
                else { break }
            }
            var e = n
            while e > s {
                let b = bytes[e - 1]
                if b == 0x22 || b == 0x27 { e -= 1 }
                else if b >= 0x80 { return nil }
                else { break }
            }
            if s == 0 && e == n { return text }
            return sliceString(bytes, s, e)
        }
        return fast ?? P.outerQuotes.replacingAll(in: text)
    }

    /// Exact fast path for `UpdatedCardWording.withoutWorkCodes(_:)`.
    func withoutWorkCodes() -> String {
        let mayHaveWorkCode: Bool = withUTF8Bytes { bytes in
            let n = bytes.count
            if n >= 2 && bytes[0] == 0x50 && bytes[1] >= 0x30 && bytes[1] <= 0x33 { return true }
            for i in 0..<n {
                let b = bytes[i]
                if b == 0x28 { return true }
                if b == 0x70 && i + 3 < n && bytes[i + 1] == 0x61 && bytes[i + 2] == 0x72 && bytes[i + 3] == 0x74 {
                    return true
                }
            }
            return false
        }
        let afterWorkCodes = mayHaveWorkCode ? P.workCodes.replacingAll(in: text, with: " ") : text
        let wrapped = WordingText(afterWorkCodes)
        let fast: String? = wrapped.withUTF8Bytes { bytes in
            let n = bytes.count
            if n == 0 { return "" }
            var needsRewrite = false
            var prevWasSpace = true
            for i in 0..<n {
                let b = bytes[i]
                if b >= 0x80 { return nil }
                if b == 0x20 {
                    if prevWasSpace { needsRewrite = true }
                    prevWasSpace = true
                } else if isASCIISpace(b) {
                    needsRewrite = true
                    prevWasSpace = true
                } else {
                    if prevWasSpace && i > 0 && (b == 0x2E || b == 0x2C || b == 0x3B || b == 0x3A || b == 0x21 || b == 0x3F) {
                        needsRewrite = true
                    }
                    prevWasSpace = false
                }
            }
            if prevWasSpace { needsRewrite = true }
            if !needsRewrite { return afterWorkCodes }

            var out: [UInt8] = []
            out.reserveCapacity(n)
            var inSpace = false
            for i in 0..<n {
                let b = bytes[i]
                if isASCIISpace(b) {
                    if !out.isEmpty { inSpace = true }
                } else {
                    if inSpace {
                        if !(b == 0x2E || b == 0x2C || b == 0x3B || b == 0x3A || b == 0x21 || b == 0x3F) {
                            out.append(0x20)
                        }
                        inSpace = false
                    }
                    out.append(b)
                }
            }
            return String(decoding: out, as: UTF8.self)
        }
        if let fast { return fast }
        let spaced = P.whitespaceRun.replacingAll(in: afterWorkCodes, with: " ")
        return WordingText(P.spaceBeforeStop.replacingAll(in: spaced, with: "$1")).trimmed()
    }

    @inline(__always)
    func strippingRefs() -> String {
        guard text.utf8.contains(0x28) else { return text }
        return P.refs.replacingAll(in: text)
    }

    @inline(__always)
    func strippingPrParen() -> String {
        let mayMatch: Bool = withUTF8Bytes { bytes in
            var hasParen = false
            var hasHash = false
            for i in 0..<bytes.count {
                let b = bytes[i]
                if b == 0x28 { hasParen = true }
                else if b == 0x23 { hasHash = true }
                if hasParen && hasHash { return true }
            }
            return false
        }
        return mayMatch ? P.prParen.replacingAll(in: text) : text
    }

    @inline(__always)
    func strippingQuoted() -> String {
        let hasQuote: Bool = withUTF8Bytes { bytes in
            for i in 0..<bytes.count {
                let b = bytes[i]
                if b == 0x22 { return true }
                if b == 0xE2 && i + 2 < bytes.count && bytes[i + 1] == 0x80 && bytes[i + 2] == 0x9C { return true }
            }
            return false
        }
        return hasQuote ? P.quoted.replacingAll(in: text) : text
    }

    func replacingUINames() -> (String, Bool) {
        let mayMatch: Bool = withUTF8Bytes { bytes in
            let n = bytes.count
            guard n >= 6 else { return false }
            for i in 0..<(n - 1) {
                let next = bytes[i + 1]
                switch bytes[i] {
                case 0x41: if next == 0x69 || next == 0x70 { return true }
                case 0x43: if next == 0x61 { return true }
                case 0x46: if next == 0x61 || next == 0x69 { return true }
                case 0x51: if next == 0x75 { return true }
                case 0x53: if next == 0x68 { return true }
                case 0x54: if next == 0x65 || next == 0x6F { return true }
                case 0x56: if next == 0x6F { return true }
                default: break
                }
            }
            return false
        }
        guard mayMatch else { return (text, false) }
        let replaced = P.uiNames.replacingAll(in: text, with: "Apple")
        return (replaced, replaced != text)
    }
}
