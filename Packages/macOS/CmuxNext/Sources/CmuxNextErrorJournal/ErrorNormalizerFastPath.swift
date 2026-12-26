import Foundation

/// Zero-regex pure-ASCII fast path for `ErrorNormalizer.template(_:)`.
/// Mirrors the exact 12-rule `NSRegularExpression` pipeline + whitespace trim + UTF-8 prefix truncation.
struct ErrorNormalizerFastPath {
    static let timeBytes: [UInt8] = Array("<time>".utf8)
    static let uuidBytes: [UInt8] = Array("<uuid>".utf8)
    static let hexBytes: [UInt8] = Array("<hex>".utf8)
    static let urlBytes: [UInt8] = Array("<url>".utf8)
    static let pathBytes: [UInt8] = Array("<path>".utf8)
    static let dstrBytes: [UInt8] = Array("\"<str>\"".utf8)
    static let sstrBytes: [UInt8] = Array("'<str>'".utf8)
    static let idBytes: [UInt8] = Array("<id>".utf8)
    static let numBytes: [UInt8] = Array("<n>".utf8)
    static let ellipsisBytes: [UInt8] = [0xE2, 0x80, 0xA6]

    private struct FeatureFlags: OptionSet {
        let rawValue: UInt16
        static let hasEsc = FeatureFlags(rawValue: 1 << 0)
        static let hasDigit = FeatureFlags(rawValue: 1 << 1)
        static let hasDash = FeatureFlags(rawValue: 1 << 2)
        static let hasColon = FeatureFlags(rawValue: 1 << 3)
        static let hasSlash = FeatureFlags(rawValue: 1 << 4)
        static let hasDQuote = FeatureFlags(rawValue: 1 << 5)
        static let hasSQuote = FeatureFlags(rawValue: 1 << 6)
        static let hasUnderscore = FeatureFlags(rawValue: 1 << 7)
        static let hasLowerHex = FeatureFlags(rawValue: 1 << 8)
        static let hasWhitespaceFix = FeatureFlags(rawValue: 1 << 9)
    }

    static func templateASCII(_ message: String, bytes: UnsafeBufferPointer<UInt8>, maxBytes: Int) -> String {
        let count = bytes.count
        if count == 0 { return message }
        let flags = scanFeatures(bytes)

        let mayTransform = flags.contains(.hasEsc)
            || flags.contains(.hasDigit)
            || flags.contains(.hasDQuote)
            || flags.contains(.hasSQuote)
            || flags.contains(.hasSlash)
            || flags.contains(.hasUnderscore)
        if !mayTransform && !flags.contains(.hasWhitespaceFix) && count <= maxBytes {
            return message
        }

        var src = Array(bytes)
        var dst: [UInt8] = []

        if flags.contains(.hasEsc), passStripANSI(in: src, into: &dst) { swap(&src, &dst) }
        if flags.contains(.hasDigit) && flags.contains(.hasDash) && flags.contains(.hasColon),
           passTimestamps(in: src, into: &dst) { swap(&src, &dst) }
        if flags.contains(.hasDash) && src.count >= 36, passUUIDs(in: src, into: &dst) { swap(&src, &dst) }
        if flags.contains(.hasDigit), passHexLiterals(in: src, into: &dst) { swap(&src, &dst) }
        if flags.contains(.hasColon) && flags.contains(.hasSlash), passURLs(in: src, into: &dst) { swap(&src, &dst) }
        if flags.contains(.hasSlash), passPaths(in: src, into: &dst) { swap(&src, &dst) }
        if flags.contains(.hasDQuote), passQuoted(in: src, quote: 0x22, replacement: dstrBytes, into: &dst) { swap(&src, &dst) }
        if flags.contains(.hasSQuote), passQuoted(in: src, quote: 0x27, replacement: sstrBytes, into: &dst) { swap(&src, &dst) }
        if flags.contains(.hasUnderscore), passPrefixedIDs(in: src, into: &dst) { swap(&src, &dst) }
        if flags.contains(.hasDigit) && flags.contains(.hasLowerHex), passMixedHexIDs(in: src, into: &dst) { swap(&src, &dst) }
        if flags.contains(.hasDigit), passNumbers(in: src, into: &dst) { swap(&src, &dst) }

        return collapseTrimAndTruncate(src, maxBytes: maxBytes)
    }

