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

    private static let maxEntries = 64
    private var appIcons: [AppKey: NSImage?] = [:]
    private var symbols: [SymbolKey: NSImage?] = [:]
    private let resolveAppURL: (String) -> URL?
    private let loadIcon: (String) -> NSImage

    public init(
        resolveAppURL: @escaping (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) },
        loadIcon: @escaping (String) -> NSImage = { NSWorkspace.shared.icon(forFile: $0) }
    ) {
        self.resolveAppURL = resolveAppURL
        self.loadIcon = loadIcon
    }

    public func appIcon(bundleID: String, side: CGFloat) -> NSImage? {
        let key = AppKey(bundleID: bundleID, side: side)
        if let cached = appIcons[key] { return cached }
        let resolved: NSImage?
        if let url = resolveAppURL(bundleID) {
            let icon = loadIcon(url.path)
            icon.size = NSSize(width: side, height: side)
            resolved = icon
        } else {
            resolved = nil
        }
        if appIcons.count >= Self.maxEntries { appIcons.removeAll(keepingCapacity: true) }
        appIcons[key] = resolved
        return resolved
    }

    public func symbol(name: String, label: String, pointSize: CGFloat) -> NSImage? {
        let key = SymbolKey(name: name, label: label, pointSize: pointSize)
        if let cached = symbols[key] { return cached }
        let configuration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular, scale: .medium)
        let image = NSImage(systemSymbolName: name, accessibilityDescription: label)?.withSymbolConfiguration(configuration)
        image?.isTemplate = true
        if symbols.count >= Self.maxEntries { symbols.removeAll(keepingCapacity: true) }
        symbols[key] = image
        return image
    }
}
