public import CmuxNextBrowserCore
public import Foundation
import SQLite3
import WebKit

/// Cookie and site summary for one browser profile in Settings > Browser Profiles.
public nonisolated struct BrowserProfileCookieSummary: Equatable, Sendable {
    public let cookieCount: Int
    public let siteCount: Int
    /// Top registrable domains (e.g. `github.com`, `linear.app`), sorted by cookie count then name.
    public let sites: [String]

    public init(cookieCount: Int, siteCount: Int, sites: [String]) {
        self.cookieCount = cookieCount
        self.siteCount = siteCount
        self.sites = sites
    }

    public static let empty = BrowserProfileCookieSummary(cookieCount: 0, siteCount: 0, sites: [])

    /// Groups raw cookie domains into registrable sites and keeps the top `limit` domains.
    public static func summarize(domains: [String], limit: Int = 5) -> BrowserProfileCookieSummary {
        guard !domains.isEmpty else { return .empty }
        var counts: [String: Int] = [:]
        var validCookies = 0
        for raw in domains {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            validCookies += 1
            let site = SiteDomain.registrable(trimmed)
            guard !site.isEmpty else { continue }
            counts[site, default: 0] += 1
        }
        let ranked = counts.sorted { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            return lhs.key < rhs.key
        }
        return BrowserProfileCookieSummary(
            cookieCount: validCookies,
            siteCount: counts.count,
            sites: Array(ranked.prefix(max(0, limit)).map(\.key))
        )
    }
}

/// Reads unexpired cookie domains for browser profiles from Chromium's `Cookies` SQLite store
/// (metadata only, never values) and WebKit's `WKHTTPCookieStore`.
public nonisolated struct BrowserProfileCookieStats {
    public nonisolated init() {}
    /// Microseconds between 1601-01-01 (Chromium epoch) and 1970-01-01.
    private static let chromiumEpochOffsetSeconds: Double = 11_644_473_600

    /// Collects cookie summaries for every `(id, engineProfile)` pair.
    /// Chromium SQLite reads run off the main actor; WebKit stores are queried only when already
    /// loaded or present in `WKWebsiteDataStore.allDataStoreIdentifiers` so untouched profiles
    /// do not materialize empty WebKit directories.
    @MainActor
    public static func collect(
        profiles: [(id: String, engineProfile: BrowserProfileID)],
        chromiumStorage: CEFProfileStorage,
        webKitStore: WebKitProfileStore,
        now: Date = Date()
    ) async -> [String: BrowserProfileCookieSummary] {
        let chromiumPairs = profiles.map { (id: $0.id, directory: chromiumStorage.cachePath(for: $0.engineProfile)) }
        let chromiumDomains = await Task.detached(priority: .utility) {
            var map: [String: [String]] = [:]
            for pair in chromiumPairs {
                map[pair.id] = readChromiumCookieDomains(inProfileDirectory: pair.directory, now: now)
            }
            return map
        }.value

        let existingWebKitIDs = Set(await WKWebsiteDataStore.allDataStoreIdentifiers)
        let loadedWebKit = webKitStore.loadedProfiles

        var result: [String: BrowserProfileCookieSummary] = [:]
        for entry in profiles {
            var domains = chromiumDomains[entry.id] ?? []
            if !webKitStore.isOffTheRecord(entry.engineProfile) {
                let store: WKWebsiteDataStore? = if loadedWebKit.contains(entry.engineProfile) {
                    webKitStore.dataStore(for: entry.engineProfile)
                } else if existingWebKitIDs.contains(entry.engineProfile.rawValue) {
                    // Transient handle: never cache in WebKitProfileStore.loadedProfiles so immediate
                    // disk cleanup on delete stays unblocked.
                    WKWebsiteDataStore(forIdentifier: entry.engineProfile.rawValue)
                } else {
                    nil
                }
                if let store {
                    let cookies = await store.httpCookieStore.allCookies()
                    for cookie in cookies where cookie.expiresDate.map({ $0 > now }) ?? true {
                        domains.append(cookie.domain)
                    }
                }
            }
            result[entry.id] = BrowserProfileCookieSummary.summarize(domains: domains)
        }
        return result
    }

    /// Reads unexpired `host_key` entries from a Chromium profile directory (`Cookies` or `Network/Cookies`).
    public static func readChromiumCookieDomains(inProfileDirectory directory: URL, now: Date = Date()) -> [String] {
        let candidates = [
            directory.appending(path: "Network", directoryHint: .isDirectory).appending(path: "Cookies", directoryHint: .notDirectory),
            directory.appending(path: "Cookies", directoryHint: .notDirectory),
        ]
        for file in candidates where FileManager.default.fileExists(atPath: file.path) {
            let domains = readChromiumCookieDomains(file: file, now: now)
            if !domains.isEmpty { return domains }
        }
        return []
    }

    /// Copies a Chromium `Cookies` database (+ `-wal`/`-shm`) to a temporary folder and reads only
    /// unexpired `host_key` values (never cookie values).
    public static func readChromiumCookieDomains(file: URL, now: Date = Date()) -> [String] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: file.path) else { return [] }
        let tempDir = fm.temporaryDirectory.appending(path: "cmux-cookie-stats-\(UUID().uuidString)", directoryHint: .isDirectory)
        do {
            try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        } catch {
            return []
        }
        defer { try? fm.removeItem(at: tempDir) }

        let copy = tempDir.appending(path: "Cookies", directoryHint: .notDirectory)
        do {
            try fm.copyItem(at: file, to: copy)
        } catch {
            return []
        }
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: file.path + suffix)
            if fm.fileExists(atPath: sidecar.path) {
                try? fm.copyItem(at: sidecar, to: URL(fileURLWithPath: copy.path + suffix))
            }
        }

        var db: OpaquePointer?
        guard sqlite3_open_v2(copy.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return []
        }
        defer { sqlite3_close(db) }

        var stmt: OpaquePointer?
        let sql = "SELECT host_key, has_expires, expires_utc FROM cookies"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }

        var domains: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let hasExpires = sqlite3_column_int64(stmt, 1) != 0
            if hasExpires {
                let expiresMicros = sqlite3_column_int64(stmt, 2)
                let expiresDate = Date(timeIntervalSince1970: Double(expiresMicros) / 1_000_000 - chromiumEpochOffsetSeconds)
                if expiresDate <= now { continue }
            }
            if let cString = sqlite3_column_text(stmt, 0) {
                domains.append(String(cString: cString).lowercased())
            }
        }
        return domains
    }
}