    private static func scanFeatures(_ bytes: UnsafeBufferPointer<UInt8>) -> FeatureFlags {
        let count = bytes.count
        guard let base = bytes.baseAddress else { return [] }
        var flags: FeatureFlags = []
        var prevSpace = false
        if isASCIISpace(base[0]) || isASCIISpace(base[count - 1]) { flags.insert(.hasWhitespaceFix) }
        for i in 0..<count {
            let b = base[i]
            if b >= 0x30 && b <= 0x39 {
                flags.insert(.hasDigit); prevSpace = false
            } else if b >= 0x61 && b <= 0x66 {
                flags.insert(.hasLowerHex); prevSpace = false
            } else if b == 0x20 {
                if prevSpace { flags.insert(.hasWhitespaceFix) }
                prevSpace = true
            } else if b >= 0x09 && b <= 0x0D {
                flags.insert(.hasWhitespaceFix); prevSpace = true
            } else {
                prevSpace = false
                switch b {
                case 0x1B: flags.insert(.hasEsc)
                case 0x2D: flags.insert(.hasDash)
                case 0x3A: flags.insert(.hasColon)
                case 0x2F: flags.insert(.hasSlash)
                case 0x22: flags.insert(.hasDQuote)
                case 0x27: flags.insert(.hasSQuote)
                case 0x5F: flags.insert(.hasUnderscore)
                default: break
                }
            }
        }
        return flags
    }

    // MARK: - Rules 1..4 (ANSI, Timestamps, UUIDs, Hex)

    static func passStripANSI(in src: [UInt8], into dst: inout [UInt8]) -> Bool {
        let count = src.count
        dst.removeAll(keepingCapacity: true)
        var changed = false
        var copiedUpTo = 0
        var i = 0
        while i < count {
            if src[i] == 0x1B, i + 1 < count, src[i + 1] == 0x5B {
                var p = i + 2
                while p < count, (isDigit(src[p]) || src[p] == 0x3B) { p += 1 }
                if p < count, isAlpha(src[p]) {
                    if !changed { dst.reserveCapacity(count); changed = true }
                    if i > copiedUpTo { dst.append(contentsOf: src[copiedUpTo..<i]) }
                    copiedUpTo = p + 1
                    i = p + 1
                    continue
                }
            }
            i += 1
        }
        if changed {
            if copiedUpTo < count { dst.append(contentsOf: src[copiedUpTo..<count]) }
            return true
        }
        return false
    }

    static func passTimestamps(in src: [UInt8], into dst: inout [UInt8]) -> Bool {
        let count = src.count
        dst.removeAll(keepingCapacity: true)
        var changed = false
        var copiedUpTo = 0
        var i = 0
        while i + 19 <= count {
            if isDigit(src[i]), (i == 0 || !isWord(src[i - 1])),
               isDigit(src[i + 1]), isDigit(src[i + 2]), isDigit(src[i + 3]),
               src[i + 4] == 0x2D, isDigit(src[i + 5]), isDigit(src[i + 6]),
               src[i + 7] == 0x2D, isDigit(src[i + 8]), isDigit(src[i + 9]),
               (src[i + 10] == 0x54 || src[i + 10] == 0x20),
               isDigit(src[i + 11]), isDigit(src[i + 12]),
               src[i + 13] == 0x3A, isDigit(src[i + 14]), isDigit(src[i + 15]),
               src[i + 16] == 0x3A, isDigit(src[i + 17]), isDigit(src[i + 18]) {
                var p = i + 19
                if p + 1 < count, src[p] == 0x2E, isDigit(src[p + 1]) {
                    p += 2
                    while p < count, isDigit(src[p]) { p += 1 }
                }
                if p < count {
                    if src[p] == 0x5A {
                        p += 1
                    } else if (src[p] == 0x2B || src[p] == 0x2D), p + 4 < count,
                              isDigit(src[p + 1]), isDigit(src[p + 2]) {
                        if src[p + 3] == 0x3A, p + 5 < count, isDigit(src[p + 4]), isDigit(src[p + 5]) { p += 6 }
                        else if isDigit(src[p + 3]), isDigit(src[p + 4]) { p += 5 }
                    }
                }
                if !changed { dst.reserveCapacity(count); changed = true }
                if i > copiedUpTo { dst.append(contentsOf: src[copiedUpTo..<i]) }
                dst.append(contentsOf: timeBytes)
                copiedUpTo = p
                i = p
                continue
            }
            i += 1
        }
        if changed {
            if copiedUpTo < count { dst.append(contentsOf: src[copiedUpTo..<count]) }
            return true
        }
        return false
    }

