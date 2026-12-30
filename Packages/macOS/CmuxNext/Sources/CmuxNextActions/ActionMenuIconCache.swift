import AppKit

/// Bounded instance-owned cache for configured template SF Symbols shown in context and profile menus.
///
/// Right-click context menus and the profile menu build 10–30 rows per open; each uncached
/// `NSImage(systemSymbolName:)?.withSymbolConfiguration(...)` lookup queries CoreUI's symbol catalog
/// on the main actor. Invalidates automatically if the menu font's point size changes and never caches
/// unresolved (`nil`) lookups.
@MainActor final class ActionMenuIconCache {
    static let maxEntries = 256
    /// The picture icons, which are read from files and need no lookup.
    let pictures = ActionMenuPictures()

    private struct Key: Hashable {
        let name: String
        let accessibilityDescription: String?
    }

    private let maxEntries: Int
    private var entries: [Key: NSImage] = [:]
    private var order: [Key] = []
    private var cachedPointSize: CGFloat = 0
    private var cachedConfiguration: NSImage.SymbolConfiguration?
    private(set) var lookupCount = 0
    var count: Int { entries.count }

    init(maxEntries: Int = ActionMenuIconCache.maxEntries) {
        self.maxEntries = max(1, maxEntries)
    }

    func symbol(
        named name: String,
        accessibilityDescription: String? = nil,
        pointSize: CGFloat = NSFont.menuFont(ofSize: 0).pointSize,
        lookup: @MainActor (String, String?, NSImage.SymbolConfiguration) -> NSImage? = ActionMenuIconCache.liveLookup
    ) -> NSImage? {
        if cachedPointSize != pointSize {
            entries.removeAll(keepingCapacity: true)
            order.removeAll(keepingCapacity: true)
            cachedPointSize = pointSize
            cachedConfiguration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular, scale: .medium)
        }
        let key = Key(name: name, accessibilityDescription: accessibilityDescription)
        if let cached = entries[key] { return cached }
        lookupCount += 1
        let configuration = cachedConfiguration
            ?? NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular, scale: .medium)
        guard let image = lookup(name, accessibilityDescription, configuration) else { return nil }
        image.isTemplate = true
        if order.count >= maxEntries {
            let evicted = order.removeFirst()
            entries.removeValue(forKey: evicted)
        }
        order.append(key)
        entries[key] = image
        return image
    }

    private static func liveLookup(
        _ name: String,
        _ accessibilityDescription: String?,
        _ configuration: NSImage.SymbolConfiguration
    ) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: accessibilityDescription)?
            .withSymbolConfiguration(configuration)
    }
}
