public import CmuxNextFiles
public import Foundation
import AppKit
import CmuxNextCompat
import UniformTypeIdentifiers

/// ``FileAppsProviding`` over LaunchServices (`NSWorkspace`): every app the system reports for
/// the file's type, the default first. The lookups run off the main thread and are cached per
/// `UTType` identifier with a bounded stale-while-revalidate TTL so repeated Open With menus do
/// not re-query LaunchServices and bundle metadata on every right-click.
public struct WorkspaceFileApps: FileAppsProviding {
    private nonisolated final class Cache: Sendable {
        static let defaultTTL: Duration = .seconds(30)
        static let maxEntries = 64

        private struct Entry {
            var list: OpenWithList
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

        private let maxEntries: Int
        private let state = Mutex<Store>(Store())
        private let ttl: Duration
        private let now: @Sendable () -> ContinuousClock.Instant
        private let compute: @Sendable (UTType) -> OpenWithList
        var count: Int { state.withLock { $0.map.count } }

        init(
            ttl: Duration = Cache.defaultTTL,
            maxEntries: Int = Cache.maxEntries,
            now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
            compute: @escaping @Sendable (UTType) -> OpenWithList
        ) {
            self.ttl = ttl
            self.maxEntries = max(1, maxEntries)
            self.now = now
            self.compute = compute
        }

        func openWithList(for type: UTType) async -> OpenWithList {
            enum Decision {
                case fresh(OpenWithList)
                case stale(OpenWithList, shouldRefresh: Bool)
                case missing
            }

            let key = type.identifier
            let current = now()
            let decision = state.withLock { store -> Decision in
                guard var entry = store.map[key] else { return .missing }
                if entry.refreshedAt.duration(to: current) < ttl {
                    return .fresh(entry.list)
                }
                let shouldRefresh = !entry.refreshing
                if shouldRefresh {
                    entry.refreshing = true
                    store.map[key] = entry
                }
                return .stale(entry.list, shouldRefresh: shouldRefresh)
            }

            switch decision {
            case let .fresh(list):
                return list
            case let .stale(list, shouldRefresh):
                if shouldRefresh {
                    // task-owner: one LaunchServices refresh per stale UTType; updates this cache and exits
                    Task.detached(priority: .utility) { [self] in
                        let fresh = compute(type)
                        let stamp = now()
                        state.withLock { store in
                            store.insert(Entry(list: fresh, refreshedAt: stamp, refreshing: false), for: key, maxEntries: maxEntries)
                        }
                    }
                }
                return list
            case .missing:
                let resolved = await Task.detached(priority: .userInitiated) { [self] in
                    compute(type)
                }.value
                let stamp = now()
                state.withLock { store in
                    store.insert(Entry(list: resolved, refreshedAt: stamp, refreshing: false), for: key, maxEntries: maxEntries)
                }
                return resolved
            }
        }
    }

    private let cache: Cache
    var cachedTypeCount: Int { cache.count }

    /// The system's apps.
    public init() {
        self.cache = Cache(compute: Self.list(for:))
    }

    init(
        ttl: Duration = Cache.defaultTTL,
        maxEntries: Int = Cache.maxEntries,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        compute: @escaping @Sendable (UTType) -> OpenWithList
    ) {
        self.cache = Cache(ttl: ttl, maxEntries: maxEntries, now: now, compute: compute)
    }

    public func openWithList(forFileNamed name: String, isDirectory: Bool) async -> OpenWithList {
        let type = Self.contentType(name: name, isDirectory: isDirectory)
        return await cache.openWithList(for: type)
    }

    public func open(_ files: [URL], withApplicationAt app: URL) async -> Bool {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        return await NSWorkspace.shared.openAwaitingResult(files, withApplicationAt: app, configuration: configuration)
    }

    /// The type LaunchServices matches apps against for `name`.
    static func contentType(name: String, isDirectory: Bool) -> UTType {
        let ext = (name as NSString).pathExtension
        if isDirectory, ext.isEmpty { return .folder }
        if ext.isEmpty { return .plainText }
        return UTType(filenameExtension: ext, conformingTo: isDirectory ? .package : .data) ?? .data
    }

    private nonisolated static func list(for type: UTType) -> OpenWithList {
        let workspace = NSWorkspace.shared
        let rows = workspace.urlsForApplications(toOpen: type).map(app)
        return OpenWithList(defaultApp: workspace.urlForApplication(toOpen: type).map(app), apps: rows)
    }

    private nonisolated static func app(_ url: URL) -> OpenWithApp {
        let bundle = Bundle(url: url)
        let name = FileManager.default.displayName(atPath: url.path)
        return OpenWithApp(url: url, bundleID: bundle?.bundleIdentifier,
                           name: name.hasSuffix(".app") ? String(name.dropLast(4)) : name)
    }
}
