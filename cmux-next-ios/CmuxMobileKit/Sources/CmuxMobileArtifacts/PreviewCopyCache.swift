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
    private let lock = NSLock()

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

    /// Keeps the finished read at `file` as `path`'s copy for `scope`. Best effort: a copy that
    /// cannot be kept costs the next open a read, nothing else.
    func keep(scope: String, path: String, size: Int64, tag: String, from file: URL) {
        guard !tag.isEmpty, size > 0, size <= largestBytes else { return }
        lock.withLock {
            let folder = folder(scope: scope, path: path)
            try? FileManager.default.removeItem(at: folder)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: file, to: folder.appendingPathComponent("data"))
                // The record goes last: a copy without one is not a kept copy.
                try JSONEncoder().encode(Record(size: size, tag: tag))
                    .write(to: folder.appendingPathComponent("record.json"), options: .atomic)
            } catch {
                try? FileManager.default.removeItem(at: folder)
                return
            }
            trim()
        }
    }

    /// Removes the least recently opened copies while the whole is over `limitBytes`.
    private func trim() {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let folders = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: keys) else { return }
        var copies: [(folder: URL, opened: Date, bytes: Int64)] = folders.map { folder in
            let opened = (try? folder.resourceValues(forKeys: Set(keys)))?.contentModificationDate ?? .distantPast
            let size = (try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent("data").path))?[.size] as? NSNumber
            return (folder, opened, size?.int64Value ?? 0)
        }
        copies.sort { $0.opened < $1.opened }
        var total = copies.reduce(0) { $0 + $1.bytes }
        for copy in copies where total > limitBytes {
            try? FileManager.default.removeItem(at: copy.folder)
            total -= copy.bytes
        }
    }

    /// Forgets every copy (sign-out: another account must not find them).
    func clear() {
        lock.withLock { try? FileManager.default.removeItem(at: root) }
    }
}
