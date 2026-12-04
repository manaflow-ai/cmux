import AppKit
public import CmuxNextBrowser
import CmuxNextCompat
public import CmuxNextTabs
import CmuxNextWakeups
public import CoreGraphics
import CryptoKit
public import Foundation
import ImageIO
public import Observation

/// The last good favicon of each site origin (`https://host[:port]`) per browser profile, in memory and on disk, so
/// a browser tab never goes back to the globe once its site's icon was known (Leo 2026-11-22: "why do the favicons
/// keep turning into globes after stuff?"). A tab's own icon address goes nil or loads again after an in-site
/// navigation, a reload, a fetch failure, a hibernate and wake, a pane move, a relaunch or an update with a cold
/// memory cache; each of those showed the globe until the new icon arrived. A reader asks here when its fresh read
/// is nil and keeps showing what the origin last had; the origin's own new icon replaces it, a different origin with
/// no icon yet has none (the globe), and an incognito profile's icons are never written to disk.
///
/// A read answers from memory at once and touches no file: a miss starts that origin's one disk read off the main
/// thread (naming its file hashes the origin, there too) and answers nil. Reading a miss inside an observed scope
/// observes that origin's own cell, and the scopes that asked for an origin map again with its icon, and no other (a
/// cold start with 1,100 sidebar rows mapped each row once per landed origin), when an icon for it comes into memory,
/// whatever put it there (``wake(_:)``): the disk read that lands, or a fresh icon kept for another tab of the origin.
/// ``keep(_:origin:profile:persist:)`` writes nothing observed in its own turn (a read path calls it, and no other scope
/// may map again in the middle of an update): its wake runs on the next turn.
@MainActor
@Observable
public final class OriginFaviconKeeper {
    nonisolated struct Key: Hashable, Sendable {
        var profile: BrowserProfileID
        var origin: String
    }

    /// Counts disk reads that landed an icon (unobserved by reads: each reader observes its origin's ``landed`` cell).
    public private(set) var revision = 0
    /// One cell per origin a read missed, until an icon for it comes into memory (``wake(_:)``).
    @ObservationIgnored private let landed = ObservedMap<Key, Bool>()
    /// Reads one stored icon file; runs off the main thread (tests count it).
    @ObservationIgnored private let readFile: @Sendable (URL) -> CGImage?
    /// The disk read of each origin in flight (one at a time per origin; tests wait on them).
    @ObservationIgnored private var loading: [Key: Task<Void, Never>] = [:]
    @ObservationIgnored private var memory = LRUCache<Key, TabImage>(capacity: 512)
    /// Origins whose disk file was already asked for (a miss included): one read each per launch.
    @ObservationIgnored private var asked: Set<Key> = []
    /// What was last written to disk per key, so an unchanged icon is not rewritten.
    @ObservationIgnored private var written = LRUCache<Key, TabImage>(capacity: 512)
    /// The file each origin's icon is written to, named once per origin (naming hashes the origin): a keep that flips
    /// the icon at render rate costs no hash.
    @ObservationIgnored private var files = LRUCache<Key, URL>(capacity: 512)
    @ObservationIgnored private let directory: URL?
    /// Runs when a disk read lands an icon (the store moves its own ``TabFaviconStore/revision``).
    @ObservationIgnored var onLoaded: @MainActor () -> Void
    /// Writes the icons: one serial queue, the newest icon per origin once per ``persistWindow``, an
    /// icon whose bytes are already on disk not again (``PersistedFavicons``).
    @ObservationIgnored private let writer: CoalescingFileWriter
    @ObservationIgnored private let persisted: PersistedFavicons

    /// How long a kept icon waits for a newer one of its origin before it is written. Two tabs of
    /// one site with different icons (GitHub's PR pages: open, merged, checks running) each keep
    /// theirs at every read, so the origin's icon flips at render rate; each flip was a detached
    /// task encoding a PNG and writing it atomically, and on a Mac at 100% CPU (cmux#74402) a
    /// dozen of them held the cooperative pool's threads in `rename` and `mkdir`. Now a flip
    /// costs a dictionary update, and the disk sees the origin's newest icon once a window.
    public nonisolated static let persistWindow: TimeInterval = 5

    /// - Parameters:
    ///   - directory: where icons persist (one folder per profile); nil keeps them in memory only.
    ///   - persistWindow: how long a kept icon waits for a newer one before it is written (tests: short).
    ///   - onLoaded: called after a disk read landed an icon.
    ///   - readFile: reads one stored icon file, off the main thread; nil: the image file reader.
    public init(directory: URL?, persistWindow: TimeInterval = OriginFaviconKeeper.persistWindow,
                onLoaded: @escaping @MainActor () -> Void = {}, readFile: (@Sendable (URL) -> CGImage?)? = nil) {
        self.directory = directory
        self.onLoaded = onLoaded
        self.readFile = readFile ?? { Self.read($0) }
        let persisted = PersistedFavicons()
        self.persisted = persisted
        // A write that failed is tried again by the next keep of those bytes.
        writer = CoalescingFileWriter(window: persistWindow) { url, error in
            if !(error is PersistedFavicons.Unchanged) { persisted.forget(url) }
        }
    }

    /// Icon files written so far (tests, measurement).
    var diskWrites: Int { writer.diskWrites }

