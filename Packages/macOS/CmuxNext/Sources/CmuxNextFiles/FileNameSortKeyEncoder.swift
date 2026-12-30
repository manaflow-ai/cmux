import Foundation

/// Constructable single-pass encoder and word-wide comparator for ``FileNameSortKey``.
///
/// Replaces the per-name `allSatisfy` pre-scan, per-digit-run heap `[UInt8]` buffer, and per-byte
/// `Array.append` loop with a 128-byte direct ASCII LUT writing into an exact-bounded uninitialized
/// buffer, plus an 8-byte big-endian `UInt64` prefix extractor and comparator.
internal nonisolated struct FileNameSortKeyEncoder: Sendable {
    /// Digit runs start with this byte, above every punctuation byte and below letters.
    static let digitMarker: UInt8 = 0x40

    /// Direct 128-byte ASCII LUT:
    /// - `0x30...0x39` -> `0` (digit sentinel)
    /// - `0x41...0x5A` -> lowercase ASCII letter (`byte + 0x20`)
    /// - `0x61...0x7A` -> `byte`
    /// - ICU root punctuation -> `0x02...0x22`
    /// - All other ASCII bytes (space, tab, control, NUL) -> `0x01`
    /// Note: `0x00` is never emitted in any encoded key, so zero-padding a key to 8 bytes
    /// preserves exact lexicographical ordering.
    private static let asciiRankTable: [UInt8] = {
        var table = [UInt8](repeating: 0x01, count: 128)
        let order = Array("_-,;:!?.'\"()[]{}@*/\\&#%`^+<=>|~$".utf8)
        for (index, byte) in order.enumerated() {
            table[Int(byte)] = UInt8(0x02 + index)
        }
        for byte in 0x30...0x39 { table[byte] = 0 }
        for byte in 0x41...0x5A { table[byte] = UInt8(byte + 0x20) }
        for byte in 0x61...0x7A { table[byte] = UInt8(byte) }
        return table
    }()

    init() {}

    /// Encodes `name` into its Finder-order sort key bytes.
    func encode(_ name: String) -> [UInt8] {
        if let encoded = name.utf8.withContiguousStorageIfAvailable({ encodeASCIIFast($0) }) ?? nil {
            return encoded
        }
        let folded = name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        return encodeFolded(folded)
    }

    /// Encodes a contiguous UTF-8 buffer if pure ASCII; returns `nil` on the first non-ASCII byte.
    func encodeASCIIFast(_ src: UnsafeBufferPointer<UInt8>) -> [UInt8]? {
        let count = src.count
        if count == 0 { return [] }
        let maxLen = count &+ 2 &* ((count &+ 1) >> 1)
        var nonASCII = false
        let result = [UInt8](unsafeUninitializedCapacity: maxLen) { dst, initializedCount in
            guard let dstBase = dst.baseAddress else {
                initializedCount = 0
                return
            }
            if let written = encodeUTF8(src, into: dstBase, asciiOnly: true) {
                initializedCount = written
            } else {
                nonASCII = true
                initializedCount = 0
            }
        }
        return nonASCII ? nil : result
    }

    /// Encodes an already-folded `String` (may contain non-ASCII UTF-8 bytes).
    func encodeFolded(_ folded: String) -> [UInt8] {
        if let result = folded.utf8.withContiguousStorageIfAvailable({ src -> [UInt8] in
            let count = src.count
            if count == 0 { return [] }
            let maxLen = count &+ 2 &* ((count &+ 1) >> 1)
            return [UInt8](unsafeUninitializedCapacity: maxLen) { dst, initializedCount in
                guard let dstBase = dst.baseAddress else {
                    initializedCount = 0
                    return
                }
                initializedCount = encodeUTF8(src, into: dstBase, asciiOnly: false) ?? 0
            }
        }) {
            return result
        }
        let copy = Array(folded.utf8)
        let count = copy.count
        if count == 0 { return [] }
        let maxLen = count &+ 2 &* ((count &+ 1) >> 1)
        return copy.withUnsafeBufferPointer { src in
            [UInt8](unsafeUninitializedCapacity: maxLen) { dst, initializedCount in
                guard let dstBase = dst.baseAddress else {
                    initializedCount = 0
                    return
                }
                initializedCount = encodeUTF8(src, into: dstBase, asciiOnly: false) ?? 0
            }
        }
    }

    /// Writes encoded key bytes directly into `dst` (caller must provide capacity `>= src.count + 2 * ((src.count + 1) / 2)`).
    /// Returns the number of bytes written, or `nil` when `asciiOnly` is true and a byte `>= 0x80` is encountered.
    func encodeUTF8(_ src: UnsafeBufferPointer<UInt8>, into dst: UnsafeMutablePointer<UInt8>, asciiOnly: Bool) -> Int? {
        let n = src.count
        guard n > 0, let srcBase = src.baseAddress else { return 0 }
        return Self.asciiRankTable.withUnsafeBufferPointer { table -> Int? in
            guard let tableBase = table.baseAddress else { return 0 }
            var i = 0
            var out = 0
            while i < n {
                let b = srcBase[i]
                if b < 0x80 {
                    let mapped = tableBase[Int(b)]
                    if mapped != 0 {
                        dst[out] = mapped
                        out &+= 1
                        i &+= 1
                    } else {
                        var runEnd = i &+ 1
                        while runEnd < n {
                            let db = srcBase[runEnd]
                            if db < 0x30 || db > 0x39 { break }
                            runEnd &+= 1
                        }
                        var sigStart = i
                        let lastDigit = runEnd &- 1
                        while sigStart < lastDigit && srcBase[sigStart] == 0x30 {
                            sigStart &+= 1
                        }
                        let sigLen = runEnd &- sigStart
                        dst[out] = Self.digitMarker
                        dst[out &+ 1] = UInt8(min(sigLen, 0xFF))
                        out &+= 2
                        if sigLen == 1 {
                            dst[out] = srcBase[sigStart]
                            out &+= 1
                        } else {
                            dst.advanced(by: out).initialize(from: srcBase.advanced(by: sigStart), count: sigLen)
                            out &+= sigLen
                        }
                        i = runEnd
                    }
                } else {
                    if asciiOnly { return nil }
                    dst[out] = b
                    out &+= 1
                    i &+= 1
                }
            }
            return out
        }
    }

    /// Extracts the first 8 bytes as a big-endian zero-padded `UInt64`.
    func prefixUInt64(_ bytes: UnsafeBufferPointer<UInt8>) -> UInt64 {
        let count = bytes.count
        guard count > 0, let base = bytes.baseAddress else { return 0 }
        if count >= 8 {
            return UnsafeRawPointer(base).loadUnaligned(as: UInt64.self).bigEndian
        }
        var prefix: UInt64 = 0
        var shift = 56
        for i in 0..<count {
            prefix |= UInt64(base[i]) << shift
            shift &-= 8
        }
        return prefix
    }

    /// Lexicographical byte comparison using 8-byte big-endian `UInt64` word loads.
    func compare(_ a: UnsafeBufferPointer<UInt8>, _ b: UnsafeBufferPointer<UInt8>) -> Int {
        let common = min(a.count, b.count)
        if common > 0, let pa = a.baseAddress, let pb = b.baseAddress {
            let rawA = UnsafeRawPointer(pa)
            let rawB = UnsafeRawPointer(pb)
            var offset = 0
            while offset &+ 8 <= common {
                let wa = rawA.loadUnaligned(fromByteOffset: offset, as: UInt64.self).bigEndian
                let wb = rawB.loadUnaligned(fromByteOffset: offset, as: UInt64.self).bigEndian
                if wa != wb { return wa < wb ? -1 : 1 }
                offset &+= 8
            }
            while offset < common {
                let ba = pa[offset]
                let bb = pb[offset]
                if ba != bb { return ba < bb ? -1 : 1 }
                offset &+= 1
            }
        }
        return a.count &- b.count
    }

    /// Encodes a `.kind` sort key into an 8-byte inline prefix plus optional overflow bytes.
    func encodeKindKey(for entry: FileEntry, scanner: FilePathFastScanner, overflow: inout [UInt8])
        -> (prefix: UInt64, offset: UInt32, length: UInt32) {
        if entry.kind.isFolderLike { return (0, 0, 0) }
        let fast = entry.name.utf8.withContiguousStorageIfAvailable { bytes -> (UInt64, UInt32, UInt32)? in
            guard let range = scanner.extensionRange(in: bytes) else {
                return (UInt64(1) << 56, 0, 0)
            }
            let extSlice = UnsafeBufferPointer(rebasing: bytes[range])
            let maxEncoded = 1 &+ extSlice.count &+ 2 &* ((extSlice.count &+ 1) >> 1)
            return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: maxEncoded) { buf in
                guard let base = buf.baseAddress else { return nil }
                base[0] = 1
                guard let written = encodeUTF8(extSlice, into: base.advanced(by: 1), asciiOnly: true) else {
                    return nil
                }
                let total = 1 &+ written
                let prefix = prefixUInt64(UnsafeBufferPointer(start: base, count: total))
                if total <= 8 { return (prefix, 0, 0) }
                let overflowOff = UInt32(overflow.count)
                let overflowLen = total &- 8
                overflow.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: 8), count: overflowLen))
                return (prefix, overflowOff, UInt32(overflowLen))
            }
        } ?? nil
        if let fast { return fast }
        let keyBytes = [UInt8(1)] + FileNameSortKey(entry.pathExtension).bytes
        return keyBytes.withUnsafeBufferPointer { buf in
            let prefix = prefixUInt64(buf)
            if buf.count <= 8 { return (prefix, 0, 0) }
            let overflowOff = UInt32(overflow.count)
            let overflowLen = buf.count &- 8
            overflow.append(contentsOf: UnsafeBufferPointer(rebasing: buf[8..<buf.count]))
            return (prefix, overflowOff, UInt32(overflowLen))
        }
    }
}
