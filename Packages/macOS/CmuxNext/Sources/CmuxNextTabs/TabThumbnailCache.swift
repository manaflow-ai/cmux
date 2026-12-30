import CoreGraphics

/// Hover card thumbnails of recently hovered tabs (R131): a retarget to a
/// tab seen before shows its thumbnail at once. Least recently used goes
/// first, bounded by count and by decoded bytes; closed tabs leave at the
/// next hover and memory pressure empties it.
struct TabThumbnailCache {
    private struct Entry {
        var image: CGImage
        var bytes: Int
        var prev: TabID?
        var next: TabID?
    }

    let maxCount: Int
    let maxBytes: Int
    private var entries: [TabID: Entry] = [:]
    /// Least recently used tab.
    private var head: TabID?
    /// Most recently used tab.
    private var tail: TabID?
    private(set) var bytes = 0

    init(maxCount: Int = 24, maxBytes: Int = 48 << 20) {
        self.maxCount = maxCount
        self.maxBytes = maxBytes
    }

    var count: Int { entries.count }

    /// The image for `tab`, now the most recently used.
    mutating func image(for tab: TabID) -> CGImage? {
        guard let entry = entries[tab] else { return nil }
        moveToTail(tab)
        return entry.image
    }

    mutating func insert(_ image: CGImage, for tab: TabID) {
        let entryBytes = Self.size(of: image)
        if var existing = entries[tab] {
            bytes += entryBytes - existing.bytes
            existing.image = image
            existing.bytes = entryBytes
            entries[tab] = existing
            moveToTail(tab)
        } else {
            appendTail(tab, image: image, bytes: entryBytes)
            bytes += entryBytes
        }
        while let oldest = head, entries.count > maxCount || (bytes > maxBytes && entries.count > 1) {
            remove(oldest)
        }
    }

    mutating func remove(_ tab: TabID) {
        guard let removed = entries.removeValue(forKey: tab) else { return }
        bytes -= removed.bytes
        unlink(removed)
    }

    /// Drops every tab not in `tabs` (closed tabs).
    mutating func keep(only tabs: Set<TabID>) {
        var cursor = head
        while let tab = cursor {
            let next = entries[tab]?.next
            if !tabs.contains(tab) { remove(tab) }
            cursor = next
        }
    }

    mutating func removeAll() {
        entries.removeAll()
        head = nil
        tail = nil
        bytes = 0
    }

    private mutating func moveToTail(_ tab: TabID) {
        guard tail != tab, let entry = entries[tab] else { return }
        unlink(entry)
        appendTail(tab, image: entry.image, bytes: entry.bytes)
    }

    private mutating func unlink(_ entry: Entry) {
        if let prev = entry.prev {
            entries[prev]?.next = entry.next
        } else {
            head = entry.next
        }
        if let next = entry.next {
            entries[next]?.prev = entry.prev
        } else {
            tail = entry.prev
        }
    }

    private mutating func appendTail(_ tab: TabID, image: CGImage, bytes entryBytes: Int) {
        let oldTail = tail
        entries[tab] = Entry(image: image, bytes: entryBytes, prev: oldTail, next: nil)
        if let oldTail {
            entries[oldTail]?.next = tab
        } else {
            head = tab
        }
        tail = tab
    }

    static func size(of image: CGImage) -> Int { image.bytesPerRow * image.height }
}
