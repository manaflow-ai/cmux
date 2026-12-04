import CmuxNextCompat
import CmuxNextWakeups
public import Foundation

extension CEFEngine {
    /// Clear Browsing Data (cx-d0d.23) in `profile`'s Chromium store:
    /// cookies created since `since` (nil: all time) and the HTTP cache,
    /// which Chromium clears whole for any range. One of `liveTabs` (the
    /// profile's open tabs) clears the HTTP cache of a profile in use; a
    /// profile Chromium has not opened in this process has its cache
    /// directories deleted, and for all time the service workers' Cache
    /// Storage with them (a shorter range keeps it: it holds no times).
    /// A profile in use keeps its Cache Storage: Chromium owns the open
    /// directory. A profile Chromium never stored has nothing to clear.
    /// Starts Chromium for cookies; throws when it cannot start.
    public func clearBrowsingData(_ profile: BrowserProfileID, cookies: Bool, cache: Bool, since: Date?,
                                  liveTabs: [CEFTab]) async throws {
        let directory = CEFRuntime.shared.storage.cachePath(for: profile)
        let work = BackgroundWork(label: "com.cmuxterm.next.cef.browsing-data")
        let exists = (try? await work.run(.userVisible, mayBlock: .files) {
            FileManager.checked.fileExists(atPath: directory.path)
        }) ?? false
        guard exists else { return }
        if cache {
            // The profile's own store: a remote-localhost tab has a derived one (`machineStore`).
            if let tab = liveTabs.first(where: { $0.profileID == profile && $0.machineStore == nil }) {
                // A tab that cannot answer (not started, closing) leaves the cache; cookies still clear.
                _ = try? await tab.devTools(method: "Network.clearBrowserCache", params: [:])
            } else if !hasOpened(profile) {
                // Rename aside before Chromium starts below for cookies; delete recursively in the background.
                let aside = await Self.moveCachesAside(in: directory, since: since, work: work)
                if !aside.isEmpty {
                    work.post(.bestEffort, mayBlock: .files) {
                        for url in aside { try? FileManager.checked.removeItem(at: url) }
                    }
                }
            }
        }
        guard cookies else { return }
        try await CEFRuntime.shared.start(layout: layout, trigger: "clearBrowsingData")
        try await clearCookies(profile, since: since)
    }

    /// Chromium's caches in a profile directory: what the engine can fetch or build again. They go
    /// whole for any range.
    static let cacheDirectories = ["Cache", "Code Cache", "GPUCache", "DawnGraphiteCache", "DawnWebGPUCache"]

    /// The files the sites' service workers fetched (the Cache API; WebKit's fetch cache is the same
    /// kind, and `WebKitProfileStore.cacheTypes` clears it by time). The directory holds no times,
    /// and a site can keep its offline copy here, so it goes only when the range is all time. The
    /// worker registrations beside it (`Service Worker/Database`) are site data: they stay.
    static let cacheStorageDirectory = "Service Worker/CacheStorage"

    /// The name of a directory moved aside for its delete starts with this.
    static let movedAsidePrefix = ".cleared-"

    /// Moves the caches aside on `work`'s `.files` lane (before Chromium can open the profile)
    /// and deletes them off the main thread: they can hold many files.
    /// `since` is the range's start (nil: all time). A directory that an
    /// earlier clear moved aside and did not delete (a quit, a failure)
    /// goes with them. Call it only for a profile Chromium has not opened.
    /// Returns the background task, for a test to wait for.
    @discardableResult
    static func removeCaches(
        in directory: URL,
        since: Date?,
        work: BackgroundWork = BackgroundWork(label: "com.cmuxterm.next.cef.browsing-data")
    ) -> Task<Void, Never>? {
        // task-owner: one-shot rename and delete of moved-aside cache directories on the files lane
        Task {
            let aside = await moveCachesAside(in: directory, since: since, work: work)
            guard !aside.isEmpty else { return }
            _ = try? await work.run(.bestEffort, mayBlock: .files) {
                for url in aside { try? FileManager.checked.removeItem(at: url) }
            }
        }
    }

    private static func moveCachesAside(in directory: URL, since: Date?, work: BackgroundWork) async -> [URL] {
        let prefix = movedAsidePrefix
        let targets = cacheDirectories + (since == nil ? [cacheStorageDirectory] : [])
        return (try? await work.run(.userVisible, mayBlock: .files) {
            let manager = FileManager.default
            var aside = ((try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.lastPathComponent.hasPrefix(prefix) }
            for name in targets {
                let from = directory.appending(path: name)
                let to = directory.appending(path: prefix + UUID().uuidString)
                if (try? manager.moveItem(at: from, to: to)) != nil { aside.append(to) }
            }
            return aside
        }) ?? []
    }

    /// Microseconds between 1601-01-01 (Chromium's epoch) and 1970-01-01.
    static let chromiumEpochOffset: Int64 = 11_644_473_600_000_000

    /// Deletes `profile`'s cookies created at or after `since` (nil: every
    /// cookie) through the shim's `cmux_shim_clear_cookies`, also for a
    /// profile no tab has opened yet.
    private func clearCookies(_ profile: BrowserProfileID, since: Date?) async throws {
        let runtime = CEFRuntime.shared
        guard let shim = runtime.shim, runtime.state == .ready else { throw BrowserTabError.closed }
        let start = since.map { Int64($0.timeIntervalSince1970 * 1_000_000) + Self.chromiumEpochOffset } ?? 0
        _ = try await runtime.profileWrite(profile, label: "cookie clear", timeout: CEFRuntime.cookieImportTimeout) { path, id in
            shim.clearCookies(path, id, start)
        }
    }
}
