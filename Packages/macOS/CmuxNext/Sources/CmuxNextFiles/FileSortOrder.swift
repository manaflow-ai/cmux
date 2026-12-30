import Foundation

/// How a Files listing is ordered: a column and a direction, folders first or not.
public struct FileSortOrder: Sendable, Hashable, Codable {
    /// The column a listing sorts by.
    public enum Field: String, Sendable, Hashable, Codable, CaseIterable {
        /// Finder name order (``FileNameSortKey``).
        case name
        /// Last content change.
        case modified
        /// Creation date.
        case created
        /// Bytes (folders count as 0).
        case size
        /// The kind (folders, then by extension).
        case kind
    }

    /// The column.
    public var field: Field
    /// Smallest first when true.
    public var ascending: Bool
    /// Folders before files whatever the column (Finder's "Keep folders on top").
    public var foldersFirst: Bool

    /// Makes an order. Defaults: by name, ascending, folders mixed in (Finder's default).
    public init(field: Field = .name, ascending: Bool = true, foldersFirst: Bool = false) {
        self.field = field
        self.ascending = ascending
        self.foldersFirst = foldersFirst
    }

    private struct PrefixSortItem {
        var prefix: UInt64
        var overflowOffset: UInt32
        var overflowLength: UInt32
        var index: UInt32
        var isFolder: UInt8
    }

    private struct DoubleSortItem {
        var value: Double
        var index: UInt32
        var isFolder: UInt8
    }

    private struct SizeSortItem {
        var value: Int64
        var index: UInt32
        var isFolder: UInt8
    }

    /// `entries` in this order; ties fall back to name order, then the raw name.
    ///
    /// Sorts compact value-type rows carrying inline 8-byte key prefixes or scalar keys so
    /// most comparisons resolve in registers without copying entries or indirect `memcmp` calls.
    public func sorted(_ entries: [FileEntry]) -> [FileEntry] {
        let count = entries.count
        guard count > 1 else { return entries }
        switch field {
        case .name:
            return sortByName(entries)
        case .modified:
            return sortByDouble(entries, extracting: { $0.modified.timeIntervalSinceReferenceDate })
        case .created:
            return sortByDouble(entries, extracting: { $0.created.timeIntervalSinceReferenceDate })
        case .size:
            return sortBySize(entries)
        case .kind:
            return sortByKind(entries)
        }
    }

    /// True when `a` comes before `b`.
    public func inOrder(_ a: FileEntry, _ b: FileEntry) -> Bool {
        if foldersFirst, a.kind.isFolderLike != b.kind.isFolderLike { return a.kind.isFolderLike }
        let primary: Int
        switch field {
        case .name: primary = a.sortKey.compare(b.sortKey)
        case .modified: primary = a.modified < b.modified ? -1 : (a.modified > b.modified ? 1 : 0)
        case .created: primary = a.created < b.created ? -1 : (a.created > b.created ? 1 : 0)
        case .size: primary = a.size < b.size ? -1 : (a.size > b.size ? 1 : 0)
        case .kind: primary = Self.kindRank(a).compare(Self.kindRank(b))
        }
        if primary != 0 { return ascending ? primary < 0 : primary > 0 }
        let byName = a.sortKey.compare(b.sortKey)
        if byName != 0 { return byName < 0 }
        return a.name < b.name
    }

    private func sortByName(_ entries: [FileEntry]) -> [FileEntry] {
        let count = entries.count
        let encoder = FileNameSortKeyEncoder()
        let keepFoldersFirst = foldersFirst
        let isAscending = ascending
        var overflowTotal = 0
        for entry in entries {
            let extra = entry.sortKey.bytes.count &- 8
            if extra > 0 { overflowTotal &+= extra }
        }
        var overflow: [UInt8] = []
        overflow.reserveCapacity(overflowTotal)
        var items: [PrefixSortItem] = []
        items.reserveCapacity(count)
        for index in 0..<count {
            let entry = entries[index]
            let isFolder: UInt8 = keepFoldersFirst && entry.kind.isFolderLike ? 1 : 0
            let keyBytes = entry.sortKey.bytes
            let prefix = keyBytes.withUnsafeBufferPointer { encoder.prefixUInt64($0) }
            let extra = keyBytes.count &- 8
            if extra > 0 {
                let off = UInt32(overflow.count)
                keyBytes.withUnsafeBufferPointer { buf in
                    overflow.append(contentsOf: UnsafeBufferPointer(rebasing: buf[8..<buf.count]))
                }
                items.append(PrefixSortItem(prefix: prefix, overflowOffset: off, overflowLength: UInt32(extra),
                                            index: UInt32(index), isFolder: isFolder))
            } else {
                items.append(PrefixSortItem(prefix: prefix, overflowOffset: 0, overflowLength: 0,
                                            index: UInt32(index), isFolder: isFolder))
            }
        }
        overflow.withUnsafeBufferPointer { overflowBuf in
            let overflowBase = overflowBuf.baseAddress
            items.sort { lhs, rhs in
                if keepFoldersFirst && lhs.isFolder != rhs.isFolder { return lhs.isFolder != 0 }
                if lhs.prefix != rhs.prefix {
                    return isAscending ? lhs.prefix < rhs.prefix : lhs.prefix > rhs.prefix
                }
                let cmp = Self.compareOverflow(lhs, rhs, base: overflowBase, encoder: encoder)
                if cmp != 0 { return isAscending ? cmp < 0 : cmp > 0 }
                return entries[Int(lhs.index)].name < entries[Int(rhs.index)].name
            }
        }
        return items.map { entries[Int($0.index)] }
    }

