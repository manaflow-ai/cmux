import AppKit
import CmuxNextCompat

/// The LaunchServices answers of the link and path menus (``LinkMenu``), kept per key so a
/// right-click does not ask LaunchServices again on the main thread. Each right-click on a link
/// asked for every app that opens it, the default one, and an icon per app (up to 24), all
/// synchronously while the menu built: 100 ms to seconds while LaunchServices is cold, and once
/// more for every click of a burst. Now the first menu for a key asks (as before), clicks within
/// ``defaultTTL`` return the cached answer with zero LaunchServices work, and stale clicks show
/// the kept answer at once while one background refresh per key updates it for the next menu.
nonisolated final class LinkMenuAppCache: Sendable {
    static let shared = LinkMenuAppCache()
    static let defaultTTL: Duration = .seconds(30)

    private struct Entry {
        var apps: [URL]
        var refreshedAt: ContinuousClock.Instant
        var refreshing = false
    }

    private static let maxEntries = 128
    private static let maxIcons = 128
    private let entries = Mutex<[String: Entry]>([:])
    private let ttl: Duration
    private let now: @Sendable () -> ContinuousClock.Instant

    init(
        ttl: Duration = LinkMenuAppCache.defaultTTL,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        self.ttl = ttl
        self.now = now
    }

    /// The apps for `key`: the kept answer (and a background refresh once `ttl` elapses), else `compute()` now.
    func apps(for key: String, compute: @escaping @Sendable () -> [URL]) -> [URL] {
        enum Lookup {
            case fresh([URL])
            case stale([URL], refresh: Bool)
            case missing
        }

        let current = now()
        let lookup = entries.withLock { entries -> Lookup in
            guard var entry = entries[key] else { return .missing }
            if entry.refreshedAt.duration(to: current) < ttl {
                return .fresh(entry.apps)
            }
            let refresh = !entry.refreshing
            if refresh {
                entry.refreshing = true
                entries[key] = entry
            }
            return .stale(entry.apps, refresh: refresh)
        }
        switch lookup {
        case .missing:
            let apps = compute()
            let stamp = now()
            entries.withLock { map in
                if map[key] == nil, map.count >= Self.maxEntries { map.removeAll(keepingCapacity: true) }
                map[key] = Entry(apps: apps, refreshedAt: stamp)
            }
            return apps
        case let .fresh(apps):
            return apps
        case let .stale(apps, refresh):
            if refresh {
                // task-owner: one LaunchServices refresh per key at a time; it only updates this cache
                Task.detached(priority: .utility) { [self] in
                    let fresh = compute()
                    let stamp = now()
                    entries.withLock { map in
                        if map[key] == nil, map.count >= Self.maxEntries { map.removeAll(keepingCapacity: true) }
                        map[key] = Entry(apps: fresh, refreshedAt: stamp)
                    }
                }
            }
            return apps
        }
    }

    /// App icons by path (16 pt) and menu SF Symbols (template), cached once per process.
    @MainActor private static var icons: [String: NSImage] = [:]

    @MainActor static func icon(for app: URL) -> NSImage {
        if let icon = icons[app.path] { return icon }
        let icon = NSWorkspace.shared.icon(forFile: app.path)
        icon.size = NSSize(width: 16, height: 16)
        if icons.count >= Self.maxIcons { icons.removeAll(keepingCapacity: true) }
        icons[app.path] = icon
        return icon
    }

    @MainActor static func symbol(named name: String) -> NSImage? {
        let key = "\0symbol:" + name
        if let cached = icons[key] { return cached }
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        image.isTemplate = true
        if icons.count >= Self.maxIcons { icons.removeAll(keepingCapacity: true) }
        icons[key] = image
        return image
    }
}
