import CmuxNextCompat
public import Foundation

/// Zoom per site (Chrome's per-host zoom): one level per host and browser
/// profile. The browser chrome applies a host's level when a page commits
/// on it and stores it when the user zooms (`SiteZoomFollower`). Levels
/// persist as one JSON file per profile; an incognito profile, or a store
/// without a directory, keeps them in memory.
@MainActor
public final class SiteZoomLevels {
    private let directory: URL?
    private let offTheRecord: OffTheRecordProfiles
    private var levels: [BrowserProfileID: [String: Double]] = [:]
    /// Followers; one that answers false is gone and is dropped.
    private var observers: [UUID: (BrowserProfileID, String) -> Bool] = [:]

    /// Levels in files under `directory` (nil: in memory), an incognito profile's in memory.
    ///
    /// - Parameters:
    ///   - directory: One JSON file per profile; ``BrowserSharedStores/application(loginKeychain:)`` passes
    ///     `<Application Support>/<bundle id>/SiteZoom/` (tagged DEV builds have their own bundle id).
    ///   - offTheRecord: The App's incognito profiles (``BrowserSharedStores``).
    public init(directory: URL?, offTheRecord: OffTheRecordProfiles) {
        self.directory = directory
        self.offTheRecord = offTheRecord
    }

    /// The stored level of `host`, nil for the default (100%).
    public func level(host: String, profile: BrowserProfileID) -> Double? {
        loaded(profile)[host.lowercased()]
    }

    /// Whether `profile`'s persisted levels have been read (always true for in-memory or incognito stores).
    public func isLoaded(_ profile: BrowserProfileID) -> Bool {
        file(for: profile) == nil || (requested.contains(profile) && pending[profile] == nil)
    }

    /// Runs `ready` once `profile`'s persisted file has been read (immediately when already loaded).
    public func whenLoaded(_ profile: BrowserProfileID, _ ready: @escaping () -> Void) {
        if isLoaded(profile) { return ready() }
        loadWaiters[profile, default: []].append(ready)
        _ = loaded(profile)
    }

    /// Whether `host` in `profile` was explicitly reset to 100% during this session (single-site or all-sites).
    public func wasReset(host: String, profile: BrowserProfileID) -> Bool {
        resets > 0 || cleared[profile]?.contains(host.lowercased()) == true
    }

    /// Stores `level` for `host` (100% removes it) and tells every follower.
    public func set(_ level: Double, host: String, profile: BrowserProfileID) {
        let host = host.lowercased()
        var table = loaded(profile)
        let value: Double? = abs(level - 1) < 0.001 ? nil : level
        if value == nil { cleared[profile, default: []].insert(host) } else { cleared[profile]?.remove(host) }
        guard table[host] != value else { return }
        table[host] = value
        levels[profile] = table
        save(table, profile: profile)
        notify(profile, host)
    }

    /// Forgets every stored level, in every profile (Reset Zoom for All Sites): every site is at 100%
    /// again, and a page showing a zoomed site follows at once. Each profile's file goes too.
    public func resetAll() {
        let forgotten = levels
        resets += 1
        for profile in levels.keys { levels[profile] = [:] }
        if let directory {
            let previous = lastWrite
            lastWrite = Task {
                await previous?.value
                await SiteZoomFile.removeAll(in: directory)
            }
            lastReset = lastWrite
        }
        for (profile, table) in forgotten { for host in table.keys { notify(profile, host) } }
    }

    /// Calls `change` after a host's level changes, until it returns false.
    public func observe(_ change: @escaping (BrowserProfileID, String) -> Bool) {
        observers[UUID()] = change
    }

    /// Reads `profile`'s file once (off the main actor). Levels set before
    /// it arrives win over the file; followers re-apply what it brings.
    public func load(_ profile: BrowserProfileID) async {
        guard !requested.contains(profile) else { return await pending[profile]?.value ?? () }
        requested.insert(profile)
        guard let file = file(for: profile) else { return }
        let (resetsBefore, resetting) = (resets, lastReset)
        let task = Task { [weak self] in
            await resetting?.value // a reset's files are gone first
            let read = await SiteZoomFile.read(file)
            guard let self else { return }
            // A reset while the file was read forgot what it holds.
            let stored = resets == resetsBefore ? read : [:]
            var table = stored
            table.merge(levels[profile] ?? [:]) { _, current in current }
            levels[profile] = table
            pending[profile] = nil
            for host in stored.keys { notify(profile, host) }
            for waiter in loadWaiters.removeValue(forKey: profile) ?? [] { waiter() }
        }
        pending[profile] = task
        await task.value
    }

    private var requested: Set<BrowserProfileID> = []
    /// Hosts explicitly reset to 100% this session (so switching to a hidden tab never re-seeds them).
    private var cleared: [BrowserProfileID: Set<String>] = [:]
    /// ``resetAll()`` calls so far: a file read that a reset overtook brings nothing.
    private var resets = 0
    /// The last reset's file removal: a profile's first read waits for it.
    private var lastReset: Task<Void, Never>?
    private var pending: [BrowserProfileID: Task<Void, Never>] = [:]
    private var loadWaiters: [BrowserProfileID: [() -> Void]] = [:]

    private func loaded(_ profile: BrowserProfileID) -> [String: Double] {
        if !requested.contains(profile) { Task { await load(profile) } }
        return levels[profile] ?? [:]
    }

    private func notify(_ profile: BrowserProfileID, _ host: String) {
        for (token, observer) in observers where !observer(profile, host) { observers[token] = nil }
    }

    /// Writes in order: each write waits for the one before it.
    private var lastWrite: Task<Void, Never>?

    private func save(_ table: [String: Double], profile: BrowserProfileID) {
        guard let file = file(for: profile) else { return }
        let previous = lastWrite
        lastWrite = Task {
            await previous?.value
            await SiteZoomFile.write(table, to: file)
        }
    }

    private func file(for profile: BrowserProfileID) -> URL? {
        guard let directory, !offTheRecord.isOffTheRecord(profile) else { return nil }
        return directory.appending(path: Self.fileName(for: profile))
    }

    /// A profile's file in the directory.
    nonisolated static func fileName(for profile: BrowserProfileID) -> String { profile.rawValue.uuidString + ".json" }

    nonisolated static func defaultDirectory(bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(filePath: NSTemporaryDirectory())
        let bundle = bundleIdentifier.flatMap { $0.isEmpty ? nil : $0 } ?? "com.cmuxterm.app.next"
        return support.appending(path: bundle).appending(path: "SiteZoom")
    }
}

/// The per-profile zoom files, read and written off the main actor.
private actor SiteZoomFile {
    static let shared = SiteZoomFile()

    static func read(_ file: URL) async -> [String: Double] { await shared.read(file) }
    static func write(_ table: [String: Double], to file: URL) async { await shared.write(table, to: file) }
    static func removeAll(in directory: URL) async { await shared.removeAll(in: directory) }

    private func read(_ file: URL) -> [String: Double] {
        // concurrency-allow: runs on this actor's executor, never the main actor.
        guard let data = try? Data(contentsOf: file) else { return [:] }
        return (try? JSONDecoder().decode([String: Double].self, from: data)) ?? [:]
    }

    private func write(_ table: [String: Double], to file: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(table) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    private func removeAll(in directory: URL) {
        let files = (try? FileManager.checked.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "json" { try? FileManager.checked.removeItem(at: file) }
    }
}
