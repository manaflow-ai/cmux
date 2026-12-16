import CryptoKit
import Foundation

/// Files already read from a Mac, kept so that a file opened again is not sent again.
///
/// Every preview used to read the whole file from the Mac, each time it opened. Now a finished
/// read leaves a copy here with the `tag` the Mac's header gave for it (PROTOCOL.md
/// `file-preview`, "Ranges"). The next open asks the Mac for the header alone (no bytes), and when
/// the tag is still the one kept, the preview opens the kept copy. A file the Mac says is another
/// (any write, a replacement) is read again: a kept copy is never shown without the Mac's word
/// that it is current, so an offline phone shows no kept file either.
///
/// - Kept per owner (`scope`: the account, the Mac and the resource), never across them.
/// - At most `limitBytes` in all and `largestBytes` a file; the least recently opened go first.
/// - In the app's Caches folder (the system may empty it); emptied at sign-out.
final class PreviewCopyCache: @unchecked Sendable {
    static let shared = PreviewCopyCache(
        root: (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory).appendingPathComponent("cmux-mobile-preview-kept", isDirectory: true))

    /// One kept copy.
    struct Kept: Equatable {
        let size: Int64
        let tag: String
        let data: URL
    }

    private struct Record: Codable {
        let size: Int64
        let tag: String
    }

    let root: URL
    let limitBytes: Int64
    let largestBytes: Int64
    /// The kept copies' folders: a read, and the moment a keep puts its folder in place. Never
    /// held while bytes are written or the kept files are counted: a page of a conversation reads
    /// its pictures here on the main thread, and it waited for both (a 3 MB picture written, then
    /// every kept file counted, each time a picture read from the Mac was kept).
    private let lock = NSLock()
    /// One count of the kept files at a time.
    private let trimLock = NSLock()
    /// Marks copies as shown, after the read that showed them has answered.
    private let shown = DispatchQueue(label: "dev.cmux.mobile.kept-copies.shown", qos: .utility)
    /// A keep's folder while its bytes are written, beside the kept copies (the same volume: it
    /// moves into place whole). One a keep never finished is removed by a later count.
    static let stagingPrefix = ".keeping-"
    static let stagingLife: TimeInterval = 3600

    init(root: URL, limitBytes: Int64 = 512 << 20, largestBytes: Int64 = 128 << 20) {
        self.root = root
        self.limitBytes = limitBytes
        self.largestBytes = largestBytes
    }

    private func folder(scope: String, path: String) -> URL {
        let digest = SHA256.hash(data: Data("\(scope)\u{0}\(path)".utf8))
        return root.appendingPathComponent(digest.map { String(format: "%02x", $0) }.joined(), isDirectory: true)
    }

    /// The copy kept of `path` for `scope`, when one is whole.
    func kept(scope: String, path: String) -> Kept? {
        lock.withLock {
            let folder = folder(scope: scope, path: path)
            let data = folder.appendingPathComponent("data")
            guard let bytes = try? Data(contentsOf: folder.appendingPathComponent("record.json")),
                  let record = try? JSONDecoder().decode(Record.self, from: bytes),
                  let size = (try? FileManager.default.attributesOfItem(atPath: data.path))?[.size] as? NSNumber,
                  size.int64Value == record.size else {
                return nil
            }
            return Kept(size: record.size, tag: record.tag, data: data)
        }
    }

