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
    /// The suffix pack-webviews-chunks.py gives an XZ/LZMA2-packed macOS-only asset.
    public static let xzSuffix = ".xz"
    /// Consolidated raw-DEFLATE/XZ archive for sibling packed files (pack-webviews-chunks.py).
    public static let archiveName = "chunks.pack"

    private static let archiveMagic: [UInt8] = [0x43, 0x4D, 0x55, 0x58, 0x50, 0x4B, 0x30, 0x31] // "CMUXPK01"
    private static let archiveV2Magic: [UInt8] = [0x43, 0x4D, 0x55, 0x58, 0x50, 0x4B, 0x30, 0x32] // "CMUXPK02"
    private static let archiveHeaderSize = 12
    private static let archiveEntrySize = 16
    private static let archiveV2HeaderSize = 16
    private static let archiveV2EntrySize = 20
    private static let archiveV2BlockSize = 8
    private static let archiveV2StandaloneDeflate: UInt32 = 0xFFFF_FFFF
    private static let archiveV2StandaloneXZ: UInt32 = 0xFFFF_FFFE

    /// `file`'s bytes from its packed copy (`file` + ``suffix`` or ``xzSuffix``) or sibling
    /// ``archiveName``, nil when there is none or it does not decompress. It reads the disk:
    /// call it off the main actor, as ``PageSchemeHandler/read(_:)``.
    public static func read(_ file: URL) -> Data? {
        let name = file.lastPathComponent
        guard !name.isEmpty, name != archiveName,
              !name.hasSuffix(suffix), !name.hasSuffix(xzSuffix) else { return nil }
        let resolvedParent = file.standardizedFileURL.deletingLastPathComponent().resolvingSymlinksInPath()
        // The packed copy sits beside the file it stands for, as the route resolved it: a link that
        // leads anywhere else is not followed (PageSchemeHandler.route's symlink rule).
        let packed = URL(fileURLWithPath: file.path + suffix).standardizedFileURL.resolvingSymlinksInPath()
        if packed.deletingLastPathComponent().path == resolvedParent.path,
           let stored = try? Data(blockingContentsOf: packed, options: .mappedIfSafe) {
            return inflate(stored)
        }
        let xzPacked = URL(fileURLWithPath: file.path + xzSuffix).standardizedFileURL.resolvingSymlinksInPath()
        if xzPacked.deletingLastPathComponent().path == resolvedParent.path,
           let stored = try? Data(blockingContentsOf: xzPacked, options: .mappedIfSafe) {
            return decompressXZ(stored)
        }
        return readFromArchive(named: name, in: resolvedParent)
    }

    private static func readFromArchive(named name: String, in resolvedParent: URL) -> Data? {
        let archive = resolvedParent.appendingPathComponent(archiveName).standardizedFileURL.resolvingSymlinksInPath()
        guard archive.deletingLastPathComponent().path == resolvedParent.path,
              let mapped = try? Data(blockingContentsOf: archive, options: .mappedIfSafe) else { return nil }
        if mapped.starts(with: archiveV2Magic) {
            return readArchiveV2(mapped, name: name)
        }
        if let xzCompressed = lookupArchive(mapped, name: name + xzSuffix) {
            return decompressXZ(xzCompressed)
        }
        guard let compressed = lookupArchive(mapped, name: name) else { return nil }
        return inflate(compressed)
    }

    /// Stateless O(log N) binary search over a CMUXPK02 solid-block/standalone archive.
    static func readArchiveV2(_ data: Data, name: String) -> Data? {
        let target = Array(name.utf8)
        return data.withUnsafeBytes { raw -> Data? in
            let total = raw.count
            guard total >= archiveV2HeaderSize, let base = raw.baseAddress else { return nil }
            for i in 0..<archiveV2Magic.count where raw[i] != archiveV2Magic[i] { return nil }
            let count = UInt64(readLE32(raw, at: 8))
            let blockCount = UInt64(readLE32(raw, at: 12))
            let entriesEnd = UInt64(archiveV2HeaderSize) + count * UInt64(archiveV2EntrySize)
            let tablesEnd = entriesEnd + blockCount * UInt64(archiveV2BlockSize)
            guard count > 0, tablesEnd <= UInt64(total) else { return nil }

            var lo = 0
            var hi = Int(count)
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                let rec = archiveV2HeaderSize + mid * archiveV2EntrySize
                let nameOff = UInt64(readLE32(raw, at: rec))
                let nameLen = UInt64(readLE32(raw, at: rec + 4))
                guard nameOff >= tablesEnd, nameOff + nameLen <= UInt64(total) else { return nil }

                let cmp = compareBytes(raw, offset: Int(nameOff), length: Int(nameLen), against: target)
                if cmp == 0 {
                    let blockIdx = readLE32(raw, at: rec + 8)
                    let dataOff = UInt64(readLE32(raw, at: rec + 12))
                    let dataLen = UInt64(readLE32(raw, at: rec + 16))
                    if blockIdx == archiveV2StandaloneDeflate || blockIdx == archiveV2StandaloneXZ {
                        guard dataOff >= tablesEnd, dataOff + dataLen <= UInt64(total) else { return nil }
                        let stored = dataLen == 0
                            ? Data()
                            : Data(bytes: base.advanced(by: Int(dataOff)), count: Int(dataLen))
                        return blockIdx == archiveV2StandaloneXZ ? decompressXZ(stored) : inflate(stored)
                    }
                    let bidx = UInt64(blockIdx)
                    guard bidx < blockCount else { return nil }
                    let brec = Int(entriesEnd + bidx * UInt64(archiveV2BlockSize))
                    let blockOff = UInt64(readLE32(raw, at: brec))
                    let blockLen = UInt64(readLE32(raw, at: brec + 4))
                    guard blockOff >= tablesEnd, blockLen > 0, blockOff + blockLen <= UInt64(total) else { return nil }
                    let stored = Data(bytes: base.advanced(by: Int(blockOff)), count: Int(blockLen))
                    guard let blockRaw = decompressXZ(stored) else { return nil }
                    guard dataOff + dataLen <= UInt64(blockRaw.count) else { return nil }
                    return blockRaw.subdata(in: Int(dataOff)..<Int(dataOff + dataLen))
                } else if cmp < 0 {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
            return nil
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

    /// XZ/LZMA2 stream (Python `lzma.FORMAT_XZ`, pack-webviews-chunks.py): Compression's `lzma` algorithm.
    static func decompressXZ(_ stored: Data) -> Data? {
        guard !stored.isEmpty else { return nil }
        return try? (stored as NSData).decompressed(using: .lzma) as Data
    }
}
