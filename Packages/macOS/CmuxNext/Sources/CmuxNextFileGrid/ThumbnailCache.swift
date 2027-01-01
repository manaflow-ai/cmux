public import CoreGraphics
public import Foundation

/// Thumbnails and movie lengths for grid tiles, made once and kept in a
/// bounded least-recently-used cache.
///
/// Keyed by path, modification date and size, so a rewritten file draws
/// again and an unchanged one never does. Concurrent asks for the same tile
/// share one render. Rendering runs in the injected generator, off the main
/// actor; only tiles a grid shows ask, so a folder of thousands of files
/// renders a screenful.
///
/// ```swift
/// let cache = ThumbnailCache(capacity: 600)
/// let image = await cache.thumbnail(for: item, side: 160, scale: 2)
/// ```
public actor ThumbnailCache {
    private struct Key: Hashable {
        var path: String
        var modified: Date
        var size: Int64
        var pixels: Int
    }

    private struct Entry {
        var image: CGImage?
        var used: UInt64
        var bytes: Int
    }

    private let generator: any ThumbnailGenerating
    private let capacity: Int
    private let maxBytes: Int
    private var images: [Key: Entry] = [:]
    private(set) var bytes = 0
    private var renders: [Key: Task<CGImage?, Never>] = [:]
    private var durations: [String: TimeInterval?] = [:]
    private var durationOrder: [String] = []
    private var durationHead = 0
    private var clock: UInt64 = 0
    /// How many renders the generator ran (tests read it; a cache hit adds nothing).
    public private(set) var renderCount = 0

    /// Makes a cache.
    ///
    /// - Parameters:
    ///   - capacity: thumbnails kept (default 600, about four screens of large tiles).
    ///   - maxBytes: pixel-byte ceiling for cached thumbnails (default 128 MiB).
    ///   - generator: what draws them (default Quick Look).
    public init(capacity: Int = 600, maxBytes: Int = 128 * 1024 * 1024, generator: any ThumbnailGenerating = QuickLookThumbnailGenerator()) {
        self.capacity = max(1, capacity)
        self.maxBytes = max(1, maxBytes)
        self.generator = generator
    }

    /// The tile picture for `item` at this size, rendered on first ask.
    ///
    /// - Parameters:
    ///   - item: the file.
    ///   - side: the tile's side in points.
    ///   - scale: the screen's backing scale.
    /// - Returns: the thumbnail, nil when the system cannot draw one (the grid shows the file's icon).
    public func thumbnail(for item: FileGridItem, side: CGFloat, scale: CGFloat) async -> CGImage? {
        let key = Key(path: item.id, modified: item.modified, size: item.size, pixels: Int((side * scale).rounded()))
        clock += 1
        if let entry = images[key] {
            images[key]?.used = clock
            return entry.image
        }
        if let pending = renders[key] { return await pending.value }
        let generator = generator
        let url = item.url
        let render = Task { await generator.thumbnail(for: url, side: side, scale: scale) }
        renders[key] = render
        renderCount += 1
        let image = await render.value
        renders[key] = nil
        clock += 1
        let entryBytes = image.map { $0.bytesPerRow * $0.height } ?? 0
        if let existing = images[key] { bytes -= existing.bytes }
        images[key] = Entry(image: image, used: clock, bytes: entryBytes)
        bytes += entryBytes
        evictIfNeeded(keeping: key)
        return image
    }

    /// The thumbnail already in the cache, without rendering (a tile's first frame).
    ///
    /// - Parameters:
    ///   - item: the file.
    ///   - side: the tile's side in points.
    ///   - scale: the screen's backing scale.
    public func cachedThumbnail(for item: FileGridItem, side: CGFloat, scale: CGFloat) -> CGImage? {
        images[Key(path: item.id, modified: item.modified, size: item.size, pixels: Int((side * scale).rounded()))]?.image
    }

    /// The movie length of `item`, read once per path and date.
    ///
    /// - Parameter item: a movie.
    /// - Returns: seconds, nil for a still or an unreadable movie.
    public func duration(for item: FileGridItem) async -> TimeInterval? {
        guard item.kind == .video else { return nil }
        let key = "\(item.id)\u{0}\(item.modified.timeIntervalSinceReferenceDate)"
        if let known = durations[key] { return known }
        let seconds = await generator.duration(for: item.url)
        let durationCap = max(1, capacity * 4)
        if durations[key] == nil {
            while durations.count >= durationCap, durationHead < durationOrder.count {
                durations.removeValue(forKey: durationOrder[durationHead])
                durationHead += 1
            }
            if durationHead >= durationCap {
                durationOrder.removeFirst(durationHead)
                durationHead = 0
            }
            durationOrder.append(key)
        }
        durations[key] = seconds
        return seconds
    }

    /// Drops every cached thumbnail (memory pressure).
    public func removeAll() {
        images.removeAll()
        bytes = 0
        durations.removeAll()
        durationOrder.removeAll()
        durationHead = 0
    }

    /// The number of thumbnails held.
    public var count: Int { images.count }

    private func evictIfNeeded(keeping newest: Key) {
        guard images.count > capacity || (bytes > maxBytes && images.count > 1) else { return }
        let ordered = images.filter { $0.key != newest }.sorted { $0.value.used < $1.value.used }.map(\.key)
        if images.count > capacity {
            // Drop the oldest eighth at once so a scroll does not evict one per render.
            let drop = max(1, images.count - capacity + capacity / 8)
            for key in ordered.prefix(drop) {
                if let removed = images.removeValue(forKey: key) { bytes -= removed.bytes }
            }
        }
        if bytes > maxBytes && images.count > 1 {
            // Evict down to 7/8 of maxBytes so subsequent scrolling tiles do not re-sort on every miss.
            let targetBytes = maxBytes - maxBytes / 8
            for key in ordered where images[key] != nil {
                if let removed = images.removeValue(forKey: key) { bytes -= removed.bytes }
                if bytes <= targetBytes || images.count <= 1 { break }
            }
        }
    }
}
