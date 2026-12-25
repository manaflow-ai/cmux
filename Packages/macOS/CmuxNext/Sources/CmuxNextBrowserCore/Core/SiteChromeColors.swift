public import Foundation
public import Observation
package import CmuxNextCompat

/// Persisted website top chrome colors (`0xAARRGGBB`) per origin and appearance (`dark` / `light`)
/// per browser profile. Mirrors ``SiteZoomLevels``: O(1) in-memory lookups on the main thread,
/// async background JSON persistence under `<Application Support>/<bundle id>/SiteChrome/`, and
/// memory-only storage for off-the-record (incognito) profiles.
@MainActor
@Observable
public final class SiteChromeColors {
    /// Upper bound of cached entries per profile (~15 KB on disk and in RAM).
    public static let maxEntriesPerProfile = 512

    @ObservationIgnored private let directory: URL?
    @ObservationIgnored private let offTheRecord: OffTheRecordProfiles
    @ObservationIgnored private let store = SiteChromeColorsFile()
    @ObservationIgnored private var tables: [BrowserProfileID: [String: UInt32]] = [:]
    @ObservationIgnored private var mruOrder: [BrowserProfileID: [String]] = [:]
    @ObservationIgnored private var requested: Set<BrowserProfileID> = []
    @ObservationIgnored private var pending: [BrowserProfileID: Task<Void, Never>] = [:]
    @ObservationIgnored private var lastWrite: Task<Void, Never>?

    /// Bumped when a profile's persisted table arrives from disk or records a changed color so
    /// observing chrome views refresh without timers or polling.
    public private(set) var revision: UInt64 = 0

    public init(directory: URL?, offTheRecord: OffTheRecordProfiles) {
        self.directory = directory
        self.offTheRecord = offTheRecord
        if directory != nil {
            // Warm the default profile off the main actor so restored tabs have colors on frame 0.
            Task { [weak self] in await self?.load(.default) }
        }
    }

    /// Stable appearance- and origin-scoped cache key (`d:example.com` or `l:localhost:3000`);
    /// nil for blank, New Tab, or hostless URLs.
    public nonisolated static func key(for url: URL, dark: Bool) -> String? {
        guard !url.absoluteString.isEmpty, !BrowserNewTabPage.isNewTabPage(url),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host()?.lowercased(), !host.isEmpty else { return nil }
        let port = url.port.map { ":\($0)" } ?? ""
        return "\(dark ? "d" : "l"):\(host)\(port)"
    }

    /// Instant O(1) lookup of the last sampled chrome color for `url` in `profile` under `dark`.
    public func color(for url: URL, profile: BrowserProfileID, dark: Bool) -> UInt32? {
        _ = revision
        guard let key = Self.key(for: url, dark: dark) else { return nil }
        return loaded(profile)[key]
    }

    /// Records `argb` for `url` in `profile` under `dark`. No-ops with zero disk I/O when unchanged.
    public func record(_ argb: UInt32, for url: URL, profile: BrowserProfileID, dark: Bool) {
        guard let key = Self.key(for: url, dark: dark) else { return }
        let opaque = argb | 0xFF00_0000
        var table = loaded(profile)
        var order = mruOrder[profile] ?? Array(table.keys)
        if table[key] == opaque {
            touch(key, in: &order)
            mruOrder[profile] = order
            return
        }
        table[key] = opaque
        touch(key, in: &order)
        while table.count > Self.maxEntriesPerProfile, let oldest = order.first {
            order.removeFirst()
            table.removeValue(forKey: oldest)
        }
        tables[profile] = table
        mruOrder[profile] = order
        revision &+= 1
        save(table, profile: profile)
    }

    /// Reads `profile`'s file once off the main actor. Colors recorded in memory before the read
    /// lands win over disk; bumps ``revision`` when stored entries arrive.
    public func load(_ profile: BrowserProfileID) async {
        guard !requested.contains(profile) else { return await pending[profile]?.value ?? () }
        requested.insert(profile)
        guard let file = file(for: profile) else { return }
        let store = self.store
        let task = Task { [weak self] in
            let stored = await store.read(file)
            guard let self else { return }
            var table = stored
            table.merge(tables[profile] ?? [:]) { _, current in current }
            tables[profile] = table
            var order = mruOrder[profile] ?? []
            let existing = Set(order)
            order = stored.keys.filter { !existing.contains($0) } + order
            while table.count > Self.maxEntriesPerProfile, let oldest = order.first {
                order.removeFirst()
                table.removeValue(forKey: oldest)
            }
            mruOrder[profile] = order
            pending[profile] = nil
            if !stored.isEmpty { revision &+= 1 }
        }
        pending[profile] = task
        await task.value
    }

    private func touch(_ key: String, in order: inout [String]) {
        if let index = order.firstIndex(of: key) {
            if index == order.count - 1 { return }
            order.remove(at: index)
        }
        order.append(key)
    }

    private func loaded(_ profile: BrowserProfileID) -> [String: UInt32] {
        if !requested.contains(profile) { Task { await load(profile) } }
        return tables[profile] ?? [:]
    }

    private func save(_ table: [String: UInt32], profile: BrowserProfileID) {
        guard let file = file(for: profile) else { return }
        let previous = lastWrite
        let store = self.store
        lastWrite = Task {
            await previous?.value
            await store.write(table, to: file)
        }
    }

    private func file(for profile: BrowserProfileID) -> URL? {
        guard let directory, !offTheRecord.isOffTheRecord(profile) else { return nil }
        return directory.appending(path: profile.rawValue.uuidString + ".json", directoryHint: .notDirectory)
    }

    package nonisolated static func defaultDirectory(paths: BuildStatePaths = .current) -> URL {
        let base = paths.ownRoot
            ?? paths.applicationSupport.appending(path: paths.build.bundleID ?? "com.cmuxterm.app.next", directoryHint: .isDirectory)
        return base.appending(path: "SiteChrome", directoryHint: .isDirectory)
    }
}

/// Per-profile chrome color files, read and written off the main actor.
private actor SiteChromeColorsFile {
    func read(_ file: URL) -> [String: UInt32] {
        guard let data = try? Data(blockingContentsOf: file) else { return [:] }
        return (try? JSONDecoder().decode([String: UInt32].self, from: data)) ?? [:]
    }

    func write(_ table: [String: UInt32], to file: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(table) else { return }
        try? FileManager.checked.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.blockingWrite(to: file, options: .atomic)
    }
}
