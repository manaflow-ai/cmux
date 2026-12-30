public import AppKit

/// Bounded `@MainActor` cache for menu-bar app icons and SF Symbols so opening the menu bar item
/// does not repeat LaunchServices `urlForApplication` + `icon(forFile:)` IPC on every click.
@MainActor public final class MenuBarIconCache {
    private struct AppKey: Hashable {
        let bundleID: String
        let side: CGFloat
    }

    private struct SymbolKey: Hashable {
        let name: String
        let label: String
        let pointSize: CGFloat
    }

    private static let defaultMaxEntries = 64
    private let maxEntries: Int
    private var appIcons: [AppKey: NSImage] = [:]
    private var appIconOrder: [AppKey] = []
    private var symbols: [SymbolKey: NSImage?] = [:]
    private var symbolOrder: [SymbolKey] = []
    private let resolveAppURL: (String) -> URL?
    private let loadIcon: (String) -> NSImage
    private(set) var symbolLookupCount = 0
    var appIconCount: Int { appIcons.count }
    var symbolCount: Int { symbols.count }

    public init(
        resolveAppURL: @escaping (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) },
        loadIcon: @escaping (String) -> NSImage = { NSWorkspace.shared.icon(forFile: $0) }
    ) {
        self.maxEntries = Self.defaultMaxEntries
        self.resolveAppURL = resolveAppURL
        self.loadIcon = loadIcon
    }

    init(
        maxEntries: Int,
        resolveAppURL: @escaping (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) },
        loadIcon: @escaping (String) -> NSImage = { NSWorkspace.shared.icon(forFile: $0) }
    ) {
        self.maxEntries = max(1, maxEntries)
        self.resolveAppURL = resolveAppURL
        self.loadIcon = loadIcon
    }

    public func appIcon(bundleID: String, side: CGFloat) -> NSImage? {
        let key = AppKey(bundleID: bundleID, side: side)
        if let cached = appIcons[key] { return cached }
        guard let url = resolveAppURL(bundleID) else { return nil }
        let icon = loadIcon(url.path)
        icon.size = NSSize(width: side, height: side)
        if appIconOrder.count >= maxEntries {
            let evicted = appIconOrder.removeFirst()
            appIcons.removeValue(forKey: evicted)
        }
        appIconOrder.append(key)
        appIcons[key] = icon
        return icon
    }

    public func symbol(name: String, label: String, pointSize: CGFloat) -> NSImage? {
        let key = SymbolKey(name: name, label: label, pointSize: pointSize)
        if let cached = symbols[key] { return cached }
        symbolLookupCount += 1
        let configuration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular, scale: .medium)
        let image = NSImage(systemSymbolName: name, accessibilityDescription: label)?.withSymbolConfiguration(configuration)
        image?.isTemplate = true
        if symbolOrder.count >= maxEntries {
            let evicted = symbolOrder.removeFirst()
            symbols.removeValue(forKey: evicted)
        }
        symbolOrder.append(key)
        symbols[key] = image
        return image
    }
}
