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

    private struct Store {
        var map: [String: Entry] = [:]
        var order: [String] = []

        mutating func insert(_ entry: Entry, for key: String, maxEntries: Int) {
            if map[key] == nil {
                if order.count >= maxEntries {
                    let evicted = order.removeFirst()
                    map.removeValue(forKey: evicted)
                }
                order.append(key)
            }
            map[key] = entry
        }
    }

    @MainActor final class IconStore {
        private let maxIcons: Int
        private var icons: [String: NSImage] = [:]
        private var order: [String] = []
        private(set) var missCount = 0
        var count: Int { icons.count }

        nonisolated init(maxIcons: Int = 128) {
            self.maxIcons = max(1, maxIcons)
        }

        func resolve(key: String, make: () -> NSImage?) -> NSImage? {
            if let cached = icons[key] { return cached }
            missCount += 1
            guard let image = make() else { return nil }
            if order.count >= maxIcons {
                let evicted = order.removeFirst()
                icons.removeValue(forKey: evicted)
            }
            order.append(key)
            icons[key] = image
            return image
        }
    }

    private let maxEntries: Int
    private let entries = Mutex<Store>(Store())
    private let ttl: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    let iconStore: IconStore
    var entryCount: Int { entries.withLock { $0.map.count } }

    init(
        ttl: Duration = LinkMenuAppCache.defaultTTL,
        maxEntries: Int = 128,
        maxIcons: Int = 128,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        self.ttl = ttl
        self.maxEntries = max(1, maxEntries)
        self.iconStore = IconStore(maxIcons: maxIcons)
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
        let lookup = entries.withLock { store -> Lookup in
            guard var entry = store.map[key] else { return .missing }
            if entry.refreshedAt.duration(to: current) < ttl {
                return .fresh(entry.apps)
            }
            let refresh = !entry.refreshing
            if refresh {
                entry.refreshing = true
                store.map[key] = entry
            }
            return .stale(entry.apps, refresh: refresh)
        }
        switch lookup {
        case .missing:
            let apps = compute()
            let stamp = now()
            entries.withLock { store in
                store.insert(Entry(apps: apps, refreshedAt: stamp), for: key, maxEntries: maxEntries)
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
                    entries.withLock { store in
                        store.insert(Entry(apps: fresh, refreshedAt: stamp), for: key, maxEntries: maxEntries)
                    }
                }
            }
            return apps
        }
    }

    /// App icons by path (16 pt) and menu SF Symbols (template), cached once per process.
    @MainActor static func icon(for app: URL) -> NSImage {
        shared.iconStore.resolve(key: app.path) {
            let icon = NSWorkspace.shared.icon(forFile: app.path)
            icon.size = NSSize(width: 16, height: 16)
            return icon
        } ?? NSWorkspace.shared.icon(forFile: app.path)
    }

    @MainActor static func symbol(named name: String) -> NSImage? {
        shared.iconStore.resolve(key: "\0symbol:" + name) {
            guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
            image.isTemplate = true
            return image
        }
    }
}
