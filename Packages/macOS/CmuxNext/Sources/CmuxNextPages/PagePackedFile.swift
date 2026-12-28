import CmuxNextCompat
public import Foundation

/// The pages the first window never shows ship raw-deflated (CMUX-570, app size): the pages
/// builder (webviews/scripts/pages/pack-pages.mjs) replaces each `pages/__shared` script that Home
/// and the first window do not import statically (their dynamic imports, and every packed page's
/// entry, `__shared/page-<page>.js`, included) by `<name>.js.deflate`, and app builds consolidate
/// sibling `__shared/*.deflate` files into one indexed `chunks.pack` archive
/// (`scripts/cmux-next/pack-webviews-chunks.py`) to eliminate per-file 4 KiB APFS block slack.
/// Both engines ask ``PageSchemeHandler`` for every `__shared` file, so
/// ``PageSchemeHandler/read(_:)`` serves a missing file from its packed copy through this.
///
/// A file is inflated in memory each time a page asks for it; Settings' first paint inflates about
/// 200 KB into 1.5 MB in a few milliseconds, so nothing keeps it. Nothing is written outside the
/// signed bundle: a first-party page's code never comes from a folder another process can write
/// (``PageWebView/mayServe(_:from:testRoot:)``). The agent pane's lazy `chunks/` ship the same way
/// in the app (scripts/cmux-next/pack-webviews-chunks.py), read by its own handler through this too.
nonisolated public struct PagePackedFile {
    public nonisolated init() {}
    /// The suffix pack-pages.mjs gives a packed file (its `PACKED_SUFFIX`).
    public static let suffix = ".deflate"
    /// Consolidated raw-DEFLATE archive for sibling packed files (pack-webviews-chunks.py).
    public static let archiveName = "chunks.pack"

    private static let archiveMagic: [UInt8] = [0x43, 0x4D, 0x55, 0x58, 0x50, 0x4B, 0x30, 0x31] // "CMUXPK01"
    private static let archiveHeaderSize = 12
    private static let archiveEntrySize = 16

    /// `file`'s bytes from its packed copy (`file` + ``suffix``) or sibling ``archiveName``, nil
    /// when there is none or it does not inflate. It reads the disk: call it off the main actor,
    /// as ``PageSchemeHandler/read(_:)``.
    public static func read(_ file: URL) -> Data? {
        let name = file.lastPathComponent
        guard !name.isEmpty, name != archiveName, !name.hasSuffix(suffix) else { return nil }
        let resolvedParent = file.standardizedFileURL.deletingLastPathComponent().resolvingSymlinksInPath()
        // The packed copy sits beside the file it stands for, as the route resolved it: a link that
        // leads anywhere else is not followed (PageSchemeHandler.route's symlink rule).
        let packed = URL(fileURLWithPath: file.path + suffix).standardizedFileURL.resolvingSymlinksInPath()
        if packed.deletingLastPathComponent().path == resolvedParent.path,
           let stored = try? Data(blockingContentsOf: packed, options: .mappedIfSafe) {
            return inflate(stored)
        }
        return readFromArchive(named: name, in: resolvedParent)
    }

    private static func readFromArchive(named name: String, in resolvedParent: URL) -> Data? {
        let archive = resolvedParent.appendingPathComponent(archiveName).standardizedFileURL.resolvingSymlinksInPath()
        guard archive.deletingLastPathComponent().path == resolvedParent.path,
              let mapped = try? Data(blockingContentsOf: archive, options: .mappedIfSafe),
              let compressed = lookupArchive(mapped, name: name) else { return nil }
        return inflate(compressed)
    }

    /// Lists all UTF-8 entry names in a sibling `chunks.pack` archive inside `resolvedDirectory`,
    /// returning an empty array when absent, symlink-escaping, or malformed.
    static func archiveEntryNames(in resolvedDirectory: URL) -> [String] {
        let archive = resolvedDirectory.appendingPathComponent(archiveName).standardizedFileURL.resolvingSymlinksInPath()
        guard archive.deletingLastPathComponent().path == resolvedDirectory.path,
              let mapped = try? Data(blockingContentsOf: archive, options: .mappedIfSafe) else { return [] }
        return mapped.withUnsafeBytes { raw -> [String] in
            let total = raw.count
            guard total >= archiveHeaderSize, let base = raw.baseAddress else { return [] }
            for i in 0..<archiveMagic.count where raw[i] != archiveMagic[i] { return [] }
            let count = UInt64(readLE32(raw, at: 8))
            let tableEnd = UInt64(archiveHeaderSize) + count * UInt64(archiveEntrySize)
            guard count > 0, tableEnd <= UInt64(total) else { return [] }
            var names: [String] = []
            names.reserveCapacity(Int(count))
            for i in 0..<Int(count) {
                let rec = archiveHeaderSize + i * archiveEntrySize
                let nameOff = UInt64(readLE32(raw, at: rec))
                let nameLen = UInt64(readLE32(raw, at: rec + 4))
                guard nameOff >= tableEnd, nameOff + nameLen <= UInt64(total) else { return [] }
                let bytes = UnsafeRawBufferPointer(start: base.advanced(by: Int(nameOff)), count: Int(nameLen))
                names.append(String(decoding: bytes, as: UTF8.self))
            }
            return names
        }
    }

    /// Stateless O(log N) binary search over a CMUXPK01 archive returning the raw-DEFLATE slice.
    static func lookupArchive(_ data: Data, name: String) -> Data? {
        let target = Array(name.utf8)
        return data.withUnsafeBytes { raw -> Data? in
            let total = raw.count
            guard total >= archiveHeaderSize, let base = raw.baseAddress else { return nil }
            for i in 0..<archiveMagic.count where raw[i] != archiveMagic[i] { return nil }
            let count = UInt64(readLE32(raw, at: 8))
            let tableEnd = UInt64(archiveHeaderSize) + count * UInt64(archiveEntrySize)
            guard count > 0, tableEnd <= UInt64(total) else { return nil }

            var lo = 0
            var hi = Int(count)
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                let rec = archiveHeaderSize + mid * archiveEntrySize
                let nameOff = UInt64(readLE32(raw, at: rec))
                let nameLen = UInt64(readLE32(raw, at: rec + 4))
                guard nameOff >= tableEnd, nameOff + nameLen <= UInt64(total) else { return nil }

                let cmp = compareBytes(raw, offset: Int(nameOff), length: Int(nameLen), against: target)
                if cmp == 0 {
                    let dataOff = UInt64(readLE32(raw, at: rec + 8))
                    let dataLen = UInt64(readLE32(raw, at: rec + 12))
                    guard dataOff >= tableEnd, dataOff + dataLen <= UInt64(total) else { return nil }
                    if dataLen == 0 { return Data() }
                    return Data(bytes: base.advanced(by: Int(dataOff)), count: Int(dataLen))
                } else if cmp < 0 {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
            return nil
        }
    }

    private static func readLE32(_ raw: UnsafeRawBufferPointer, at offset: Int) -> UInt32 {
        UInt32(raw[offset])
            | (UInt32(raw[offset + 1]) << 8)
            | (UInt32(raw[offset + 2]) << 16)
            | (UInt32(raw[offset + 3]) << 24)
    }

    private static func compareBytes(
        _ raw: UnsafeRawBufferPointer,
        offset: Int,
        length: Int,
        against target: [UInt8]
    ) -> Int {
        let shared = min(length, target.count)
        for i in 0..<shared {
            let a = raw[offset + i]
            let b = target[i]
            if a != b { return a < b ? -1 : 1 }
        }
        if length == target.count { return 0 }
        return length < target.count ? -1 : 1
    }

    /// Raw DEFLATE (RFC 1951, what node's `deflateRawSync` writes): Compression's `zlib` algorithm.
    static func inflate(_ stored: Data) -> Data? {
        try? (stored as NSData).decompressed(using: .zlib) as Data
    }
}
