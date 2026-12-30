import Foundation

extension ErrorNormalizerFastPath {
    // MARK: - Rule 5: URLs

    static func passURLs(in src: [UInt8], into dst: inout [UInt8]) -> Bool {
        let count = src.count
        dst.removeAll(keepingCapacity: true)
        var changed = false
        var copiedUpTo = 0
        var i = 0
        while i + 3 < count {
            if src[i] == 0x3A, src[i + 1] == 0x2F, src[i + 2] == 0x2F {
                var start = i
                while start > copiedUpTo, isLowerAlpha(src[start - 1]) { start -= 1 }
                if start < i {
                    var end = i + 3
                    while end < count, isURLChar(src[end]) { end += 1 }
                    if end > i + 3 {
                        if !changed { dst.reserveCapacity(count); changed = true }
                        if start > copiedUpTo { dst.append(contentsOf: src[copiedUpTo..<start]) }
                        dst.append(contentsOf: urlBytes)
                        copiedUpTo = end
                        i = end
                        continue
                    }
                }
                i += 3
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

    // MARK: - Rule 6: POSIX Paths

    static func passPaths(in src: [UInt8], into dst: inout [UInt8]) -> Bool {
        let count = src.count
        dst.removeAll(keepingCapacity: true)
        var changed = false
        var copiedUpTo = 0
        var i = 0
        while i < count {
            let rootLen = matchPathRoot(src, at: i)
            if rootLen > 0 {
                let slashIdx = i + rootLen
                if slashIdx + 1 < count, src[slashIdx] == 0x2F, isPathBody(src[slashIdx + 1]) {
                    var end = slashIdx + 2
                    while end < count, isPathBody(src[end]) { end += 1 }
                    if !changed { dst.reserveCapacity(count); changed = true }
                    if i > copiedUpTo { dst.append(contentsOf: src[copiedUpTo..<i]) }
                    dst.append(contentsOf: pathBytes)
                    copiedUpTo = end
                    i = end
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

    private static func matchPathRoot(_ src: [UInt8], at i: Int) -> Int {
        let b = src[i]
        if b == 0x7E { return 1 }
        guard b == 0x2F, i + 4 <= src.count else { return 0 }
        let rem = src.count - i - 1
        switch src[i + 1] {
        case 0x55: return rem >= 5 && eq(src, i + 1, "Users") ? 6 : 0
        case 0x70: return rem >= 7 && eq(src, i + 1, "private") ? 8 : 0
        case 0x74: return rem >= 3 && eq(src, i + 1, "tmp") ? 4 : 0
        case 0x76: return rem >= 3 && eq(src, i + 1, "var") ? 4 : 0
        case 0x41: return rem >= 12 && eq(src, i + 1, "Applications") ? 13 : 0
        case 0x4C: return rem >= 7 && eq(src, i + 1, "Library") ? 8 : 0
        case 0x6F: return rem >= 3 && eq(src, i + 1, "opt") ? 4 : 0
        case 0x53: return rem >= 6 && eq(src, i + 1, "System") ? 7 : 0
        case 0x56: return rem >= 7 && eq(src, i + 1, "Volumes") ? 8 : 0
        default: return 0
        }
    }

    // MARK: - Rules 7 & 8: Quoted Strings

    static func passQuoted(in src: [UInt8], quote: UInt8, replacement: [UInt8], into dst: inout [UInt8]) -> Bool {
        let count = src.count
        dst.removeAll(keepingCapacity: true)
        var changed = false
        var copiedUpTo = 0
        var i = 0
        while i < count {
            if src[i] == quote {
                let limit = min(count, i + 202)
                var j = i + 1
                var found = -1
                while j < limit {
                    let c = src[j]
                    if c == quote { found = j; break }
                    if c == 0x0A { break }
                    j += 1
                }
                if found >= 0 {
                    if !changed { dst.reserveCapacity(count); changed = true }
                    if i > copiedUpTo { dst.append(contentsOf: src[copiedUpTo..<i]) }
                    dst.append(contentsOf: replacement)
                    copiedUpTo = found + 1
                    i = found + 1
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

    // MARK: - Rule 9: Prefixed IDs

    static func passPrefixedIDs(in src: [UInt8], into dst: inout [UInt8]) -> Bool {
        let count = src.count
        dst.removeAll(keepingCapacity: true)
        var changed = false
        var copiedUpTo = 0
        var i = 0
        while i < count {
            if isAlpha(src[i]), (i == 0 || !isWord(src[i - 1])) {
                var p = i + 1
                while p < count, isAlpha(src[p]) { p += 1 }
                if p < count, src[p] == 0x5F {
                    let hexStart = p + 1
                    var q = hexStart
                    while q < count, isLowerHex(src[q]) { q += 1 }
                    if q - hexStart >= 6, (q == count || !isWord(src[q])) {
                        if !changed { dst.reserveCapacity(count); changed = true }
                        if i > copiedUpTo { dst.append(contentsOf: src[copiedUpTo..<i]) }
                        dst.append(contentsOf: idBytes)
                        copiedUpTo = q
                        i = q
                        continue
                    }
                }
                while p < count, isWord(src[p]) { p += 1 }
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

    // MARK: - Rule 10: Mixed Lowercase Hex + Digit IDs

    static func passMixedHexIDs(in src: [UInt8], into dst: inout [UInt8]) -> Bool {
        let count = src.count
        dst.removeAll(keepingCapacity: true)
        var changed = false
        var copiedUpTo = 0
        var i = 0
        while i < count {
            if isWord(src[i]) {
                let start = i
                var allLowerHex = true
                var hasDigit = false
                var hasLetter = false
                while i < count, isWord(src[i]) {
                    let c = src[i]
                    if isDigit(c) { hasDigit = true }
                    else if c >= 0x61 && c <= 0x66 { hasLetter = true }
                    else { allLowerHex = false }
                    i += 1
                }
                if allLowerHex && hasDigit && hasLetter {
                    if !changed { dst.reserveCapacity(count); changed = true }
                    if start > copiedUpTo { dst.append(contentsOf: src[copiedUpTo..<start]) }
                    dst.append(contentsOf: idBytes)
                    copiedUpTo = i
                }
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

    // MARK: - Rule 11: Numbers

    static func passNumbers(in src: [UInt8], into dst: inout [UInt8]) -> Bool {
        let count = src.count
        dst.removeAll(keepingCapacity: true)
        var changed = false
        var copiedUpTo = 0
        var i = 0
        while i < count {
            if isDigit(src[i]) {
                let start = i
                i += 1
                while i < count, isDigit(src[i]) { i += 1 }
                if i + 1 < count, src[i] == 0x2E, isDigit(src[i + 1]) {
                    i += 2
                    while i < count, isDigit(src[i]) { i += 1 }
                }
                if !changed { dst.reserveCapacity(count); changed = true }
                if start > copiedUpTo { dst.append(contentsOf: src[copiedUpTo..<start]) }
                dst.append(contentsOf: numBytes)
                copiedUpTo = i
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

    // MARK: - Rule 12: Collapse Whitespace + Trim + Truncate

    static func collapseTrimAndTruncate(_ src: [UInt8], maxBytes: Int) -> String {
        let count = src.count
        var out: [UInt8] = []
        out.reserveCapacity(min(count, max(0, maxBytes) + 3))
        var i = 0
        while i < count, isASCIISpace(src[i]) { i += 1 }
        var pendingSpace = false
        var truncated = false
        while i < count {
            let b = src[i]
            if isASCIISpace(b) {
                pendingSpace = true
                i += 1
                while i < count, isASCIISpace(src[i]) { i += 1 }
                continue
            }
            if pendingSpace {
                if out.count >= maxBytes { truncated = true; break }
                out.append(0x20)
                pendingSpace = false
            }
            if out.count >= maxBytes { truncated = true; break }
            out.append(b)
            i += 1
        }
        if truncated { out.append(contentsOf: ellipsisBytes) }
        return String(decoding: out, as: UTF8.self)
    }

    @inline(__always) private static func isURLChar(_ b: UInt8) -> Bool {
        !isASCIISpace(b) && b != 0x22 && b != 0x27 && b != 0x3C && b != 0x3E && b != 0x29
    }
    @inline(__always) private static func isPathBody(_ b: UInt8) -> Bool {
        if isASCIISpace(b) { return false }
        switch b {
        case 0x22, 0x27, 0x3A, 0x2C, 0x28, 0x29, 0x5B, 0x5D: return false
        default: return true
        }
    }
    @inline(__always) private static func eq(_ src: [UInt8], _ i: Int, _ lit: StaticString) -> Bool {
        lit.withUTF8Buffer { buf in
            for j in 0..<buf.count { if src[i + j] != buf[j] { return false } }
            return true
        }
    }
}
