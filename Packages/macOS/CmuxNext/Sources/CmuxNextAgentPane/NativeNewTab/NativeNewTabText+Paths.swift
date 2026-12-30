import Foundation

nonisolated extension NativeNewTabText {
    /// Exact equivalent of `text.lowercased() == needle.loweredString`.
    static func equalsFolded(_ needle: NativeNewTabNeedle, _ text: String) -> Bool {
        if needle.isSafeASCII {
            let fast: Bool?? = text.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
                guard isSafeASCIIBuffer(buf) else { return nil }
                let nLen = needle.charCount
                guard buf.count == nLen else { return false }
                guard nLen > 0, let hayBase = buf.baseAddress else { return true }
                return needle.asciiBytes.withUnsafeBufferPointer { nBuf in
                    guard let nBase = nBuf.baseAddress else { return true }
                    for i in 0..<nLen where asciiLower(hayBase[i]) != nBase[i] { return false }
                    return true
                }
            }
            if let fast, let value = fast { return value }
        }
        return text.lowercased() == needle.loweredString
    }

    /// Exact equivalent of `a.lowercased() == b.lowercased()` when `lowerASCII` is pre-lowercased safe ASCII.
    static func equalsFoldedASCII(_ text: String, lowerASCII: [UInt8]) -> Bool {
        let fast: Bool?? = text.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
            guard isSafeASCIIBuffer(buf) else { return nil }
            guard buf.count == lowerASCII.count else { return false }
            guard !lowerASCII.isEmpty, let hayBase = buf.baseAddress else { return true }
            return lowerASCII.withUnsafeBufferPointer { nBuf in
                guard let nBase = nBuf.baseAddress else { return true }
                for i in 0..<lowerASCII.count where asciiLower(hayBase[i]) != nBase[i] { return false }
                return true
            }
        }
        if let fast, let value = fast { return value }
        return text.lowercased() == String(decoding: lowerASCII, as: UTF8.self)
    }

    /// Exact equivalent of `text.lowercased().hasPrefix(lowerASCII)` for pre-lowercased safe-ASCII prefix.
    static func hasPrefixFoldedASCII(_ text: String, lowerASCII: [UInt8]) -> Bool {
        let fast: Bool?? = text.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
            guard isSafeASCIIBuffer(buf) else { return nil }
            guard buf.count >= lowerASCII.count else { return false }
            guard !lowerASCII.isEmpty, let hayBase = buf.baseAddress else { return true }
            return lowerASCII.withUnsafeBufferPointer { nBuf in
                guard let nBase = nBuf.baseAddress else { return true }
                for i in 0..<lowerASCII.count where asciiLower(hayBase[i]) != nBase[i] { return false }
                return true
            }
        }
        if let fast, let value = fast { return value }
        return text.lowercased().hasPrefix(String(decoding: lowerASCII, as: UTF8.self))
    }

    /// Exact equivalent of `folder.count > 1 && folder.hasSuffix("/") ? String(folder.dropLast()) : folder`.
    @inline(__always)
    static func stripSingleTrailingSlash(_ folder: String) -> String {
        let fast: String?? = folder.utf8.withContiguousStorageIfAvailable { buf -> String? in
            let count = buf.count
            guard count > 1, let base = buf.baseAddress else { return folder }
            if base[count - 1] != 0x2F { return folder }
            if !isSafeASCIIBuffer(buf) { return nil }
            return String(decoding: UnsafeBufferPointer(start: base, count: count - 1), as: UTF8.self)
        }
        if let fast, let value = fast { return value }
        return folder.count > 1 && folder.hasSuffix("/") ? String(folder.dropLast()) : folder
    }

    /// Byte range of `folder.split(separator: "/").last ?? folder` inside safe-ASCII UTF-8 bytes.
    @inline(__always)
    static func asciiBasenameRange(in base: UnsafePointer<UInt8>, count: Int) -> (start: Int, length: Int) {
        var end = count
        while end > 0 && base[end - 1] == 0x2F { end -= 1 }
        if end == 0 { return (0, count) }
        var start = end - 1
        while start > 0 && base[start - 1] != 0x2F { start -= 1 }
        return (start, end - start)
    }

    /// Scores `NativeNewTabSources.name(of: folder)` against `needle` without allocating the basename String.
    static func basenameScore(_ needle: NativeNewTabNeedle, inPath folder: String, minScore: Int = 1) -> Int {
        guard !needle.isEmpty else { return 0 }
        if needle.isSafeASCII {
            let fast: Int?? = folder.utf8.withContiguousStorageIfAvailable { buf -> Int? in
                guard isSafeASCIIBuffer(buf), let base = buf.baseAddress else { return nil }
                let r = asciiBasenameRange(in: base, count: buf.count)
                return needle.asciiBytes.withUnsafeBufferPointer { nBuf in
                    guard let nBase = nBuf.baseAddress else { return 0 }
                    return matchScoreRawASCII(nBase: nBase, nLen: needle.charCount, firstByte: needle.firstByte,
                                              firstIsLetter: needle.firstByteIsLetter, allowSub: needle.allowSubstring,
                                              hayBase: base + r.start, hayLen: r.length, minScore: minScore)
                }
            }
            if let fast, let value = fast { return value }
        }
        return matchScore(needle, in: NativeNewTabSources.name(of: folder), minScore: minScore)
    }

    /// Exact equivalent of `NativeNewTabSources.name(of: folder).lowercased() == needle.loweredString`.
    static func basenameEquals(_ needle: NativeNewTabNeedle, inPath folder: String) -> Bool {
        if needle.isSafeASCII {
            let fast: Bool?? = folder.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
                guard isSafeASCIIBuffer(buf), let base = buf.baseAddress else { return nil }
                let r = asciiBasenameRange(in: base, count: buf.count)
                let nLen = needle.charCount
                guard r.length == nLen else { return false }
                return needle.asciiBytes.withUnsafeBufferPointer { nBuf in
                    guard let nBase = nBuf.baseAddress else { return true }
                    for i in 0..<nLen where asciiLower(base[r.start + i]) != nBase[i] { return false }
                    return true
                }
            }
            if let fast, let value = fast { return value }
        }
        return NativeNewTabSources.name(of: folder).lowercased() == needle.loweredString
    }
}
