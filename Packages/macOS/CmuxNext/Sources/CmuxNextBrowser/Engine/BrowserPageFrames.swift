import CmuxNextCompat
import CmuxNextDesign
package import CmuxNextWakeups
package import CoreGraphics
package import Foundation
import ImageIO
import os

/// Browser tabs' last pictures on disk, so the phones' tab overview has a picture of a tab whose page is not made
/// since the relaunch (``lastPicture(_:)``). A restored tab's pane never shows one over its page: it shows the page
/// background until the page paints, as Chrome does (cmux#57419; a picture of another pane size or display drew the
/// loading page blurry and at the wrong size).
///
/// A picture is written when the app pictures a page anyway (its leave picture) and at quit for the pages on screen, as terminals keep their frames (`TerminalLaunchFrames`, the same file names:
/// `LaunchFrameFiles`). The folder holds at most ``capacity`` bytes, least recently written out first; a closed tab's
/// file goes with it, and an incognito page's is never written (the cache asks before it saves).
///
/// The launch indexes the folder's keys (directory metadata only, within ``capacity``) off the main thread
/// (``prefetch(on:)``) without holding the files' bytes in memory; ``lastPicture(_:)`` reads a requested tab's
/// picture on demand off the main thread.
package final class BrowserPageFrames {
    /// The folder of the pictures in the app's state directory (beside the terminals' frames).
    package static let directoryName = "browser-page-frames"
    /// The folder's budget (a page picture at 2x is about 0.2 to 1.5 MB as JPEG, as for `HibernationSnapshots`).
    package nonisolated static let capacity = 64 << 20
    /// A larger picture is not written or read.
    nonisolated static let maximumBytes = 8 << 20
    /// JPEG quality of an opaque picture (`LaunchFrameFiles.encoded`).
    nonisolated static let jpegQuality = 0.8
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "browser.page-frames")

    package let directory: URL?
    package let capacity: Int
    private var work: BackgroundWork?
    /// Keys indexed from the last run's folder within ``capacity`` that have not been overwritten or removed in this run.
    private var priorKeys: Set<String> = []
    /// True once ``prefetch(on:)`` finished indexing the folder (or there is no folder).
    private var prefetched = false
    /// Set at quit before its own writes: no write or removal posted earlier lands after them.
    private let stopped = StopFlag()
    /// The tabs with a picture in the folder: the last run's the launch indexed, and each saved in this run (handed out
    /// or not). The phones' tab overview sends each one's picture (``lastPicture(_:)``) for a tab whose page is not
    /// made since the relaunch or was hibernated, so its card is never empty.
    package private(set) var keys: Set<String> = []

    package init(directory: URL?, capacity: Int = capacity) {
        self.directory = directory
        self.capacity = capacity
    }

    /// The pictures kept in `state`, the app's state directory (beside the terminals' frames).
    package convenience init(beside state: URL?) {
        self.init(directory: state?.appending(path: Self.directoryName, directoryHint: .isDirectory))
    }

    /// The pixels per point (1 to 3) of `image` drawn `width` points wide; 2 when the width is unknown.
    package static func scale(of image: CGImage, width: CGFloat) -> Int {
        width > 0 ? min(3, max(1, Int((CGFloat(image.width) / width).rounded()))) : 2
    }

    /// Indexes the last run's picture keys on `work`'s files lane without loading file bytes into RAM; a later call does nothing.
    /// - Returns: A task that ends once the folder's keys are indexed (tests await it).
    @discardableResult
    package func prefetch(on work: BackgroundWork) -> Task<Void, Never> {
        guard self.work == nil else { return Task {} }
        self.work = work
        guard let directory else { prefetched = true; return Task {} }
        let capacity = capacity
        return Task { [weak self] in
            let indexed = (try? await work.run(.userVisible, mayBlock: .files) { Self.indexedKeys(in: directory, capacity: capacity) }) ?? []
            guard let self else { return }
            // A picture saved or removed in this run meanwhile is newer than the index.
            let removed = removedDuringRead
            let savedNow = savedDuringRead
            removedDuringRead = []
            savedDuringRead = []
            prefetched = true
            let surviving = indexed.subtracting(removed)
            priorKeys = surviving.subtracting(savedNow)
            keys.formUnion(surviving)
        }
    }

    /// Tabs removed before the launch index ended: each is excluded from the indexed keys.
    private var removedDuringRead: Set<String> = []
    /// Tabs saved before the launch index ended: each belongs to this run rather than the last run.
    private var savedDuringRead: Set<String> = []

    /// Whether `key` has a picture from the last run that this run has not replaced or removed.
    package func hasPicture(_ key: String) -> Bool { priorKeys.contains(key) }

    /// `key`'s last picture, read and decoded on demand off the main thread; nil when it has none.
    /// For the phones' tab overview and hover cards, which need a picture of a tab whose page has none to give
    /// (not made since the relaunch, or its pictures in memory went).
    package func lastPicture(_ key: String) async -> CGImage? {
        guard keys.contains(key), let directory, let work, LaunchFrameFiles.isFileSafe(key) else { return nil }
        return try? await work.run(.bestEffort, mayBlock: .files) {
            Self.read(key, in: directory).flatMap(Self.image)
        }
    }

    private nonisolated static func image(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// Writes `image` as `key`'s picture (off the main thread), replacing its last one and keeping the folder in its
    /// budget. A picture of this run supersedes the last run's index entry.
    package func save(_ image: CGImage, for key: String, scale: Int = 2) {
        guard let directory, let work, LaunchFrameFiles.isFileSafe(key), !stopped.isSet else { return }
        priorKeys.remove(key)
        keys.insert(key)
        if !prefetched {
            removedDuringRead.remove(key)
            savedDuringRead.insert(key)
        }
        let capacity = capacity, stopped = stopped
        work.post(.bestEffort, mayBlock: .files) {
            guard let data = Self.encoded(image), !stopped.isSet else { return }
            Self.write(data, key: key, scale: scale, to: directory, capacity: capacity)
        }
    }

    /// `key`'s tab closed: its picture goes (none after a quit began: its tabs close, and reopen at the next launch).
    package func remove(_ key: String) {
        guard let directory, let work, !stopped.isSet else { return }
        priorKeys.remove(key)
        keys.remove(key)
        if !prefetched {
            savedDuringRead.remove(key)
            removedDuringRead.insert(key)
        }
        let stopped = stopped
        work.post(.bestEffort, mayBlock: .files) {
            guard !stopped.isSet else { return }
            Self.removeAll(of: key, in: directory)
        }
    }

    /// The quit: every write and removal posted before stops here; `images` (the pages on screen) are encoded
    /// concurrently off the main thread and written within the folder's capacity.
    package func saveForQuit(_ images: [String: (image: CGImage, scale: Int)]) async {
        stopped.set()
        guard let directory, let work else { return }
        let safe = images.filter { LaunchFrameFiles.isFileSafe($0.key) }
        guard !safe.isEmpty else {
            logger.notice("quit: 0 page pictures written")
            return
        }
        let capacity = capacity
        let encoded: [(key: String, scale: Int, data: Data)]
        if safe.count == 1, let only = safe.first {
            let image = only.value.image, scale = only.value.scale, key = only.key
            let data = try? await work.run(.userBlocking, mayBlock: .cpu) { Self.encoded(image) }
            encoded = data.map { [(key, scale, $0)] } ?? []
        } else {
            encoded = await withTaskGroup(of: (String, Int, Data)?.self) { group in
                for (key, picture) in safe {
                    let image = picture.image, scale = picture.scale
                    group.addTask {
                        guard let data = try? await work.run(.userBlocking, mayBlock: .cpu, { Self.encoded(image) }) else { return nil }
                        return (key, scale, data)
                    }
                }
                var ready: [(String, Int, Data)] = []
                for await item in group {
                    if let item { ready.append(item) }
                }
                return ready
            }
        }
        if !encoded.isEmpty {
            _ = try? await work.run(.userBlocking, mayBlock: .files) {
                for item in encoded {
                    Self.write(item.data, key: item.key, scale: item.scale, to: directory, capacity: capacity)
                }
            }
        }
        logger.notice("quit: \(images.count) page pictures written")
    }

    // MARK: Files

    package nonisolated static func encoded(_ image: CGImage) -> Data? {
        LaunchFrameFiles.encoded(image, jpegQuality: jpegQuality, maximumBytes: maximumBytes)
    }

    /// Tab keys of the newest saved pictures in `directory` that fit within `capacity` bytes, without reading file contents.
    package nonisolated static func indexedKeys(in directory: URL, capacity: Int) -> Set<String> {
        var found: Set<String> = []
        var total = 0
        for file in files(in: directory) where !found.contains(file.key) {
            guard file.size > 0, total + file.size <= capacity, file.size <= maximumBytes else { continue }
            found.insert(file.key)
            total += file.size
        }
        return found
    }

    /// Every saved picture's bytes in `directory`, newest first, until `capacity` bytes.
    package nonisolated static func readAll(in directory: URL, capacity: Int) -> [String: Data] {
        var pictures: [String: Data] = [:]
        var total = 0
        for file in files(in: directory) where pictures[file.key] == nil {
            guard total + file.size <= capacity, file.size <= maximumBytes,
                  let data = try? Data(blockingContentsOf: directory.appending(path: file.name)) else { continue }
            pictures[file.key] = data
            total += data.count
        }
        return pictures
    }

    /// The bytes of `key`'s newest picture file in `directory`; nil when it has none or it is too large.
    package nonisolated static func read(_ key: String, in directory: URL) -> Data? {
        guard let file = files(in: directory).first(where: { $0.key == key }), file.size <= maximumBytes else { return nil }
        return try? Data(blockingContentsOf: directory.appending(path: file.name))
    }

    /// Writes `key`'s picture, removes its others, then the least recently written pictures past `capacity`.
    package nonisolated static func write(_ data: Data, key: String, scale: Int, to directory: URL, capacity: Int) {
        let manager = FileManager.checked
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let name = LaunchFrameFiles.name(key, scale: scale), url = directory.appending(path: name)
        guard (try? data.blockingWrite(to: url, options: [.atomic])) != nil else { return }
        try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        var total = 0
        for file in files(in: directory) {
            if file.name == name { total += file.size; continue }
            if file.key == key || total + file.size > capacity {
                try? manager.removeItem(at: directory.appending(path: file.name))
            } else {
                total += file.size
            }
        }
    }

    package nonisolated static func removeAll(of key: String, in directory: URL) {
        let manager = FileManager.checked
        for file in files(in: directory) where file.key == key {
            try? manager.removeItem(at: directory.appending(path: file.name))
        }
    }

    /// The saved pictures in `directory`, newest first.
    package nonisolated static func files(in directory: URL) -> [(name: String, key: String, size: Int)] {
        let names = (try? FileManager.checked.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.compactMap { name -> (name: String, key: String, size: Int, date: Date)? in
            guard let key = LaunchFrameFiles.owner(of: name), LaunchFrameFiles.isFileSafe(key),
                  let values = try? directory.appending(path: name).blockingResourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            else { return nil }
            return (name, key, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }
        .sorted { $0.date != $1.date ? $0.date > $1.date : $0.name < $1.name }
        .map { ($0.name, $0.key, $0.size) }
    }
}

/// Set once, read from any thread: shared by the store and the writes it posts (a `Mutex` cannot be captured).
private nonisolated final class StopFlag: Sendable {
    // carve-out justification: a set-once flag read by writes on BackgroundWork threads; no actor can be read synchronously there.
    private let value = Mutex(false)
    var isSet: Bool { value.withLock { $0 } }
    func set() { value.withLock { $0 = true } }
}
