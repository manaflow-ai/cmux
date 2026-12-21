import CoreGraphics

/// Hover card thumbnails of recently hovered tabs (R131): a retarget to a
/// tab seen before shows its thumbnail at once. Least recently used goes
/// first, bounded by count and by decoded bytes; closed tabs leave at the
/// next hover and memory pressure empties it.
struct TabThumbnailCache {
    let maxCount: Int
    let maxBytes: Int
    private var entries: [TabID: CGImage] = [:]
    /// The pixel size last requested for each cached tab: if a card widens or moves to a higher-DPI screen,
    /// `needsUpgrade(for:targetPixelSize:)` triggers a crisp Retina refresh while keeping the current picture shown.
    private var requestedSizes: [TabID: CGSize] = [:]
    /// Least recently used first.
    private var order: [TabID] = []
    private(set) var bytes = 0

    init(maxCount: Int = 24, maxBytes: Int = 48 << 20) {
        self.maxCount = maxCount
        self.maxBytes = maxBytes
    }

    var count: Int { entries.count }

    /// The image for `tab`, now the most recently used.
    mutating func image(for tab: TabID) -> CGImage? {
        guard let image = entries[tab] else { return nil }
        touch(tab)
        return image
    }

    /// True when `tab` has no cached thumbnail or its cached thumbnail was requested for a smaller pixel target.
    func needsUpgrade(for tab: TabID, targetPixelSize: CGSize) -> Bool {
        guard entries[tab] != nil else { return true }
        guard let requested = requestedSizes[tab] else { return false }
        return targetPixelSize.width > requested.width + 0.5 || targetPixelSize.height > requested.height + 0.5
    }

    mutating func insert(_ image: CGImage, for tab: TabID, requestedSize: CGSize? = nil) {
        remove(tab)
        entries[tab] = image
        if let requestedSize { requestedSizes[tab] = requestedSize }
        order.append(tab)
        bytes += Self.size(of: image)
        while let oldest = order.first, entries.count > maxCount || (bytes > maxBytes && entries.count > 1) {
            remove(oldest)
        }
    }

    mutating func remove(_ tab: TabID) {
        guard let image = entries.removeValue(forKey: tab) else { return }
        requestedSizes.removeValue(forKey: tab)
        bytes -= Self.size(of: image)
        order.removeAll { $0 == tab }
    }

    /// Drops every tab not in `tabs` (closed tabs).
    mutating func keep(only tabs: Set<TabID>) {
        for tab in Array(entries.keys) where !tabs.contains(tab) { remove(tab) }
    }

    mutating func removeAll() {
        entries.removeAll()
        requestedSizes.removeAll()
        order.removeAll()
        bytes = 0
    }

    private mutating func touch(_ tab: TabID) {
        order.removeAll { $0 == tab }
        order.append(tab)
    }

    static func size(of image: CGImage) -> Int { image.bytesPerRow * image.height }
}
