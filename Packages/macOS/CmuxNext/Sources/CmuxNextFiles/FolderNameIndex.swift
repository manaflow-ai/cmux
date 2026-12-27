public import Foundation
import Darwin

/// A name index over one folder tree: the Files pane's "search this folder" (Finder's search
/// field, by name), without Spotlight.
///
/// One `fts(3)` walk stores every name once, folded (case and accents), in one contiguous byte
/// buffer; a search is one `memmem` pass over that buffer, so 100 000 files are searched in
/// about a millisecond, in folders Spotlight never indexed (`/tmp`, external disks, excluded
/// paths) too. Like Finder's search it skips hidden items and the inside of packages.
///
/// The value is immutable and `Sendable`: build it off the main thread, search it anywhere, and
/// build a new one when the tree changes. See plans/cmux-next/files-finder-parity-DESIGN.md, 4.2.
///
/// ```swift
/// let index = try await Task.detached { try FolderNameIndex.build(root: folder) }.value
/// let hits = index.search("report")   // exact, prefix, word start, then substring matches
/// ```
public struct FolderNameIndex: Sendable {
    /// One item a search found.
    public struct Hit: Sendable, Equatable {
        /// The item's path below the root (`docs/Report.pdf`).
        public let relativePath: String
        /// The item's file URL.
        public let url: URL
        /// Whether the item is a directory (a folder or a package).
        public let isDirectory: Bool
        /// The item's name (the last component of ``relativePath``).
        public var name: String { FilePathFastScanner().lastPathComponent(of: relativePath) }
    }

    /// The folder the index covers.
    public let root: URL
    /// How many items it holds.
    public var count: Int { paths.count }
    /// True when the walk stopped at the entry limit (search then misses the rest).
    public let truncated: Bool

    private let paths: [String]
    private let directories: [Bool]
    /// Every folded name, each followed by a 0 byte.
    private let folded: [UInt8]
    /// Where each item's folded name starts in ``folded`` (ascending), plus the buffer's end.
    private let starts: [UInt32]