    static func passUUIDs(in src: [UInt8], into dst: inout [UInt8]) -> Bool {
        let count = src.count
        dst.removeAll(keepingCapacity: true)
        var changed = false
        var copiedUpTo = 0
        var i = 0
        while i + 36 <= count {
            if src[i + 8] == 0x2D, src[i + 13] == 0x2D, src[i + 18] == 0x2D, src[i + 23] == 0x2D,
               (i == 0 || !isWord(src[i - 1])),
               (i + 36 == count || !isWord(src[i + 36])),
               isUUIDHex(src, at: i) {
                if !changed { dst.reserveCapacity(count); changed = true }
                if i > copiedUpTo { dst.append(contentsOf: src[copiedUpTo..<i]) }
                dst.append(contentsOf: uuidBytes)
                copiedUpTo = i + 36
                i += 36
                continue
            }
            i += 1
        }
        if changed {
            if copiedUpTo < count { dst.append(contentsOf: src[copiedUpTo..<count]) }
            return true
        }
        return false
    }

    private static func isUUIDHex(_ src: [UInt8], at i: Int) -> Bool {
        for offset in 0..<36 where offset != 8 && offset != 13 && offset != 18 && offset != 23 {
            if !isAnyHex(src[i + offset]) { return false }
        }
        return true
    }

    static func passHexLiterals(in src: [UInt8], into dst: inout [UInt8]) -> Bool {
        let count = src.count
        dst.removeAll(keepingCapacity: true)
        var changed = false
        var copiedUpTo = 0
        var i = 0
        while i + 2 < count {
            if src[i] == 0x30, (src[i + 1] == 0x78 || src[i + 1] == 0x58),
               (i == 0 || !isWord(src[i - 1])) {
                var p = i + 2
                while p < count, isAnyHex(src[p]) { p += 1 }
                if p > i + 2, (p == count || !isWord(src[p])) {
                    if !changed { dst.reserveCapacity(count); changed = true }
                    if i > copiedUpTo { dst.append(contentsOf: src[copiedUpTo..<i]) }
                    dst.append(contentsOf: hexBytes)
                    copiedUpTo = p
                    i = p
                    continue
                }
            }
            i += 1
        }
        if changed {
            if copiedUpTo < count { dst.append(contentsOf: src[copiedUpTo..<count]) }
            return true
        }
        return false
    }

    // MARK: - Byte Classifiers

    @inline(__always) static func isDigit(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }
    @inline(__always) static func isLowerAlpha(_ b: UInt8) -> Bool { b >= 0x61 && b <= 0x7A }
    @inline(__always) static func isAlpha(_ b: UInt8) -> Bool { (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) }
    @inline(__always) static func isWord(_ b: UInt8) -> Bool { isAlpha(b) || isDigit(b) || b == 0x5F }
    @inline(__always) static func isLowerHex(_ b: UInt8) -> Bool { isDigit(b) || (b >= 0x61 && b <= 0x66) }
    @inline(__always) static func isAnyHex(_ b: UInt8) -> Bool {
        isDigit(b) || (b >= 0x61 && b <= 0x66) || (b >= 0x41 && b <= 0x46)
    }
    @inline(__always) static func isASCIISpace(_ b: UInt8) -> Bool { b == 0x20 || (b >= 0x09 && b <= 0x0D) }
}
