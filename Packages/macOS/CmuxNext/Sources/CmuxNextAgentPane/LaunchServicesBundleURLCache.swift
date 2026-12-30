import AppKit
import CmuxNextCompat

/// Stale-while-revalidate LaunchServices bundle-ID cache owned per service instance.
///
/// Repeated menu, palette, and mic-source opens asked `NSWorkspace.shared.urlForApplication(withBundleIdentifier:)`
/// synchronously on the main actor (LaunchServices IPC can stall for tens of milliseconds to seconds while cold).
/// The first lookup for a bundle ID resolves synchronously once; hits within `ttl` answer in O(1) with zero IPC,
/// and stale hits answer immediately while at most one detached utility task refreshes the entry in the background.
nonisolated final class LaunchServicesBundleURLCache: Sendable {
    nonisolated static let defaultTTL: Duration = .seconds(30)
    nonisolated static let maxEntries = 128

    private struct Entry {
        var url: URL?
        var refreshedAt: ContinuousClock.Instant
        var refreshing = false
    }

    private struct Store {
        var map: [String: Entry] = [:]
        var order: [String] = []

        mutating func insert(_ entry: Entry, for bundleID: String, maxEntries: Int) {
            if map[bundleID] == nil {
                if order.count >= maxEntries {
                    let evicted = order.removeFirst()
                    map.removeValue(forKey: evicted)
                }
                order.append(bundleID)
            }
            map[bundleID] = entry
        }
    }

    private let maxEntries: Int
    private let state = Mutex<Store>(Store())
    private let ttl: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    private let lookup: @Sendable (String) -> URL?
    var count: Int { state.withLock { $0.map.count } }

    init(
        ttl: Duration = LaunchServicesBundleURLCache.defaultTTL,
        maxEntries: Int = LaunchServicesBundleURLCache.maxEntries,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        lookup: @escaping @Sendable (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
    ) {
        self.ttl = ttl
        self.maxEntries = max(1, maxEntries)
        self.now = now
        self.lookup = lookup
    }

    func url(for bundleID: String) -> URL? {
        enum Decision {
            case fresh(URL?)
            case stale(URL?, shouldRefresh: Bool)
            case missing
        }

        let current = now()
        let decision = state.withLock { store -> Decision in
            guard var entry = store.map[bundleID] else { return .missing }
            if entry.refreshedAt.duration(to: current) < ttl {
                return .fresh(entry.url)
            }
            let shouldRefresh = !entry.refreshing
            if shouldRefresh {
                entry.refreshing = true
                store.map[bundleID] = entry
            }
            return .stale(entry.url, shouldRefresh: shouldRefresh)
        }

        switch decision {
        case let .fresh(url):
            return url
        case let .stale(url, shouldRefresh):
            if shouldRefresh {
                // task-owner: one LaunchServices refresh per stale bundle ID; updates this cache and exits
                Task.detached(priority: .utility) { [self] in
                    let fresh = lookup(bundleID)
                    let stamp = now()
                    state.withLock { store in
                        store.insert(Entry(url: fresh, refreshedAt: stamp, refreshing: false), for: bundleID, maxEntries: maxEntries)
                    }
                }
            }
            return url
        case .missing:
            let resolved = lookup(bundleID)
            let stamp = now()
            state.withLock { store in
                store.insert(Entry(url: resolved, refreshedAt: stamp, refreshing: false), for: bundleID, maxEntries: maxEntries)
            }
            return resolved
        }
    }
}