    /// Walks `root` and indexes every name below it.
    ///
    /// - Parameters:
    ///   - root: the folder to index; it must exist.
    ///   - includeHidden: also index names that start with a dot and what is inside them (Finder's
    ///     search does not: false).
    ///   - entryLimit: stop after this many items and set ``truncated`` (memory bound: about 60
    ///     bytes per item).
    /// - Throws: ``FileBrowserError`` when `root` cannot be read.
    public static func build(root: URL, includeHidden: Bool = false, entryLimit: Int = 2_000_000) throws -> FolderNameIndex {
        let rootPath = root.standardizedFileURL.path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: rootPath, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw FileBrowserError.missing(root)
        }
        var builder = Builder()
        let scanner = FilePathFastScanner()
        guard let nameOffset = MemoryLayout<FTSENT>.offset(of: \.fts_name) else {
            throw FileBrowserError.unreadable(root, EINVAL)
        }
        let truncated = try rootPath.withCString { cPath -> Bool in
            let argv = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: 2)
            defer { argv.deallocate() }
            let copy = strdup(cPath)
            defer { free(copy) }
            argv[0] = copy
            argv[1] = nil
            // FTS_NOSTAT: directory-ness comes from d_type, so no stat per file.
            guard let stream = fts_open(argv, FTS_PHYSICAL | FTS_NOCHDIR | FTS_NOSTAT, nil) else {
                throw FileBrowserError.unreadable(root, errno)
            }
            defer { fts_close(stream) }
            let prefixLength = rootPath == "/" ? 1 : rootPath.utf8.count + 1
            while let entry = fts_read(stream) {
                let info = Int32(entry.pointee.fts_info)
                if entry.pointee.fts_level == 0 { continue }
                if info == FTS_DP { continue }
                let nameLen = Int(entry.pointee.fts_namelen)
                let namePtr = UnsafeRawPointer(entry).advanced(by: nameOffset).assumingMemoryBound(to: UInt8.self)
                let isDir = info == FTS_D || info == FTS_DC || info == FTS_DOT
                if !includeHidden, nameLen > 0, namePtr[0] == 0x2E {
                    if isDir { fts_set(stream, entry, FTS_SKIP) }
                    continue
                }
                if builder.count >= entryLimit { return true }
                let nameBuf = UnsafeBufferPointer(start: namePtr, count: nameLen)
                let pathLen = Int(entry.pointee.fts_pathlen)
                let relative: String
                if let pathRaw = entry.pointee.fts_path, pathLen > prefixLength {
                    let pathPtr = UnsafeRawPointer(pathRaw).assumingMemoryBound(to: UInt8.self)
                    relative = String(
                        decoding: UnsafeBufferPointer(start: pathPtr.advanced(by: prefixLength), count: pathLen &- prefixLength),
                        as: UTF8.self
                    )
                } else {
                    relative = String(decoding: nameBuf, as: UTF8.self)
                }
                builder.add(relative: relative, nameBytes: nameBuf, isDirectory: isDir, scanner: scanner)
                if isDir, let extRange = scanner.extensionRange(in: nameBuf),
                   scanner.isPackageExtension(in: nameBuf, range: extRange) {
                    fts_set(stream, entry, FTS_SKIP)
                }
            }
            return false
        }
        return FolderNameIndex(root: URL(fileURLWithPath: rootPath, isDirectory: true), truncated: truncated, builder: builder)
    }

    private init(root: URL, truncated: Bool, builder: Builder) {
        self.root = root
        self.truncated = truncated
        paths = builder.paths
        directories = builder.directories
        folded = builder.folded
        starts = builder.starts + [UInt32(builder.folded.count)]
    }

    /// The items whose name contains `query` (case and accents ignored), best first: the exact
    /// name, then names that start with it, then a word inside the name that starts with it,
    /// then any other match; shorter names first within each group. Empty for an empty query.
    ///
    /// - Parameters:
    ///   - query: the typed text.
    ///   - limit: the most hits returned.
    public func search(_ query: String, limit: Int = 200) -> [Hit] {
        let needle = Self.fold(query)
        guard !needle.isEmpty, limit > 0, !paths.isEmpty else { return [] }
        // Four rank buckets, each capped at `limit`: a common query stops collecting the worse
        // buckets early instead of sorting every match.
        var buckets: [[Int]] = [[], [], [], []]
        if needle.contains(0) {
            searchGeneral(needle: needle, limit: limit, buckets: &buckets)
        } else {
            searchSentinelFree(needle: needle, limit: limit, buckets: &buckets)
        }
        var hits: [Hit] = []
        hits.reserveCapacity(limit)
        for bucket in buckets {
            let ordered = bucket.sorted { lhs, rhs in
                let l = starts[lhs + 1] - starts[lhs], r = starts[rhs + 1] - starts[rhs]
                return l != r ? l < r : paths[lhs].utf8.count < paths[rhs].utf8.count
            }
            for item in ordered {
                guard hits.count < limit else { return hits }
                hits.append(Hit(relativePath: paths[item], url: root.appendingPathComponent(paths[item], isDirectory: directories[item]),
                                isDirectory: directories[item]))
            }
        }
        return hits
    }

    /// Fast search when `needle` contains no NUL byte: classifies rank directly from the
    /// NUL-delimited buffer before locating `itemIndex`, skips binary search for already-full
    /// buckets, uses galloping search over monotonic `starts`, and switches to `[0]+needle+[0]`
    /// SIMD scanning once only exact matches can still enter `buckets[0]`.
    private func searchSentinelFree(needle: [UInt8], limit: Int, buckets: inout [[Int]]) {
        let needleLen = needle.count
        var lastItem = -1
        folded.withUnsafeBufferPointer { hay in
            needle.withUnsafeBufferPointer { pin in
                guard let base = hay.baseAddress, let pinBase = pin.baseAddress else { return }
                let hayCount = hay.count
                var offset = 0
                var exactOnly = false
                while offset &+ needleLen <= hayCount {
                    if exactOnly {
                        var exactPin = [UInt8]()
                        exactPin.reserveCapacity(needleLen &+ 2)
                        exactPin.append(0)
                        exactPin.append(contentsOf: needle)
                        exactPin.append(0)
                        let exactLen = exactPin.count
                        exactPin.withUnsafeBufferPointer { ep in
                            guard let epBase = ep.baseAddress else { return }
                            var scan = offset &- 1
                            while scan &+ exactLen <= hayCount {
                                guard let found = memmem(base.advanced(by: scan), hayCount &- scan, epBase, exactLen) else { break }
                                let nulAt = base.distance(to: UnsafePointer(found.assumingMemoryBound(to: UInt8.self)))
                                let item = itemIndexGalloping(containing: nulAt &+ 1, startingFrom: lastItem &+ 1)
                                lastItem = item
                                buckets[0].append(item)
                                if buckets[0].count >= limit { return }
                                scan = nulAt &+ needleLen &+ 1
                            }
                        }
                        return
                    }
                    guard let found = memmem(base.advanced(by: offset), hayCount &- offset, pinBase, needleLen) else { break }
                    let at = base.distance(to: UnsafePointer(found.assumingMemoryBound(to: UInt8.self)))
                    let atStart = at == 0 || base[at &- 1] == 0
                    let atEnd = base[at &+ needleLen] == 0
                    let rank: Int
                    if atStart {
                        rank = atEnd ? 0 : 1
                    } else {
                        rank = Self.isWordStartByte(base[at &- 1]) ? 2 : 3
                    }
                    if buckets[rank].count < limit {
                        let item = itemIndexGalloping(containing: at, startingFrom: lastItem &+ 1)
                        lastItem = item
                        buckets[rank].append(item)
                        if buckets[0].count >= limit { break }
                        offset = Int(starts[item &+ 1])
                        if buckets[1].count >= limit && buckets[2].count >= limit && buckets[3].count >= limit {
                            exactOnly = true
                        }
                    } else if atEnd {
                        offset = at &+ needleLen &+ 1
                    } else {
                        let after = at &+ needleLen
                        guard let nextNul = memchr(base.advanced(by: after), 0, hayCount &- after) else { break }
                        offset = base.distance(to: UnsafePointer(nextNul.assumingMemoryBound(to: UInt8.self))) &+ 1
                    }
                }
            }
        }
    }

    private func searchGeneral(needle: [UInt8], limit: Int, buckets: inout [[Int]]) {
        var lastItem = -1
        folded.withUnsafeBufferPointer { hay in
            needle.withUnsafeBufferPointer { pin in
                guard let base = hay.baseAddress, let pinBase = pin.baseAddress else { return }
                var offset = 0
                while offset + needle.count <= hay.count {
                    guard let found = memmem(base + offset, hay.count - offset, pinBase, needle.count) else { break }
                    let at = base.distance(to: UnsafePointer(found.assumingMemoryBound(to: UInt8.self)))
                    let item = itemIndexGalloping(containing: at, startingFrom: max(0, lastItem))
                    if item != lastItem {
                        lastItem = item
                        let start = Int(starts[item]), end = Int(starts[item + 1]) - 1
                        let rank: Int
                        if at == start { rank = at + needle.count == end ? 0 : 1 }
                        else { rank = Self.isWordStartByte(base[at - 1]) ? 2 : 3 }
                        if buckets[rank].count < limit { buckets[rank].append(item) }
                        if buckets[0].count >= limit { break }
                        offset = end + 1
                    } else {
                        offset = at + 1
                    }
                }
            }
        }
    }

    /// Monotonic galloping search over ``starts`` from `startHint`.
    private func itemIndexGalloping(containing offset: Int, startingFrom startHint: Int) -> Int {
        let maxIndex = starts.count &- 2
        var low = min(max(0, startHint), maxIndex)
        if low < maxIndex && Int(starts[low &+ 1]) > offset {
            if Int(starts[low]) <= offset { return low }
            low = 0
        }
        var step = 1
        var high = low
        while high < maxIndex && Int(starts[high &+ 1]) <= offset {
            low = high &+ 1
            high = min(maxIndex, low &+ step)
            step <<= 1
        }
        while low < high {
            let mid = (low &+ high &+ 1) >> 1
            if Int(starts[mid]) <= offset { low = mid } else { high = mid &- 1 }
        }
        return low
    }

    private static func isWordStartByte(_ before: UInt8) -> Bool {
        let isAlnum = (before >= 0x30 && before <= 0x39) || (before >= 0x61 && before <= 0x7A) || before >= 0x80
        return !isAlnum
    }

    /// Folded UTF-8 bytes: ASCII lowercased in place, anything else through Foundation's case and
    /// accent folding (the same as ``FileNameMatcher``).
    static func fold(_ text: String) -> [UInt8] {
        let scanner = FilePathFastScanner()
        if let ascii = text.utf8.withContiguousStorageIfAvailable({ bytes -> [UInt8]? in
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
        }) ?? nil {
            return ascii
        }
        return Array(text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).precomposedStringWithCanonicalMapping.utf8)
    }

    /// The buffers a walk fills.
    private struct Builder {
        var paths: [String] = []
        var directories: [Bool] = []
        var folded: [UInt8] = []
        var starts: [UInt32] = []
        var count: Int { paths.count }

        mutating func add(relative: String, nameBytes: UnsafeBufferPointer<UInt8>, isDirectory: Bool, scanner: FilePathFastScanner) {
            paths.append(relative)
            directories.append(isDirectory)
            starts.append(UInt32(folded.count))
            if scanner.isASCII(nameBytes), let base = nameBytes.baseAddress {
                let len = nameBytes.count
                let startCount = folded.count
                folded.reserveCapacity(startCount &+ len &+ 1)
                for i in 0..<len {
                    let b = base[i]
                    folded.append((b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b)
                }
                folded.append(0)
            } else {
                // File system names come decomposed (HFS+ NFD); compose before folding.
                let name = String(decoding: nameBytes, as: UTF8.self)
                folded.append(contentsOf: FolderNameIndex.fold(name.precomposedStringWithCanonicalMapping))
                folded.append(0)
            }
        }
    }
}
