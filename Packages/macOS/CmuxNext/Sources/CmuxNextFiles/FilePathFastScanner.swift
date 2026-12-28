import Darwin
import Foundation

/// Constructable UTF-8 path/extension scanner and packed ASCII extension classifier matching
/// `NSString.pathExtension`, `NSString.lastPathComponent`, and `FileOpenKind` rules without
/// Objective-C bridging or intermediate `String` allocations.
internal nonisolated struct FilePathFastScanner: Sendable {
    init() {}

    /// Word-wide ASCII check over contiguous UTF-8 bytes.
    func isASCII(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        let count = bytes.count
        guard count > 0, let base = bytes.baseAddress else { return true }
        let raw = UnsafeRawPointer(base)
        var offset = 0
        while offset &+ 8 <= count {
            let word = raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
            if (word & 0x8080_8080_8080_8080) != 0 { return false }
            offset &+= 8
        }
        while offset < count {
            if base[offset] >= 0x80 { return false }
            offset &+= 1
        }
        return true
    }

    /// Word-wide ASCII check over a `String`.
    func isASCII(_ text: String) -> Bool {
        if let result = text.utf8.withContiguousStorageIfAvailable({ isASCII($0) }) {
            return result
        }
        return text.utf8.allSatisfy { $0 < 0x80 }
    }

    /// Byte range of `NSString.pathExtension` within `bytes`, or `nil` when empty.
    func extensionRange(in bytes: UnsafeBufferPointer<UInt8>) -> Range<Int>? {
        guard let base = bytes.baseAddress else { return nil }
        var end = bytes.count
        while end > 0 && base[end &- 1] == 0x2F { end &-= 1 }
        guard end > 0 else { return nil }
        var i = end &- 1
        while i >= 0 {
            let b = base[i]
            if b == 0x2F || b == 0x20 { return nil }
            if b == 0x2E {
                if i == end &- 1 { return nil }
                var j = i &- 1
                while j >= 0 && base[j] != 0x2F {
                    if base[j] != 0x2E { return (i &+ 1)..<end }
                    j &-= 1
                }
                return nil
            }
            i &-= 1
        }
        return nil
    }

    /// Exact equivalent of `(name as NSString).pathExtension` without `NSString` bridging.
    func pathExtension(of name: String) -> String {
        if let ext = name.utf8.withContiguousStorageIfAvailable({ bytes -> String in
            guard let range = extensionRange(in: bytes) else { return "" }
            return String(decoding: UnsafeBufferPointer(rebasing: bytes[range]), as: UTF8.self)
        }) {
            return ext
        }
        return (name as NSString).pathExtension
    }

    /// Exact equivalent of `(name as NSString).pathExtension.lowercased()`.
    func lowercasedPathExtension(of name: String) -> String {
        if let ext = name.utf8.withContiguousStorageIfAvailable({ bytes -> String in
            guard let range = extensionRange(in: bytes) else { return "" }
            return lowercasedString(bytes, range: range)
        }) {
            return ext
        }
        return (name as NSString).pathExtension.lowercased()
    }

    /// Exact equivalent of `(path as NSString).lastPathComponent` without `NSString` bridging.
    func lastPathComponent(of path: String) -> String {
        if let component = path.utf8.withContiguousStorageIfAvailable({ bytes -> String in
            let count = bytes.count
            guard count > 0, let base = bytes.baseAddress else { return "" }
            var end = count
            while end > 0 && base[end &- 1] == 0x2F { end &-= 1 }
            if end == 0 { return "/" }
            var start = end
            while start > 0 && base[start &- 1] != 0x2F { start &-= 1 }
            if start == 0 && end == count { return path }
            return String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<end]), as: UTF8.self)
        }) {
            return component
        }
        return (path as NSString).lastPathComponent
    }

    /// Splits a file name into `(stem, ext)` matching `NSString.deletingPathExtension` and
    /// `NSString.pathExtension`, using pure UTF-8 slicing when no slash is present.
    func splitStemAndExtension(of name: String) -> (stem: String, ext: String) {
        if let split = name.utf8.withContiguousStorageIfAvailable({ bytes -> (String, String)? in
            guard let base = bytes.baseAddress else { return (name, "") }
            if bytes.count > 0 && memchr(base, 0x2F, bytes.count) != nil { return nil }
            guard let range = extensionRange(in: bytes) else { return (name, "") }
            let dot = range.lowerBound &- 1
            let stem = String(decoding: UnsafeBufferPointer(rebasing: bytes[0..<dot]), as: UTF8.self)
            let ext = String(decoding: UnsafeBufferPointer(rebasing: bytes[range]), as: UTF8.self)
            return (stem, ext)
        }) ?? nil {
            return split
        }
        let ns = name as NSString
        let ext = ns.pathExtension
        return (ext.isEmpty ? name : ns.deletingPathExtension, ext)
    }

    /// Packs 1...8 ASCII alphanumeric bytes lowercased into a `UInt64`, or `nil` otherwise.
    func packASCIIExtension(_ bytes: UnsafeBufferPointer<UInt8>, range: Range<Int>) -> UInt64? {
        let len = range.count
        guard len >= 1 && len <= 8, let base = bytes.baseAddress else { return nil }
        var packed: UInt64 = 0
        let start = range.lowerBound
        for i in 0..<len {
            var b = base[start &+ i]
            if b >= 0x41 && b <= 0x5A { b |= 0x20 }
            guard (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) else { return nil }
            packed |= UInt64(b) << (i &* 8)
        }
        return packed
    }

    /// Classifies an ASCII file extension using the prebuilt open-addressed table (zero allocs).
    func classifyFileExtension(in bytes: UnsafeBufferPointer<UInt8>, range: Range<Int>) -> FileOpenKind? {
        guard let packed = packASCIIExtension(bytes, range: range) else { return nil }
        return Self.fileExtensionTable.lookup(packed)
    }

    /// Whether `bytes[range]` matches `FileOpenKind.packageExtensions` case-insensitively.
    func isPackageExtension(in bytes: UnsafeBufferPointer<UInt8>, range: Range<Int>) -> Bool {
        let len = range.count
        guard len >= 1 && len <= 16, let base = bytes.baseAddress else { return false }
        if len <= 8 {
            guard let packed = packASCIIExtension(bytes, range: range) else { return false }
            return Self.packageShortTable.contains(packed)
        }
        var lo: UInt64 = 0
        var hi: UInt64 = 0
        let start = range.lowerBound
        for i in 0..<8 {
            var b = base[start &+ i]
            if b >= 0x41 && b <= 0x5A { b |= 0x20 }
            guard (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) else { return false }
            lo |= UInt64(b) << (i &* 8)
        }
        for i in 8..<len {
            var b = base[start &+ i]
            if b >= 0x41 && b <= 0x5A { b |= 0x20 }
            guard (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) else { return false }
            hi |= UInt64(b) << ((i &- 8) &* 8)
        }
        for pair in Self.packageLongPairs where pair.lo == lo && pair.hi == hi {
            return true
        }
        return false
    }

    /// Checks ASCII case-insensitive prefix match; returns `nil` if `name` is non-ASCII or non-contiguous.
    func hasASCIIFoldedPrefix(_ name: String, lowercasedPrefix: UnsafeBufferPointer<UInt8>) -> Bool? {
        name.utf8.withContiguousStorageIfAvailable { bytes -> Bool? in
            guard isASCII(bytes) else { return nil }
            let n = lowercasedPrefix.count
            guard bytes.count >= n else { return false }
            guard n > 0, let hay = bytes.baseAddress, let pin = lowercasedPrefix.baseAddress else { return true }
            for i in 0..<n {
                let b = hay[i]
                let lowered = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                if lowered != pin[i] { return false }
            }
            return true
        } ?? nil
    }

    /// Lowercases `bytes[range]` into a `String`, using zero-Foundation fast path for pure ASCII.
    func lowercasedString(_ bytes: UnsafeBufferPointer<UInt8>, range: Range<Int>) -> String {
        let slice = UnsafeBufferPointer(rebasing: bytes[range])
        guard isASCII(slice), let base = slice.baseAddress else {
            return String(decoding: slice, as: UTF8.self).lowercased()
        }
        return String(unsafeUninitializedCapacity: slice.count) { out in
            for i in 0..<slice.count {
                let b = base[i]
                out[i] = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
            }
            return slice.count
        }
    }

    // MARK: - Open-addressed packed extension tables (built once from FileOpenKind sets)

    private struct ExtensionKindTable: Sendable {
        private struct Slot: Sendable {
            var key: UInt64
            var kind: FileOpenKind
        }

        private let mask: Int
        private let slots: [Slot]

        init(entries: [(String, FileOpenKind)]) {
            var capacity = 16
            while capacity < entries.count * 2 { capacity <<= 1 }
            var table = [Slot](repeating: Slot(key: 0, kind: .editor), count: capacity)
            let mask = capacity - 1
            for (ext, kind) in entries {
                guard let key = Self.packStatic(ext) else { continue }
                var idx = Self.hash(key) & mask
                while table[idx].key != 0 && table[idx].key != key {
                    idx = (idx &+ 1) & mask
                }
                table[idx] = Slot(key: key, kind: kind)
            }
            self.mask = mask
            self.slots = table
        }

        func lookup(_ key: UInt64) -> FileOpenKind? {
            var idx = Self.hash(key) & mask
            for _ in 0...mask {
                let slot = slots[idx]
                if slot.key == key { return slot.kind }
                if slot.key == 0 { return nil }
                idx = (idx &+ 1) & mask
            }
            return nil
        }

        private static func hash(_ key: UInt64) -> Int {
            Int(truncatingIfNeeded: (key &* 0x9E37_79B9_7F4A_7C15) >> 48)
        }

        private static func packStatic(_ ext: String) -> UInt64? {
            let scanner = FilePathFastScanner()
            return ext.utf8.withContiguousStorageIfAvailable { bytes in
                scanner.packASCIIExtension(bytes, range: 0..<bytes.count)
            } ?? nil
        }
    }

    private struct PackedKeySet: Sendable {
        private let mask: Int
        private let keys: [UInt64]

        init(_ items: [UInt64]) {
            var capacity = 16
            while capacity < items.count * 2 { capacity <<= 1 }
            var table = [UInt64](repeating: 0, count: capacity)
            let mask = capacity - 1
            for key in items {
                var idx = Int(truncatingIfNeeded: (key &* 0x9E37_79B9_7F4A_7C15) >> 48) & mask
                while table[idx] != 0 && table[idx] != key {
                    idx = (idx &+ 1) & mask
                }
                table[idx] = key
            }
            self.mask = mask
            self.keys = table
        }

        func contains(_ key: UInt64) -> Bool {
            var idx = Int(truncatingIfNeeded: (key &* 0x9E37_79B9_7F4A_7C15) >> 48) & mask
            for _ in 0...mask {
                let slot = keys[idx]
                if slot == key { return true }
                if slot == 0 { return false }
                idx = (idx &+ 1) & mask
            }
            return false
        }
    }

    private struct PackedLongKey: Sendable {
        let lo: UInt64
        let hi: UInt64
    }

    private static let fileExtensionTable: ExtensionKindTable = {
        var entries: [(String, FileOpenKind)] = []
        entries.reserveCapacity(
            FileOpenKind.markdownExtensions.count + FileOpenKind.webExtensions.count
                + FileOpenKind.previewExtensions.count + FileOpenKind.textExtensions.count
                + FileOpenKind.otherExtensions.count
        )
        for ext in FileOpenKind.markdownExtensions { entries.append((ext, .markdown)) }
        for ext in FileOpenKind.webExtensions { entries.append((ext, .web)) }
        for ext in FileOpenKind.previewExtensions { entries.append((ext, .preview)) }
        for ext in FileOpenKind.textExtensions { entries.append((ext, .editor)) }
        for ext in FileOpenKind.otherExtensions { entries.append((ext, .other)) }
        return ExtensionKindTable(entries: entries)
    }()

    private static let packageShortTable: PackedKeySet = {
        let scanner = FilePathFastScanner()
        var shortKeys: [UInt64] = []
        for ext in FileOpenKind.packageExtensions where ext.utf8.count <= 8 {
            if let key = ext.utf8.withContiguousStorageIfAvailable({ scanner.packASCIIExtension($0, range: 0..<$0.count) }) ?? nil {
                shortKeys.append(key)
            }
        }
        return PackedKeySet(shortKeys)
    }()

    private static let packageLongPairs: [PackedLongKey] = {
        var pairs: [PackedLongKey] = []
        for ext in FileOpenKind.packageExtensions where ext.utf8.count > 8 && ext.utf8.count <= 16 {
            let utf8 = Array(ext.utf8)
            var lo: UInt64 = 0
            var hi: UInt64 = 0
            for i in 0..<8 { lo |= UInt64(utf8[i]) << (i &* 8) }
            for i in 8..<utf8.count { hi |= UInt64(utf8[i]) << ((i &- 8) &* 8) }
            pairs.append(PackedLongKey(lo: lo, hi: hi))
        }
        return pairs
    }()
}
