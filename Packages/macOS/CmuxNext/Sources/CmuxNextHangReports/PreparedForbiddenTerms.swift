import Foundation

/// Pure value-type pre-lowercased UTF-8 personal term matcher (zero locks, zero reference types).
///
/// Computed lazily at most once per report scan (`PrivacyLeakScanner.findings(in:)`) or per
/// report/stack resolution batch (`HangReportBuilder`), preserving lazy evaluation at `init`
/// while avoiding per-string/per-frame `normalizedTerms` and `lowercased()` allocations.
nonisolated struct PreparedForbiddenTerms: Sendable {
    let asciiNeedles: [[UInt8]]
    let unicodeNeedles: [String]
    let minASCIILength: Int
    let firstByteLo: UInt64
    let firstByteHi: UInt64

    init(rawTerms: [String]) {
        let normalized = ImageClassifier.normalizedTerms(rawTerms)
        var ascii: [[UInt8]] = []
        var unicode: [String] = []
        var minLen = Int.max
        var lo: UInt64 = 0
        var hi: UInt64 = 0
        ascii.reserveCapacity(normalized.count)
        for term in normalized {
            if term.utf8.allSatisfy({ $0 < 0x80 }) {
                let bytes = Array(term.utf8)
                guard let first = bytes.first else { continue }
                ascii.append(bytes)
                if bytes.count < minLen { minLen = bytes.count }
                if first < 64 {
                    lo |= (UInt64(1) << UInt64(first))
                } else {
                    hi |= (UInt64(1) << UInt64(first - 64))
                }
            } else {
                unicode.append(term)
            }
        }
        self.asciiNeedles = ascii
        self.unicodeNeedles = unicode
        self.minASCIILength = minLen
        self.firstByteLo = lo
        self.firstByteHi = hi
    }

    /// Case-insensitive substring check against pure-ASCII UTF-8 bytes (zero heap allocations).
    func containsForbiddenTerm(asciiUTF8 bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        let count = bytes.count
        if asciiNeedles.isEmpty || count < minASCIILength { return false }
        guard let base = bytes.baseAddress else { return false }
        let lo = firstByteLo
        let hi = firstByteHi
        for index in 0...(count - minASCIILength) {
            var b = base[index]
            if b >= 0x41 && b <= 0x5A { b &+= 0x20 }
            let bit: Bool = b < 64 ? ((lo & (UInt64(1) << UInt64(b))) != 0) : ((hi & (UInt64(1) << UInt64(b &- 64))) != 0)
            guard bit else { continue }
            let remaining = count &- index
            for needle in asciiNeedles {
                let nCount = needle.count
                if nCount > remaining || needle[0] != b { continue }
                var matched = true
                var j = 1
                while j < nCount {
                    var hb = base[index &+ j]
                    if hb >= 0x41 && hb <= 0x5A { hb &+= 0x20 }
                    if hb != needle[j] { matched = false; break }
                    j &+= 1
                }
                if matched { return true }
            }
        }
        return false
    }
}

extension HangReportByteValidator {
    /// NUL-delimited ASCII vocabulary blob matching `ImageClassifier.isOwnWord(_:)`.
    private static let ownVocabularyBlob: [UInt8] = Array(
        "cmux next nightly\0ghosttykit\0chromium embedded framework\0metrickit\0watchdog\0stall\0hang\0release\0apple\0intel\0ultra\0other\0arm64\0x86_64".utf8
    )

    /// O(1)-allocation ASCII substring check against the report's fixed vocabulary.
    func isOwnWord(_ lowered: String) -> Bool {
        let count = lowered.utf8.count
        guard count > 0, count <= 27 else { return false }
        func check(_ buf: UnsafeBufferPointer<UInt8>) -> Bool {
            guard let ptr = buf.baseAddress else { return false }
            for i in 0..<buf.count {
                let b = ptr[i]
                if b == 0 || b >= 0x80 { return false }
            }
            return Self.ownVocabularyBlob.withUnsafeBufferPointer { blob in
                guard let blobBase = blob.baseAddress else { return false }
                return memmem(blobBase, blob.count, ptr, buf.count) != nil
            }
        }
        if let fast = lowered.utf8.withContiguousStorageIfAvailable(check) { return fast }
        var copy = lowered
        return copy.withUTF8(check)
    }

    func isOwnWordCaseInsensitive(ascii buf: UnsafeBufferPointer<UInt8>) -> Bool {
        let count = buf.count
        guard count > 0, count <= 27, let ptr = buf.baseAddress else { return false }
        var lowered = [UInt8](repeating: 0, count: count)
        for i in 0..<count {
            var b = ptr[i]
            if b == 0 { return false }
            if b >= 0x41 && b <= 0x5A { b &+= 0x20 }
            lowered[i] = b
        }
        return Self.ownVocabularyBlob.withUnsafeBufferPointer { blob in
            lowered.withUnsafeBufferPointer { needle in
                guard let blobBase = blob.baseAddress, let needleBase = needle.baseAddress else { return false }
                return memmem(blobBase, blob.count, needleBase, count) != nil
            }
        }
    }

    /// Zero-allocation case-insensitive check of an ASCII haystack directly against un-normalized
    /// `rawTerms` (used for single-frame `ImageClassifier.sendableName` and `PrivacyLeakScanner.kind`).
    func containsForbiddenTerm(asciiUTF8 haystack: UnsafeBufferPointer<UInt8>, rawTerms: [String]) -> Bool {
        let hCount = haystack.count
        guard hCount >= ImageClassifier.minimumTermLength, let hBase = haystack.baseAddress else { return false }
        for term in rawTerms {
            let nCount = term.utf8.count
            if nCount < ImageClassifier.minimumTermLength { continue }
            var sawNonASCII = false
            let matched: Bool = term.utf8.withContiguousStorageIfAvailable { nBuf -> Bool in
                guard let nBase = nBuf.baseAddress else { return false }
                for k in 0..<nCount where nBase[k] >= 0x80 { sawNonASCII = true; return false }
                if nCount > hCount { return false }
                var first = nBase[0]
                if first >= 0x41 && first <= 0x5A { first &+= 0x20 }
                let limit = hCount &- nCount
                var i = 0
                while i <= limit {
                    var hb = hBase[i]
                    if hb >= 0x41 && hb <= 0x5A { hb &+= 0x20 }
                    if hb == first {
                        var j = 1
                        while j < nCount {
                            var a = hBase[i &+ j]
                            if a >= 0x41 && a <= 0x5A { a &+= 0x20 }
                            var b = nBase[j]
                            if b >= 0x41 && b <= 0x5A { b &+= 0x20 }
                            if a != b { break }
                            j &+= 1
                        }
                        if j == nCount {
                            return !isOwnWordCaseInsensitive(ascii: nBuf)
                        }
                    }
                    i &+= 1
                }
                return false
            } ?? { sawNonASCII = true; return false }()
            if matched { return true }
            if sawNonASCII {
                let lowered = term.lowercased()
                if lowered.count >= ImageClassifier.minimumTermLength && !isOwnWord(lowered) {
                    let hay = String(decoding: haystack, as: UTF8.self).lowercased()
                    if hay.contains(lowered) { return true }
                }
            }
        }
        return false
    }
}
