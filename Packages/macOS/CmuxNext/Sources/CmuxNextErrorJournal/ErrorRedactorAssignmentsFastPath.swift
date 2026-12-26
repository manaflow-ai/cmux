import Foundation

/// Pure-ASCII UTF-8 scanners for `ErrorRedactor` assignment and query-parameter passes.
struct ErrorRedactorAssignmentsFastPath {
    enum QueryKeyMatch {
        case sensitive
        case safe
        case needsFallback
    }

    private static let redactedBytes: [UInt8] = Array("<redacted>".utf8)

    /// Pass 7: replaces values of sensitive key[:=]value assignments directly on ASCII bytes.
    static func redactAssignments(in src: [UInt8], into dst: inout [UInt8]) -> Bool {
        let count = src.count
        dst.removeAll(keepingCapacity: true)
        var changed = false
        var copiedUpTo = 0
        var coveredUntil = 0
        var i = 0

        while i < count {
            if i < coveredUntil { i = coveredUntil; continue }
            if isAnchorKeyStart(src[i]), (i == 0 || !isASCIIWord(src[i - 1])) {
                var keyEnd = i + 1
                while keyEnd < count, isAnchorKeyBody(src[keyEnd]) { keyEnd += 1 }
                var p = keyEnd
                var q = p
                while q < count, src[q] == 0x5C { q += 1 }
                if q < count, (src[q] == 0x22 || src[q] == 0x27) { p = q + 1 }
                while p < count, isASCIISpace(src[p]) { p += 1 }
                if p < count, (src[p] == 0x3A || src[p] == 0x3D) {
                    p += 1
                    while p < count, isASCIISpace(src[p]) { p += 1 }
                    let valueStart = p
                    if isSensitiveAssignmentKey(src, start: i, end: keyEnd) {
                        let valueEnd = assignmentValueEnd(src, from: valueStart)
                        if !changed { dst.reserveCapacity(count); changed = true }
                        if valueStart > copiedUpTo { dst.append(contentsOf: src[copiedUpTo..<valueStart]) }
                        dst.append(contentsOf: redactedBytes)
                        copiedUpTo = valueEnd
                        coveredUntil = valueEnd
                        i = valueEnd
                        continue
                    }
                    i = valueStart
                    continue
                }
                i = keyEnd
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

    /// Pass 8: replaces values of sensitive query-style `key=value` pairs directly on ASCII bytes.
    static func redactQueryAssignments(in src: [UInt8], into dst: inout [UInt8]) -> Bool? {
        let count = src.count
        dst.removeAll(keepingCapacity: true)
        var changed = false
        var copiedUpTo = 0
        var coveredUntil = 0
        var eq = 0

        while eq < count {
            if src[eq] != 0x3D { eq += 1; continue }
            let valueStart = eq + 1
            if valueStart < coveredUntil { eq += 1; continue }
            var kFloor = eq
            while kFloor > 0, isQueryKeyChar(src[kFloor - 1]) { kFloor -= 1 }
            if kFloor < eq {
                let valueEnd = queryValueEnd(src, from: valueStart)
                var hits = 0
                switch isSensitiveQueryKey(src, start: kFloor, end: eq) {
                case .sensitive: hits += 1
                case .needsFallback: return nil
                case .safe: break
                }
                if hits == 0 || valueEnd == valueStart {
                    var b = max(kFloor, 1)
                    while b < eq - 1 {
                        let c = src[b]
                        if c == 0x28 || c == 0x3A || c == 0x2C {
                            switch isSensitiveQueryKey(src, start: b + 1, end: eq) {
                            case .sensitive: hits += 1
                            case .needsFallback: return nil
                            case .safe: break
                            }
                            if hits > 0 && valueEnd > valueStart { break }
                        }
                        b += 1
                    }
                }
                if hits > 0 {
                    if !changed { dst.reserveCapacity(count); changed = true }
                    if valueStart > copiedUpTo { dst.append(contentsOf: src[copiedUpTo..<valueStart]) }
                    for _ in 0..<hits { dst.append(contentsOf: redactedBytes) }
                    copiedUpTo = valueEnd
                    coveredUntil = valueEnd
                    eq = valueEnd
                    continue
                }
            }
            eq += 1
        }
        if changed {
            if copiedUpTo < count { dst.append(contentsOf: src[copiedUpTo..<count]) }
            return true
        }
        return false
    }

    // MARK: - Key Classifiers

    static func isSensitiveAssignmentKey(_ buf: [UInt8], start: Int, end: Int) -> Bool {
        var hasKey = false
        var hasKeyShape = false
        var tokStart = -1
        var i = start

        @inline(__always)
        func checkToken(_ s: Int, _ e: Int) -> Bool {
            let len = e - s
            if len < 3 || len > 13 { return false }
            if matchesSensitiveAssignmentComponent(buf, s, len) { return true }
            if len == 3, equalsLowerASCII(buf, s, "key") { hasKey = true; return hasKeyShape }
            if matchesKeyShapeComponent(buf, s, len) { hasKeyShape = true; return hasKey }
            return false
        }

        while i < end {
            let b = buf[i]
            if !isASCIIAlnum(b) {
                if tokStart >= 0 { if checkToken(tokStart, i) { return true }; tokStart = -1 }
                i += 1
                continue
            }
            if isASCIIUpper(b), tokStart >= 0 {
                let prev = buf[i - 1]
                let split = isASCIILower(prev) || isASCIIDigit(prev)
                    || (isASCIIUpper(prev) && i + 1 < end && isASCIILower(buf[i + 1]))
                if split { if checkToken(tokStart, i) { return true }; tokStart = i }
            } else if tokStart < 0 {
                tokStart = i
            }
            i += 1
        }
        return tokStart >= 0 && checkToken(tokStart, end)
    }

    static func isSensitiveQueryKey(_ buf: [UInt8], start: Int, end: Int) -> QueryKeyMatch {
        var hasPercent = false
        for idx in start..<end where buf[idx] == 0x25 { hasPercent = true; break }
        if !hasPercent { return classifyASCIIQueryKey(buf, start: start, end: end) ? .sensitive : .safe }
        var decoded: [UInt8] = []
        decoded.reserveCapacity(end - start)
        var validPercent = true
        var i = start
        while i < end {
            let b = buf[i]
            if b == 0x2B { decoded.append(0x20); i += 1 }
            else if b == 0x25 {
                guard i + 2 < end, let hi = hexValue(buf[i + 1]), let lo = hexValue(buf[i + 2]) else {
                    validPercent = false; break
                }
                let byte = (hi << 4) | lo
                if byte >= 0x80 { return .needsFallback }
                decoded.append(byte)
                i += 3
            } else { decoded.append(b); i += 1 }
        }
        if validPercent { return classifyASCIIQueryKey(decoded, start: 0, end: decoded.count) ? .sensitive : .safe }
        return classifyASCIIQueryKey(buf, start: start, end: end) ? .sensitive : .safe
    }

    private static func classifyASCIIQueryKey(_ buf: [UInt8], start: Int, end: Int) -> Bool {
        var componentCount = 0
        var singleIsAPIKey = false
        var i = start
        while i < end {
            while i < end, !isASCIIAlnum(buf[i]) { i += 1 }
            let tokStart = i
            while i < end, isASCIIAlnum(buf[i]) { i += 1 }
            let len = i - tokStart
            if len == 0 { break }
            componentCount += 1
            if len >= 3, len <= 13 {
                if matchesSensitiveQueryComponent(buf, tokStart, len) { return true }
                if componentCount == 1, len == 6, equalsLowerASCII(buf, tokStart, "apikey") { singleIsAPIKey = true }
            }
        }
        return componentCount == 1 && singleIsAPIKey
    }

    // MARK: - Value Boundary Scanners

    static func assignmentValueEnd(_ buf: [UInt8], from start: Int) -> Int {
        let count = buf.count
        var quoteIndex = start
        while quoteIndex < count, buf[quoteIndex] == 0x5C { quoteIndex += 1 }
        guard quoteIndex < count else { return count }
        let quote = buf[quoteIndex]
        guard quote == 0x22 || quote == 0x27 else {
            var end = start
            while end < count, !isUnquotedBoundary(buf[end]) {
                if isHorizontalWhitespace(buf[end]), hasAssignmentAfterWhitespace(buf, from: end) { return end }
                end += 1
            }
            return end
        }
        let delimiterEscapeDepth = quoteIndex - start
        var index = quoteIndex + 1
        while index < count {
            let ch = buf[index]
            if ch == 0x0A || ch == 0x0D { return index }
            if ch == 0x5C {
                let runStart = index
                while index < count, buf[index] == 0x5C { index += 1 }
                if index < count, buf[index] == quote {
                    if index - runStart == delimiterEscapeDepth { return index + 1 }
                    index += 1
                }
                continue
            }
            if delimiterEscapeDepth == 0, ch == quote { return index + 1 }
            index += 1
        }
        return count
    }

    static func queryValueEnd(_ buf: [UInt8], from start: Int) -> Int {
        let count = buf.count
        var end = start
        while end < count, !isQueryValueBoundary(buf[end]) {
            if isHorizontalWhitespace(buf[end]), hasAssignmentAfterWhitespace(buf, from: end) { return end }
            end += 1
        }
        return end
    }

    private static func hasAssignmentAfterWhitespace(_ buf: [UInt8], from start: Int) -> Bool {
        let count = buf.count
        var index = start
        while index < count, isHorizontalWhitespace(buf[index]) { index += 1 }
        guard index < count, isAnchorKeyStart(buf[index]) else { return false }
        index += 1
        while index < count, isNextAssignmentKeyChar(buf[index]) { index += 1 }
        while index < count, isHorizontalWhitespace(buf[index]) { index += 1 }
        return index < count && (buf[index] == 0x3A || buf[index] == 0x3D)
    }

    // MARK: - Word & Byte Classifiers

    private static func matchesSensitiveAssignmentComponent(_ buf: [UInt8], _ s: Int, _ len: Int) -> Bool {
        switch len {
        case 3: return equalsLowerASCII(buf, s, "pwd")
        case 4: return equalsLowerASCII(buf, s, "auth")
        case 5: return equalsLowerASCII(buf, s, "token")
        case 6: return equalsLowerASCII(buf, s, "secret") || equalsLowerASCII(buf, s, "cookie") || equalsLowerASCII(buf, s, "passwd")
        case 8: return equalsLowerASCII(buf, s, "password")
        case 10: return equalsLowerASCII(buf, s, "credential")
        case 11: return equalsLowerASCII(buf, s, "credentials")
        case 13: return equalsLowerASCII(buf, s, "authorization")
        default: return false
        }
    }

    private static func matchesKeyShapeComponent(_ buf: [UInt8], _ s: Int, _ len: Int) -> Bool {
        switch len {
        case 3: return equalsLowerASCII(buf, s, "api")
        case 6: return equalsLowerASCII(buf, s, "access") || equalsLowerASCII(buf, s, "client")
        case 7: return equalsLowerASCII(buf, s, "private") || equalsLowerASCII(buf, s, "session")
        default: return false
        }
    }

    private static func matchesSensitiveQueryComponent(_ buf: [UInt8], _ s: Int, _ len: Int) -> Bool {
        switch len {
        case 3: return equalsLowerASCII(buf, s, "key") || equalsLowerASCII(buf, s, "sig") || equalsLowerASCII(buf, s, "pwd")
        case 4: return equalsLowerASCII(buf, s, "auth") || equalsLowerASCII(buf, s, "code")
        case 5: return equalsLowerASCII(buf, s, "token")
        case 6: return equalsLowerASCII(buf, s, "secret") || equalsLowerASCII(buf, s, "passwd")
        case 8: return equalsLowerASCII(buf, s, "password")
        case 9: return equalsLowerASCII(buf, s, "signature")
        case 10: return equalsLowerASCII(buf, s, "credential")
        case 11: return equalsLowerASCII(buf, s, "credentials")
        case 13: return equalsLowerASCII(buf, s, "authorization")
        default: return false
        }
    }

    @inline(__always) private static func equalsLowerASCII(_ buf: [UInt8], _ s: Int, _ lit: StaticString) -> Bool {
        lit.withUTF8Buffer { b in
            for j in 0..<b.count {
                let c = buf[s + j]
                if ((c >= 0x41 && c <= 0x5A) ? (c | 0x20) : c) != b[j] { return false }
            }
            return true
        }
    }

    @inline(__always) static func isASCIIWord(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) || b == 0x5F
    }
    @inline(__always) static func isASCIISpace(_ b: UInt8) -> Bool { b == 0x20 || (b >= 0x09 && b <= 0x0D) }
    @inline(__always) private static func isHorizontalWhitespace(_ b: UInt8) -> Bool { b == 0x09 || b == 0x0B || b == 0x0C || b == 0x20 }
    @inline(__always) private static func isASCIIUpper(_ b: UInt8) -> Bool { b >= 0x41 && b <= 0x5A }
    @inline(__always) private static func isASCIILower(_ b: UInt8) -> Bool { b >= 0x61 && b <= 0x7A }
    @inline(__always) private static func isASCIIDigit(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }
    @inline(__always) private static func isASCIIAlnum(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39)
    }
    @inline(__always) private static func isAnchorKeyStart(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || b == 0x5F || (b >= 0x61 && b <= 0x7A)
    }
    @inline(__always) private static func isAnchorKeyBody(_ b: UInt8) -> Bool { isASCIIWord(b) || b == 0x2D }
    @inline(__always) private static func isNextAssignmentKeyChar(_ b: UInt8) -> Bool {
        isASCIIWord(b) || b == 0x2D || b == 0x2E || b == 0x5B || b == 0x5D
    }
    @inline(__always) private static func isUnquotedBoundary(_ b: UInt8) -> Bool {
        b == 0x0A || b == 0x0D || b == 0x26 || b == 0x2C || b == 0x3B || b == 0x7D
    }
    @inline(__always) private static func isQueryValueBoundary(_ b: UInt8) -> Bool {
        b == 0x0A || b == 0x0D || b == 0x23 || b == 0x26 || b == 0x3B || b == 0x7D
    }
    @inline(__always) private static func isQueryKeyChar(_ b: UInt8) -> Bool {
        if b == 0x3D || b == 0x3F || b == 0x26 || b == 0x23 || b == 0x3B || b == 0x22 || b == 0x27 { return false }
        return !isASCIISpace(b)
    }
    @inline(__always) private static func hexValue(_ b: UInt8) -> UInt8? {
        if b >= 0x30 && b <= 0x39 { return b - 0x30 }
        if b >= 0x41 && b <= 0x46 { return b - 0x41 + 10 }
        if b >= 0x61 && b <= 0x66 { return b - 0x61 + 10 }
        return nil
    }
}
