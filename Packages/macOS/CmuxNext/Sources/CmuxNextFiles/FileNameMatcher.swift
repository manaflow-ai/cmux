import Foundation

/// The Files filter field's test: does a name contain the typed text,
/// ignoring case and accents?
///
/// ASCII text against ASCII names compares bytes with no allocation, so
/// filtering 100 000 names per keystroke stays within a frame; anything else
/// folds through Foundation.
public struct FileNameMatcher: Sendable {
    private let folded: String
    private let asciiNeedle: [UInt8]?
    private let firstLower: UInt8
    private let firstMask: UInt8
    private let lastLower: UInt8
    private let lastMask: UInt8

    /// A matcher for `text`. Empty text matches every name.
    public init(_ text: String) {
        let scanner = FilePathFastScanner()
        let asciiBytes: [UInt8]? = text.utf8.withContiguousStorageIfAvailable { bytes -> [UInt8]? in
            guard scanner.isASCII(bytes) else { return nil }
            let count = bytes.count
            if count == 0 { return [] }
            guard let base = bytes.baseAddress else { return [] }
            return [UInt8](unsafeUninitializedCapacity: count) { dst, initializedCount in
                for i in 0..<count {
                    let b = base[i]
                    dst[i] = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                }
                initializedCount = count
            }
        } ?? nil
        if let asciiBytes {
            asciiNeedle = asciiBytes
            folded = String(decoding: asciiBytes, as: UTF8.self)
            if let first = asciiBytes.first, let last = asciiBytes.last {
                firstLower = first
                firstMask = (first >= 0x61 && first <= 0x7A) ? 0x20 : 0x00
                lastLower = last
                lastMask = (last >= 0x61 && last <= 0x7A) ? 0x20 : 0x00
            } else {
                firstLower = 0
                firstMask = 0
                lastLower = 0
                lastMask = 0
            }
        } else {
            asciiNeedle = nil
            folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            firstLower = 0
            firstMask = 0
            lastLower = 0
            lastMask = 0
        }
    }

    /// Whether `name` contains the text.
    public func matches(_ name: String) -> Bool {
        if folded.isEmpty { return true }
        if let needle = asciiNeedle,
           let result = name.utf8.withContiguousStorageIfAvailable({ containsASCII($0, needle) }) ?? nil {
            return result
        }
        return name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).contains(folded)
    }

    /// Word-wide ASCII check + branchless first/last byte skipping substring search; returns `nil`
    /// when `hay` contains non-ASCII bytes so the caller falls back to Foundation folding.
    private func containsASCII(_ hay: UnsafeBufferPointer<UInt8>, _ needle: [UInt8]) -> Bool? {
        let scanner = FilePathFastScanner()
        guard scanner.isASCII(hay) else { return nil }
        let n = needle.count
        let h = hay.count
        guard n <= h, let hayBase = hay.baseAddress else { return false }
        let fLower = firstLower
        let fMask = firstMask
        if n == 1 {
            for i in 0..<h where (hayBase[i] | fMask) == fLower {
                return true
            }
            return false
        }
        let lLower = lastLower
        let lMask = lastMask
        let limit = h &- n
        let lastOffset = n &- 1
        return needle.withUnsafeBufferPointer { pin -> Bool in
            guard let pinBase = pin.baseAddress else { return false }
            var start = 0
            while start <= limit {
                if (hayBase[start] | fMask) == fLower && (hayBase[start &+ lastOffset] | lMask) == lLower {
                    var offset = 1
                    var matched = true
                    while offset < lastOffset {
                        let b = hayBase[start &+ offset]
                        let lowered = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                        if lowered != pinBase[offset] {
                            matched = false
                            break
                        }
                        offset &+= 1
                    }
                    if matched { return true }
                }
                start &+= 1
            }
            return false
        }
    }
}
