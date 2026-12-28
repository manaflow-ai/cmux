import Foundation

nonisolated extension UpdatedCardText {
    private static let nightlyVersionRegex = try? NSRegularExpression(pattern: #"^[^-]+-nightly\.\d+$"#)
    private static let nightlySuffixRegex = try? NSRegularExpression(pattern: #"-nightly\.(\d+)$"#)
    private static let nightlyTagBytes: [UInt8] = Array("-nightly.".utf8)

    /// Matches `^[^-]+-nightly\.\d+$` without ICU regex overhead on ASCII versions.
    static func isNightlyVersion(_ version: String) -> Bool {
        if let fast = version.utf8.withContiguousStorageIfAvailable({ Self.isNightlyVersionASCII($0) }) {
            if let fast { return fast }
        } else {
            let bytes = Array(version.utf8)
            if let fast = bytes.withUnsafeBufferPointer({ Self.isNightlyVersionASCII($0) }) { return fast }
        }
        return Self.nightlyVersionRegex?.firstMatch(
            in: version, range: NSRange(version.startIndex..., in: version)
        ) != nil
    }

    /// "1.0.0-nightly.3845050428001" reads "nightly 3845050"; any other version reads as itself.
    public static func cardVersion(_ version: String) -> String {
        if let fast = version.utf8.withContiguousStorageIfAvailable({ Self.cardVersionASCII($0, original: version) }) {
            if let fast { return fast }
        } else {
            let bytes = Array(version.utf8)
            if let fast = bytes.withUnsafeBufferPointer({ Self.cardVersionASCII($0, original: version) }) { return fast }
        }
        guard let match = Self.nightlySuffixRegex?.firstMatch(in: version, range: NSRange(version.startIndex..., in: version)),
              let range = Range(match.range, in: version) else { return version }
        let suffix = version[range].dropFirst("-nightly.".count)
        return "nightly \(suffix.prefix(7))"
    }

    private static func isNightlyVersionASCII(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool? {
        let n = bytes.count
        var dash = -1
        for i in 0..<n {
            let b = bytes[i]
            if b >= 0x80 || b == 0x0A { return nil }
            if dash < 0 && b == 0x2D { dash = i }
        }
        guard dash > 0 else { return false }
        let tagCount = nightlyTagBytes.count
        guard dash + tagCount < n else { return false }
        for k in 0..<tagCount where bytes[dash + k] != nightlyTagBytes[k] { return false }
        for k in (dash + tagCount)..<n {
            let b = bytes[k]
            if b < 0x30 || b > 0x39 { return false }
        }
        return true
    }

    private static func cardVersionASCII(_ bytes: UnsafeBufferPointer<UInt8>, original: String) -> String? {
        let n = bytes.count
        for i in 0..<n {
            let b = bytes[i]
            if b >= 0x80 || b == 0x0A { return nil }
        }
        var digitStart = n
        while digitStart > 0 && bytes[digitStart - 1] >= 0x30 && bytes[digitStart - 1] <= 0x39 {
            digitStart -= 1
        }
        let digitCount = n - digitStart
        let tagCount = nightlyTagBytes.count
        guard digitCount > 0, digitStart >= tagCount else { return original }
        let tagStart = digitStart - tagCount
        for k in 0..<tagCount where bytes[tagStart + k] != nightlyTagBytes[k] { return original }
        let take = min(7, digitCount)
        return String(unsafeUninitializedCapacity: 8 + take) { buf in
            let prefix = "nightly ".utf8
            var p = 0
            for ch in prefix { buf[p] = ch; p += 1 }
            for k in 0..<take { buf[p + k] = bytes[digitStart + k] }
            return 8 + take
        }
    }

    /// Orders release versions as the page's `compareVersions` does (store.ts): the dotted numbers first, then a
    /// prerelease before its release ("2.0.0-nightly.9" < "2.0.0"), its parts numerically when both are numbers.
    static func compare(_ a: String, _ b: String) -> Int {
        if a == b { return 0 }
        let fast: Int? = a.utf8.withContiguousStorageIfAvailable { ab in
            b.utf8.withContiguousStorageIfAvailable { bb in
                compareASCII(ab, bb)
            } ?? nil
        } ?? nil
        if let fast { return fast }
        return compareFallback(a, b)
    }

    private static func compareASCII(_ a: UnsafeBufferPointer<UInt8>, _ b: UnsafeBufferPointer<UInt8>) -> Int? {
        var aDash = a.count
        for i in 0..<a.count {
            let c = a[i]
            if c >= 0x80 { return nil }
            if aDash == a.count && c == 0x2D { aDash = i }
        }
        var bDash = b.count
        for i in 0..<b.count {
            let c = b[i]
            if c >= 0x80 { return nil }
            if bDash == b.count && c == 0x2D { bDash = i }
        }

        var ai = 0
        var bi = 0
        var aDone = false
        var bDone = false
        while !aDone || !bDone {
            let l: Int
            if aDone {
                l = 0
            } else {
                var end = ai
                while end < aDash && a[end] != 0x2E { end += 1 }
                guard let parsed = parseCoreInt(a, start: ai, end: end) else { return nil }
                l = parsed
                if end == aDash { aDone = true } else { ai = end + 1 }
            }
            let r: Int
            if bDone {
                r = 0
            } else {
                var end = bi
                while end < bDash && b[end] != 0x2E { end += 1 }
                guard let parsed = parseCoreInt(b, start: bi, end: end) else { return nil }
                r = parsed
                if end == bDash { bDone = true } else { bi = end + 1 }
            }
            if l != r { return l < r ? -1 : 1 }
        }

        let aHasPre = aDash < a.count
        let bHasPre = bDash < b.count
        if !aHasPre && !bHasPre { return 0 }
        if !aHasPre { return 1 }
        if !bHasPre { return -1 }

        var ap = aDash + 1
        var bp = bDash + 1
        var aPreDone = false
        var bPreDone = false
        while !aPreDone || !bPreDone {
            if aPreDone { return -1 }
            if bPreDone { return 1 }
            var aEnd = ap
            while aEnd < a.count && a[aEnd] != 0x2E { aEnd += 1 }
            var bEnd = bp
            while bEnd < b.count && b[bEnd] != 0x2E { bEnd += 1 }

            let aLen = aEnd - ap
            let bLen = bEnd - bp
            var equal = aLen == bLen
            if equal {
                for k in 0..<aLen where a[ap + k] != b[bp + k] { equal = false; break }
            }
            if !equal {
                let aNum = parseUnsignedPrerelease(a, start: ap, end: aEnd)
                let bNum = parseUnsignedPrerelease(b, start: bp, end: bEnd)
                switch (aNum, bNum) {
                case (.fallback, _), (_, .fallback):
                    return nil
                case let (.number(n), .number(m)):
                    return n < m ? -1 : 1
                default:
                    let common = min(aLen, bLen)
                    for k in 0..<common {
                        let ca = a[ap + k], cb = b[bp + k]
                        if ca != cb { return ca < cb ? -1 : 1 }
                    }
                    return aLen < bLen ? -1 : 1
                }
            }
            if aEnd == a.count { aPreDone = true } else { ap = aEnd + 1 }
            if bEnd == b.count { bPreDone = true } else { bp = bEnd + 1 }
        }
        return 0
    }

    private static func parseCoreInt(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Int? {
        let len = end - start
        if len == 0 { return 0 }
        var i = start
        var neg = false
        if bytes[i] == 0x2D { neg = true; i += 1 }
        else if bytes[i] == 0x2B { i += 1 }
        let digits = end - i
        if digits == 0 { return 0 }
        if digits > 18 { return nil }
        var val: Int = 0
        while i < end {
            let b = bytes[i]
            guard b >= 0x30 && b <= 0x39 else { return 0 }
            val = val &* 10 &+ Int(b - 0x30)
            i += 1
        }
        return neg ? -val : val
    }

    private enum PrereleaseNumeric {
        case number(Int64)
        case nonNumeric
        case fallback
    }

    private static func parseUnsignedPrerelease(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> PrereleaseNumeric {
        let len = end - start
        if len == 0 { return .nonNumeric }
        let first = bytes[start]
        if first < 0x30 || first > 0x39 {
            if first == 0x2B || first == 0x2D || first == 0x69 || first == 0x49 || first == 0x6E || first == 0x4E {
                return .fallback
            }
            return .nonNumeric
        }
        var val: Int64 = 0
        var sigDigits = 0
        var seenNonZero = false
        for i in start..<end {
            let b = bytes[i]
            if b < 0x30 || b > 0x39 {
                if b == 0x65 || b == 0x45 || b == 0x78 || b == 0x58 { return .fallback }
                return .nonNumeric
            }
            let d = Int64(b - 0x30)
            if d != 0 || seenNonZero {
                seenNonZero = true
                sigDigits += 1
                if sigDigits > 15 { return .fallback }
            }
            val = val &* 10 &+ d
        }
        return .number(val)
    }

    private static func compareFallback(_ a: String, _ b: String) -> Int {
        func split(_ v: String) -> (core: [Int], pre: String?) {
            let dash = v.firstIndex(of: "-")
            let core = v[..<(dash ?? v.endIndex)].split(separator: ".", omittingEmptySubsequences: false).map { Int($0) ?? 0 }
            return (core, dash.map { String(v[v.index(after: $0)...]) })
        }
        let x = split(a), y = split(b)
        for i in 0..<max(x.core.count, y.core.count) {
            let l = i < x.core.count ? x.core[i] : 0, r = i < y.core.count ? y.core[i] : 0
            if l != r { return l < r ? -1 : 1 }
        }
        guard x.pre != y.pre else { return 0 }
        guard let xp = x.pre else { return 1 }
        guard let yp = y.pre else { return -1 }
        let px = xp.split(separator: ".", omittingEmptySubsequences: false), py = yp.split(separator: ".", omittingEmptySubsequences: false)
        for i in 0..<max(px.count, py.count) {
            guard i < px.count else { return -1 }
            guard i < py.count else { return 1 }
            let (s, t) = (px[i], py[i])
            if s == t { continue }
            if let n = Double(s), let m = Double(t) { return n < m ? -1 : 1 }
            return s < t ? -1 : 1
        }
        return 0
    }
}
