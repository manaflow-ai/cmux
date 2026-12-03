public import CoreGraphics
public import Foundation
import ImageIO

/// Every tab's last known picture, kept on disk so a hover card always has something real to show (Leo
/// 2026-11-22: "if the previews dont show up, what's the point?"). The live sources (a terminal's frame, a
/// page's leave picture, a page tab's picture) are memory only and empty after every relaunch, and a page
/// that was never on screen in this run had none: its card showed an empty frame with a globe.
///
/// A picture is kept when a tab stops being the one its pane shows (`TabPreviewSource.tabWillLeave`), before a
/// page hibernates, and whenever a hover pictures it live; a flat picture (a page that had not painted) never
/// replaces a real one. Each is one compressed file (JPEG, PNG when it has clear pixels) named by a hash of the
/// tab's key, in ``directory``; least recently written first out past ``capacityBytes``, and files older than
/// ``maxAge`` go when the store opens. No directory (tests): memory only.
///
/// ```swift
/// let store = TabSnapshotStore(directory: state.appending(path: "tab-snapshots"))
/// store.keep(picture, for: tab)        // encodes and writes off the main thread
/// store.has(tab)                       // synchronous: the card decides its layout from this
/// let image = await store.image(for: tab, maxPixelSize: size)
/// ```
@MainActor
public final class TabSnapshotStore {
    /// Where the pictures are kept; nil keeps them in memory only.
    public let directory: URL?
    /// Bytes on disk kept at most.
    public let capacityBytes: Int
    /// A picture older than this is dropped when the store opens (a tab closed long ago).
    public nonisolated static let maxAge: TimeInterval = 14 * 24 * 60 * 60
    /// The size a picture is kept at: the page picture size (covers the card and a drag ghost at 2x).
    public nonisolated static let pixelSize = PreviewImageCache.pagePixelSize

    private nonisolated struct Entry: Sendable {
        var bytes: Int
        var savedAt: Date
    }

    /// Kept pictures by file name.
    private var entries: [String: Entry] = [:]
    /// Recently read or written pictures, compressed (they decode when drawn).
    private let recent = PreviewImageCache(capacityBytes: 8 << 20)
    /// The image object last kept per key: the same picture handed again is not written again.
    private var lastKept: [String: ObjectIdentifier] = [:]
    /// Whether the folder's listing has been read (until then ``has(_:)`` knows only this run's pictures).
    public private(set) var isLoaded = false
    private var loadWaiters: [CheckedContinuation<Void, Never>] = []

    /// Opens the store at `directory` and reads its listing off the main thread.
    public init(directory: URL?, capacityBytes: Int = 64 << 20) {
        self.directory = directory
        self.capacityBytes = capacityBytes
        guard let directory else { isLoaded = true; return }
        // task-owner: none needed; reads one folder listing once and hands it back to the main actor
        Task.detached(priority: .utility) { [weak self] in
            let listing = Self.readListing(directory, now: Date())
            await self?.finishLoading(listing)
        }
    }

    /// Whether a picture of `key` is kept.
    public func has(_ key: String) -> Bool {
        entries[Self.fileName(key)] != nil || recent.image(for: Self.fileName(key)) != nil
    }

    /// The bytes the kept pictures take on disk.
    public var keptBytes: Int { entries.values.reduce(0) { $0 + $1.bytes } }

    /// When `key`'s picture was kept, if one is.
    public func savedAt(_ key: String) -> Date? { entries[Self.fileName(key)]?.savedAt }

    /// Resumes once the folder's listing is read (tests, and a hover in the first moments after launch).
    public func loaded() async {
        if isLoaded { return }
        await withCheckedContinuation { loadWaiters.append($0) }
    }

