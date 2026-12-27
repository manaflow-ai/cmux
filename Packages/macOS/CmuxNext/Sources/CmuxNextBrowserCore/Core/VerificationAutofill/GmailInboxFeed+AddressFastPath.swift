import Foundation

/// Zero-regex email address scanner and XML entity decoder shared by `GmailInboxFeedFastPath`.
nonisolated extension GmailInboxFeedFastPath {
    /// Zero-regex UTF-8 scanner matching `[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}`
    /// with identical greedy backtracking to `NSRegularExpression`.
    package static func address(in text: String) -> String? {
        if let result = text.utf8.withContiguousStorageIfAvailable({ scanEmailAddress($0) }) {
            return result
        }
        let bytes = Array(text.utf8)
        return bytes.withUnsafeBufferPointer { scanEmailAddress($0) }
    }

    private static func scanEmailAddress(_ buf: UnsafeBufferPointer<UInt8>) -> String? {
        let count = buf.count
        var i = 0
        while i < count {
            guard buf[i] == 0x40 else {
                i += 1
                continue
            }
            var localStart = i
            while localStart > 0 && isLocalByte(buf[localStart - 1]) {
                localStart -= 1
            }
            if localStart < i {
                let domainStart = i + 1
                var domainEnd = domainStart
                while domainEnd < count && isDomainByte(buf[domainEnd]) {
                    domainEnd += 1
                }
                if domainEnd - domainStart >= 4 {
                    var dot = domainEnd - 1
                    while dot > domainStart {
                        if buf[dot] == 0x2E {
                            var tldEnd = dot + 1
                            while tldEnd < domainEnd && isASCIILetter(buf[tldEnd]) {
                                tldEnd += 1
                            }
                            if tldEnd - (dot + 1) >= 2 {
                                let len = tldEnd - localStart
                                return String(unsafeUninitializedCapacity: len) { dst in
                                    for k in 0..<len {
                                        let b = buf[localStart + k]
                                        dst[k] = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                                    }
                                    return len
                                }
                            }
                        }
                        dot -= 1
                    }
                }
            }
            i += 1
        }
        return nil
    }

    static func decodeAndTrim(
        _ buf: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int,
        hasAmp: Bool,
        hasNonASCII: Bool,
        scratch: inout [UInt8]
    ) -> String? {
        var s = start
        var e = end
        if !hasAmp && !hasNonASCII {
            while s < e && isASCIIWhitespace(buf[s]) { s += 1 }
            while e > s && isASCIIWhitespace(buf[e - 1]) { e -= 1 }
            let len = e - s
            if len == 0 { return "" }
            return String(unsafeUninitializedCapacity: len) { dst in
                for k in 0..<len { dst[k] = buf[s + k] }
                return len
            }
        }
        scratch.removeAll(keepingCapacity: true)
        if scratch.capacity < (e - s) { scratch.reserveCapacity(e - s) }
        var decodedHasNonASCII = hasNonASCII
        var i = s
        while i < e {
            let b = buf[i]
            if b == 0x26 {
                var semi = i + 1
                while semi < e && semi - i <= 12 && buf[semi] != 0x3B { semi += 1 }
                guard semi < e && buf[semi] == 0x3B else { return nil }
                let entity = ByteRange(start: i + 1, end: semi)
                if rangeEquals(buf, entity, "amp") {
                    scratch.append(0x26)
                } else if rangeEquals(buf, entity, "lt") {
                    scratch.append(0x3C)
                } else if rangeEquals(buf, entity, "gt") {
                    scratch.append(0x3E)
                } else if rangeEquals(buf, entity, "quot") {
                    scratch.append(0x22)
                } else if rangeEquals(buf, entity, "apos") {
                    scratch.append(0x27)
                } else if entity.start < entity.end && buf[entity.start] == 0x23 {
                    guard let scalar = parseNumericEntity(buf, start: entity.start + 1, end: entity.end) else { return nil }
                    if scalar.value >= 0x80 { decodedHasNonASCII = true }
                    for u in scalar.utf8 { scratch.append(u) }
                } else {
                    return nil
                }
                i = semi + 1
            } else {
                scratch.append(b)
                i += 1
            }
        }
        if !decodedHasNonASCII {
            var ds = 0
            var de = scratch.count
            while ds < de && isASCIIWhitespace(scratch[ds]) { ds += 1 }
            while de > ds && isASCIIWhitespace(scratch[de - 1]) { de -= 1 }
            let len = de - ds
            if len == 0 { return "" }
            return String(unsafeUninitializedCapacity: len) { dst in
                for k in 0..<len { dst[k] = scratch[ds + k] }
                return len
            }
        }
        guard let str = String(bytes: scratch, encoding: .utf8) else { return nil }
        return str.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseNumericEntity(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Unicode.Scalar? {
        guard start < end else { return nil }
        var codePoint: UInt32 = 0
        if buf[start] == 0x78 || buf[start] == 0x58 {
            guard start + 1 < end else { return nil }
            for i in (start + 1)..<end {
                let b = buf[i]
                let digit: UInt32
                if b >= 0x30 && b <= 0x39 { digit = UInt32(b - 0x30) }
                else if b >= 0x41 && b <= 0x46 { digit = UInt32(b - 0x41 + 10) }
                else if b >= 0x61 && b <= 0x66 { digit = UInt32(b - 0x61 + 10) }
                else { return nil }
                codePoint = (codePoint &* 16) &+ digit
                if codePoint > 0x10FFFF { return nil }
            }
        } else {
            for i in start..<end {
                let b = buf[i]
                guard b >= 0x30 && b <= 0x39 else { return nil }
                codePoint = (codePoint &* 10) &+ UInt32(b - 0x30)
                if codePoint > 0x10FFFF { return nil }
            }
        }
        return Unicode.Scalar(codePoint)
    }

    @inline(__always)
    static func isLocalByte(_ b: UInt8) -> Bool {
        isASCIILetter(b) || isASCIIDigit(b) || b == 0x2E || b == 0x5F || b == 0x25 || b == 0x2B || b == 0x2D
    }

    @inline(__always)
    static func isDomainByte(_ b: UInt8) -> Bool {
        isASCIILetter(b) || isASCIIDigit(b) || b == 0x2E || b == 0x2D
    }
}