    /// Puts `kept` at `destination` (a clone on APFS: no bytes copied) and marks it opened now.
    func copy(_ kept: Kept, to destination: URL) throws {
        try lock.withLock {
            try FileManager.default.copyItem(at: kept.data, to: destination)
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: kept.data.deletingLastPathComponent().path)
        }
    }

    /// The kept copy's bytes (mapped, not read), marked opened now. Nil when the file is not the
    /// size its record says.
    func data(of kept: Kept) -> Data? {
        let data = lock.withLock { () -> Data? in
            guard let data = try? Data(contentsOf: kept.data, options: .mappedIfSafe), Int64(data.count) == kept.size else { return nil }
            return data
        }
        guard data != nil else { return nil }
        // Shown now: written after this read has answered (the next count waits for it).
        let folder = kept.data.deletingLastPathComponent().path
        let now = Date()
        shown.async { [lock] in
            lock.withLock { try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: folder) }
        }
        return data
    }

    /// Keeps the finished read at `file` as `path`'s copy for `scope`. Best effort: a copy that
    /// cannot be kept costs the next open a read, nothing else.
    func keep(scope: String, path: String, size: Int64, tag: String, from file: URL) {
        keep(scope: scope, path: path, size: size, tag: tag) { try FileManager.default.copyItem(at: file, to: $0) }
    }

    /// Keeps `data` as `path`'s copy for `scope` (bytes that were never a file here).
    func keep(scope: String, path: String, tag: String, data: Data) {
        keep(scope: scope, path: path, size: Int64(data.count), tag: tag) { try data.write(to: $0) }
    }

    /// Internal for tests, which hold a write to see who waits for it.
    func keep(scope: String, path: String, size: Int64, tag: String, write: (URL) throws -> Void) {
        guard !tag.isEmpty, size > 0, size <= largestBytes else { return }
        // Written whole beside the kept copies first, outside the lock: a read waits only for
        // the folder to move into place.
        let staging = root.appendingPathComponent(Self.stagingPrefix + UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            try write(staging.appendingPathComponent("data"))
            try JSONEncoder().encode(Record(size: size, tag: tag)).write(to: staging.appendingPathComponent("record.json"))
        } catch {
            try? FileManager.default.removeItem(at: staging)
            return
        }
        let kept = lock.withLock { () -> Bool in
            let folder = folder(scope: scope, path: path)
            try? FileManager.default.removeItem(at: folder)
            do {
                try FileManager.default.moveItem(at: staging, to: folder)
                return true
            } catch {
                try? FileManager.default.removeItem(at: staging)
                return false
            }
        }
        if kept { trimLock.withLock { trim() } }
    }

    /// Removes the least recently opened copies while the whole is over `limitBytes`.
    /// Runs as a trim begins (tests hold one to see who waits for it).
    var willTrim: (@Sendable () -> Void)?

    /// Counts the kept files and removes the ones shown longest ago past the limit. Outside the
    /// readers' lock but for each removal: a read never waits for the count.
    private func trim() {
        willTrim?()
        // The reads so far count as shown.
        shown.sync {}
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        guard let folders = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys)) else { return }
        var copies: [(folder: URL, opened: Date, bytes: Int64)] = []
        for folder in folders {
            let opened = (try? folder.resourceValues(forKeys: keys))?.contentModificationDate ?? .distantPast
            if folder.lastPathComponent.hasPrefix(Self.stagingPrefix) {
                // A keep still writing is left alone; one that never finished goes.
                if opened.timeIntervalSinceNow < -Self.stagingLife { try? FileManager.default.removeItem(at: folder) }
                continue
            }
            let size = (try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent("data").path))?[.size] as? NSNumber
            copies.append((folder, opened, size?.int64Value ?? 0))
        }
        copies.sort { $0.opened < $1.opened }
        var total = copies.reduce(0) { $0 + $1.bytes }
        for copy in copies where total > limitBytes {
            let removed = lock.withLock { () -> Bool in
                // Shown or kept again since it was counted: it is not the oldest any more.
                let now = (try? URL(fileURLWithPath: copy.folder.path).resourceValues(forKeys: keys))?.contentModificationDate
                guard now == copy.opened else { return false }
                try? FileManager.default.removeItem(at: copy.folder)
                return true
            }
            if removed { total -= copy.bytes }
        }
    }

    /// Forgets every copy (sign-out: another account must not find them).
    func clear() {
        lock.withLock { try? FileManager.default.removeItem(at: root) }
    }

    /// Bytes of every kept copy now (tests).
    var byteCount: Int64 {
        lock.withLock {
            let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            return folders.filter { !$0.lastPathComponent.hasPrefix(Self.stagingPrefix) }.reduce(Int64(0)) { total, folder in
                let size = (try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent("data").path))?[.size] as? NSNumber
                return total + (size?.int64Value ?? 0)
            }
        }
    }
}

/// A conversation's attachment bytes among the kept files, named by their SHA-256: a picture read
/// from a Mac once (or sent from this phone) is on this phone at the next launch, where every cold
/// launch read it whole again (21.75 MB in 84 requests for one 21.6 MB picture, 2026-12-13).
///
/// They share ``PreviewCopyCache``'s room, rules and folder: at most its `limitBytes` together
/// with the kept previews (512 MB) and `largestBytes` a file, the least recently shown leaving
/// first, kept per `scope` (the account and the Mac), emptied at sign-out.
public struct KeptAttachmentCopies: Sendable {
    public static let shared = KeptAttachmentCopies(cache: .shared)

    private let cache: PreviewCopyCache

    init(cache: PreviewCopyCache) {
        self.cache = cache
    }

    /// A store of its own under `root` (tests).
    public init(root: URL, limitBytes: Int64, largestBytes: Int64) {
        cache = PreviewCopyCache(root: root, limitBytes: limitBytes, largestBytes: largestBytes)
    }

    private static func path(_ hash: String) -> String { "attachment:\(hash.lowercased())" }

    /// Whether `hash`'s bytes are kept for `scope`.
    public func holds(scope: String, hash: String) -> Bool {
        cache.kept(scope: scope, path: Self.path(hash)) != nil
    }

    /// `hash`'s bytes kept for `scope`, shown now (the last to leave).
    public func data(scope: String, hash: String) -> Data? {
        guard let kept = cache.kept(scope: scope, path: Self.path(hash)), kept.tag == hash.lowercased() else { return nil }
        return cache.data(of: kept)
    }

    /// Keeps `data` for `scope`. The caller has checked that `hash` is its SHA-256.
    public func keep(_ data: Data, scope: String, hash: String) {
        cache.keep(scope: scope, path: Self.path(hash), tag: hash.lowercased(), data: data)
    }

    /// Forgets every kept file, the previews too (sign-out).
    public func clear() {
        cache.clear()
    }

    /// Bytes kept now, the previews too (tests).
    public var byteCount: Int64 { cache.byteCount }
}