    private func sortByKind(_ entries: [FileEntry]) -> [FileEntry] {
        let count = entries.count
        let encoder = FileNameSortKeyEncoder()
        let scanner = FilePathFastScanner()
        let keepFoldersFirst = foldersFirst
        let isAscending = ascending
        var overflow: [UInt8] = []
        var items: [PrefixSortItem] = []
        items.reserveCapacity(count)
        for index in 0..<count {
            let entry = entries[index]
            let isFolder: UInt8 = keepFoldersFirst && entry.kind.isFolderLike ? 1 : 0
            let encoded = encoder.encodeKindKey(for: entry, scanner: scanner, overflow: &overflow)
            items.append(PrefixSortItem(prefix: encoded.prefix, overflowOffset: encoded.offset,
                                        overflowLength: encoded.length, index: UInt32(index), isFolder: isFolder))
        }
        overflow.withUnsafeBufferPointer { overflowBuf in
            let overflowBase = overflowBuf.baseAddress
            items.sort { lhs, rhs in
                if keepFoldersFirst && lhs.isFolder != rhs.isFolder { return lhs.isFolder != 0 }
                if lhs.prefix != rhs.prefix {
                    return isAscending ? lhs.prefix < rhs.prefix : lhs.prefix > rhs.prefix
                }
                let cmp = Self.compareOverflow(lhs, rhs, base: overflowBase, encoder: encoder)
                if cmp != 0 { return isAscending ? cmp < 0 : cmp > 0 }
                let a = entries[Int(lhs.index)]
                let b = entries[Int(rhs.index)]
                let byName = a.sortKey.compare(b.sortKey)
                if byName != 0 { return byName < 0 }
                return a.name < b.name
            }
        }
        return items.map { entries[Int($0.index)] }
    }

    private func sortByDouble(_ entries: [FileEntry], extracting extract: (FileEntry) -> Double) -> [FileEntry] {
        let count = entries.count
        let keepFoldersFirst = foldersFirst
        let isAscending = ascending
        var items: [DoubleSortItem] = []
        items.reserveCapacity(count)
        for index in 0..<count {
            let entry = entries[index]
            let isFolder: UInt8 = keepFoldersFirst && entry.kind.isFolderLike ? 1 : 0
            items.append(DoubleSortItem(value: extract(entry), index: UInt32(index), isFolder: isFolder))
        }
        items.sort { lhs, rhs in
            if keepFoldersFirst && lhs.isFolder != rhs.isFolder { return lhs.isFolder != 0 }
            if lhs.value < rhs.value { return isAscending }
            if lhs.value > rhs.value { return !isAscending }
            let a = entries[Int(lhs.index)]
            let b = entries[Int(rhs.index)]
            let byName = a.sortKey.compare(b.sortKey)
            if byName != 0 { return byName < 0 }
            return a.name < b.name
        }
        return items.map { entries[Int($0.index)] }
    }

    private func sortBySize(_ entries: [FileEntry]) -> [FileEntry] {
        let count = entries.count
        let keepFoldersFirst = foldersFirst
        let isAscending = ascending
        var items: [SizeSortItem] = []
        items.reserveCapacity(count)
        for index in 0..<count {
            let entry = entries[index]
            let isFolder: UInt8 = keepFoldersFirst && entry.kind.isFolderLike ? 1 : 0
            items.append(SizeSortItem(value: entry.size, index: UInt32(index), isFolder: isFolder))
        }
        items.sort { lhs, rhs in
            if keepFoldersFirst && lhs.isFolder != rhs.isFolder { return lhs.isFolder != 0 }
            if lhs.value < rhs.value { return isAscending }
            if lhs.value > rhs.value { return !isAscending }
            let a = entries[Int(lhs.index)]
            let b = entries[Int(rhs.index)]
            let byName = a.sortKey.compare(b.sortKey)
            if byName != 0 { return byName < 0 }
            return a.name < b.name
        }
        return items.map { entries[Int($0.index)] }
    }

    private static func compareOverflow(_ lhs: PrefixSortItem, _ rhs: PrefixSortItem,
                                        base: UnsafePointer<UInt8>?, encoder: FileNameSortKeyEncoder) -> Int {
        let la = Int(lhs.overflowLength)
        let lb = Int(rhs.overflowLength)
        if la == 0 && lb == 0 { return 0 }
        if la == 0 { return -1 }
        if lb == 0 { return 1 }
        guard let base else { return la &- lb }
        let bufA = UnsafeBufferPointer(start: base.advanced(by: Int(lhs.overflowOffset)), count: la)
        let bufB = UnsafeBufferPointer(start: base.advanced(by: Int(rhs.overflowOffset)), count: lb)
        return encoder.compare(bufA, bufB)
    }

    private static func kindRank(_ entry: FileEntry) -> FileNameSortKey {
        // Folders first (0), then files by extension (1 + its key); a file with
        // no extension must still come after every folder.
        entry.kind.isFolderLike ? FileNameSortKey(bytes: [0]) : FileNameSortKey(bytes: [1] + FileNameSortKey(entry.pathExtension).bytes)
    }
}