    /// The icon `origin` last had for `profile`, or nil. A miss asks the disk once (off the main thread) and observes
    /// this origin's cell alone.
    public func kept(origin: String, profile: BrowserProfileID) -> TabImage? {
        let key = Key(profile: profile, origin: origin)
        if let image = memory.peek(key) { return image }
        _ = landed[key]
        guard directory != nil else { return nil } // nothing on disk to land; a kept fresh icon still wakes the reader
        loadFromDisk(key)
        return nil
    }

    /// Waits for every disk read in flight, then for every icon kept before this call to be on disk (tests).
    func settled() async {
        while let task = loading.values.first { await task.value }
        await writer.settled()
    }

    /// Remembers `image` as `origin`'s icon for `profile`; written to disk when `persist` (never for an incognito tab).
    /// A read path calls it per row: two pages of one origin with different icons (a code host's per-status icons)
    /// alternate here on every pass, so a flip costs a cache update and a hand-off to the writer, which encodes on its
    /// own queue and writes only the origin's newest icon once per ``persistWindow``.
    public func keep(_ image: TabImage, origin: String, profile: BrowserProfileID, persist: Bool) {
        let key = Key(profile: profile, origin: origin)
        if memory.peek(key) !== image {
            let missed = memory.peek(key) == nil
            memory.set(image, for: key)
            asked.insert(key)
            // A reader that missed this origin (its disk read in flight, or done with no file) shows it now.
            if missed { MainDelivery().later { [weak self] in self?.wake(key) } }
        }
        guard persist, let directory, written.peek(key) !== image else { return }
        written.set(image, for: key)
        let file = files.peek(key) ?? Self.file(in: directory, profile: key.profile, origin: key.origin)
        files.set(file, for: key)
        let cgImage = image.cgImage
        let persisted = persisted
        // Encoded on the writer's queue, and only the newest icon of the window.
        writer.save(to: file) { try persisted.png(of: cgImage, for: file) }
    }

    /// Starts `key`'s one disk read: asked once per launch (an origin with no file is not asked again), its file named
    /// and read off the main thread. The icon lands on the main actor unless a fresh one was kept meanwhile (the newer
    /// icon wins), and wakes only the readers of `key`'s cell.
    private func loadFromDisk(_ key: Key) {
        // Asked first: a miss repeats on every read of an origin with no icon yet.
        guard let directory, asked.insert(key).inserted else { return }
        let readFile = readFile
        loading[key] = Task { [weak self] in
            let loaded = await Task.detached(priority: .utility) {
                readFile(Self.file(in: directory, profile: key.profile, origin: key.origin))
            }.value
            guard let self else { return }
            self.loading[key] = nil
            // A fresh icon kept meanwhile wins, and its keep wakes the readers.
            guard let loaded, self.memory.peek(key) == nil else { return }
            let image = TabImage(loaded)
            self.memory.set(image, for: key)
            self.written.set(image, for: key)
            self.wake(key)
            self.revision += 1
            self.onLoaded()
        }
    }

    /// An icon for `key` came into memory: wakes the readers that missed it (they read memory again), then drops the
    /// cell, so the map holds only origins a reader waits for.
    private func wake(_ key: Key) {
        landed[key] = true
        landed[key] = nil
    }

    /// The file `origin`'s icon for `profile` persists in under `directory`.
    nonisolated static func file(in directory: URL, profile: BrowserProfileID, origin: String) -> URL {
        // Hex without `String(format:)` per byte (a format parse each: most of this function's time in a profile).
        let name = SHA256.hash(data: Data(origin.utf8)).map { byte -> String in (byte < 16 ? "0" : "") + String(byte, radix: 16) }.joined()
        return directory.appending(path: profile.rawValue.uuidString, directoryHint: .isDirectory)
            .appending(path: name + ".png", directoryHint: .notDirectory)
    }

    private nonisolated static func read(_ file: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}

/// The one rule every reader of a page's favicon follows: the fresh icon when there is one (and it becomes the
/// origin's kept icon), else the origin's last good icon, else nil (the globe) for an origin that never had one.
extension OriginFaviconKeeper {
    /// `https://host[:port]` of `page`, the key a site's icon is kept under (nil for an address without a host).
    public nonisolated static func origin(of page: URL?) -> String? {
        guard let page, let scheme = page.scheme?.lowercased(), let host = page.host()?.lowercased(), !host.isEmpty else { return nil }
        return "\(scheme)://\(host)" + (page.port.map { ":\($0)" } ?? "")
    }

    /// ``face(fresh:origin:profile:persist:keeps:)`` for the page at `page`.
    public func face(fresh: TabImage?, page: URL?, profile: BrowserProfileID, persist: Bool, keeps: Bool = true) -> TabImage? {
        face(fresh: fresh, origin: Self.origin(of: page), profile: profile, persist: persist, keeps: keeps)
    }

    /// `keeps` off while the page's address and its icon may belong to different documents (a navigation not committed
    /// yet: the address is the new site's, the icon still the old one's), so one origin's icon is never kept for another.
    public func face(fresh: TabImage?, origin: String?, profile: BrowserProfileID, persist: Bool, keeps: Bool = true) -> TabImage? {
        guard let origin else { return fresh }
        if let fresh {
            if keeps { keep(fresh, origin: origin, profile: profile, persist: persist) }
            return fresh
        }
        return kept(origin: origin, profile: profile)
    }

    /// Whether `tab`'s address and icon belong to one committed document (the icon may be kept for its origin).
    public static func keeps(_ tab: (any BrowserTab)?) -> Bool {
        guard let tab else { return true }
        switch tab.state.phase {
        case .committed, .finished: return true
        case .idle, .provisional, .failed: return false
        }
    }
}
