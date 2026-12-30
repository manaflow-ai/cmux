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

    private let state = Mutex<[String: Entry]>([:])
    private let ttl: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    private let lookup: @Sendable (String) -> URL?

    init(
        ttl: Duration = LaunchServicesBundleURLCache.defaultTTL,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        lookup: @escaping @Sendable (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
    ) {
        self.ttl = ttl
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
        let decision = state.withLock { entries -> Decision in
            guard var entry = entries[bundleID] else { return .missing }
            if entry.refreshedAt.duration(to: current) < ttl {
                return .fresh(entry.url)
            }
            let shouldRefresh = !entry.refreshing
            if shouldRefresh {
                entry.refreshing = true
                entries[bundleID] = entry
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
                    state.withLock { entries in
                        if entries[bundleID] == nil, entries.count >= Self.maxEntries {
                            entries.removeAll(keepingCapacity: true)
                        }
                        entries[bundleID] = Entry(url: fresh, refreshedAt: stamp, refreshing: false)
                    }
                }
            }
            return url
        case .missing:
            let resolved = lookup(bundleID)
            let stamp = now()
            state.withLock { entries in
                if entries[bundleID] == nil, entries.count >= Self.maxEntries {
                    entries.removeAll(keepingCapacity: true)
                }
                entries[bundleID] = Entry(url: resolved, refreshedAt: stamp, refreshing: false)
            }
            return resolved
        }
    }
}