    /// Keeps `image` as `key`'s last picture, unless it is flat (nothing drawn) or the one kept already.
    /// Fitting, the flatness check, encoding and the write happen off the main thread.
    ///
    /// - Returns: The encode and write, for a caller that waits for it (tests); nil when nothing is written.
    @discardableResult
    public func keep(_ image: CGImage, for key: String) -> Task<Void, Never>? {
        let name = Self.fileName(key), id = ObjectIdentifier(image)
        guard lastKept[name] != id else { return nil }
        lastKept[name] = id
        let directory = directory
        // task-owner: the caller may await it; one encode and one write, landing back on the main actor
        return Task.detached(priority: .utility) { [weak self] in
            let fitted = PreviewImageCache.fitted(image, Self.pixelSize)
            guard ThumbnailStats.measured(fitted)?.isBlank != true,
                  let encoded = PreviewImageCache.compressed(fitted, quality: 0.8) else { return }
            if let directory {
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                guard (try? encoded.data.write(to: directory.appending(path: name), options: .atomic)) != nil else { return }
            }
            await self?.didKeep(name, image: encoded.image, bytes: encoded.data.count)
        }
    }

    /// `key`'s kept picture fitted to `maxPixelSize`, decoded off the main thread; nil when none is kept.
    public func image(for key: String, maxPixelSize: CGSize) async -> CGImage? {
        await loaded()
        let name = Self.fileName(key)
        if let image = recent.image(for: name) { return await PreviewImageCache.decoded(image, maxPixelSize) }
        guard entries[name] != nil, let directory else { return nil }
        let url = directory.appending(path: name)
        let read = await Task.detached(priority: .userInitiated) { () -> (CGImage, Int)? in
            guard let data = try? Data(contentsOf: url), let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
            else { return nil }
            return (image, data.count)
        }.value
        guard let (image, bytes) = read else {
            entries[name] = nil  // unreadable: forget it, so the card stops counting on it
            return nil
        }
        recent.insert(image, for: name, cost: bytes)
        return await PreviewImageCache.decoded(image, maxPixelSize)
    }

    /// Drops `key`'s picture.
    public func remove(_ key: String) {
        let name = Self.fileName(key)
        recent.remove(name)
        lastKept[name] = nil
        guard entries.removeValue(forKey: name) != nil, let directory else { return }
        let url = directory.appending(path: name)
        // task-owner: none needed; one unlink
        Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: url) }
    }

    /// The file name of `key`'s picture: a stable 16-hex hash (FNV-1a) of the key.
    nonisolated static func fileName(_ key: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in key.utf8 { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 }
        return String(format: "%016llx.snap", hash)
    }

    private func didKeep(_ name: String, image: CGImage, bytes: Int) {
        entries[name] = Entry(bytes: bytes, savedAt: Date())
        recent.insert(image, for: name, cost: bytes)
        trim()
    }

    private func finishLoading(_ listing: [String: Entry]) {
        // A picture kept in this run before the listing landed is newer than the file it read.
        entries = listing.merging(entries) { _, kept in kept }
        isLoaded = true
        trim()
        let waiters = loadWaiters
        loadWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// Oldest first out until the kept bytes fit.
    private func trim() {
        var total = keptBytes
        guard total > capacityBytes else { return }
        for (name, entry) in entries.sorted(by: { $0.value.savedAt < $1.value.savedAt }) {
            guard total > capacityBytes else { break }
            total -= entry.bytes
            entries[name] = nil
            recent.remove(name)
            if let directory {
                let url = directory.appending(path: name)
                // task-owner: none needed; one unlink
                Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: url) }
            }
        }
    }

    /// The pictures in `directory`, dropping files older than ``maxAge``. Runs off the main thread.
    private nonisolated static func readListing(_ directory: URL, now: Date) -> [String: Entry] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) else { return [:] }
        var listing: [String: Entry] = [:]
        for url in urls where url.pathExtension == "snap" {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), let size = values.fileSize,
                  let date = values.contentModificationDate else { continue }
            if now.timeIntervalSince(date) > maxAge {
                try? FileManager.default.removeItem(at: url)
                continue
            }
            listing[url.lastPathComponent] = Entry(bytes: size, savedAt: date)
        }
        return listing
    }
}
