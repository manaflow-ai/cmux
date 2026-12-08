import CmuxNextWakeups
public import Foundation
import os

/// Safe Browsing for both engines' navigations and downloads: hash-prefix
/// lookups (the v5 API's real-time mode without a local list), so only the
/// first 4 bytes of SHA-256 hashes of a URL's expressions ever leave the
/// Mac, never the URL. A server's answer is kept for the time it gives
/// (`cacheDuration`) for every prefix asked, so a site seen in the last
/// minutes costs no request. Chromium tabs ask here before a frame's request
/// starts (`CEFSafeBrowsingGate`); WebKit tabs also keep WebKit's own
/// fraudulent-website warning.
///
/// A lookup that fails or takes longer than `timeout` lets the page load
/// (fail open, as Chrome does): an outage of the list server must not stop
/// browsing. Local hosts (`BrowserHostReach`) are never looked up.
@MainActor
public final class SafeBrowsingService {
    public enum Verdict: Hashable, Sendable {
        case safe
        case unsafe(SafeBrowsingThreat)
    }

    private struct ProceedKey: Hashable {
        var profile: BrowserProfileID?
        var host: String
    }

    private struct Refusal {
        var browserID: Int32?
        var host: String
        var url: String
        var threat: SafeBrowsingThreat
    }

    /// `browser.safeBrowsing` (on by default).
    public var isEnabled = true {
        didSet {
            if !isEnabled { refused.removeAll() }
        }
    }
    /// Lookups can run: on, and the build has a configuration.
    public var isActive: Bool { isEnabled && backend != nil }

    private let backend: (any SafeBrowsingBackend)?
    private let timeout: Duration
    /// The lookup deadline's clock (tests pass a manual one).
    private let clock: any Clock<Duration>
    private let now: () -> ContinuousClock.Instant
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "safe-browsing")

    private struct Entry {
        var expires: ContinuousClock.Instant
        /// The full hashes under this prefix that are on a list.
        var matches: [SafeBrowsingMatch]
    }

    private static let maxCacheEntries = 50_000
    private var cache: [Data: Entry] = [:]
    private var inFlight: [Set<Data>: Task<SafeBrowsingSearchResult?, Never>] = [:]
    /// Hosts the person chose to visit past a warning this run
    /// ("Visit this unsafe site"), scoped per profile so incognito does not leak.
    private var proceeded: Set<ProceedKey> = []
    /// Recent main-frame URLs a lookup refused, scoped by browserID when known.
    private var refused: [Refusal] = []
    /// Lookups sent and answered from the cache, for the proof and the logs.
    public private(set) var stats = (requests: 0, cacheHits: 0, failures: 0)

    public init(backend: (any SafeBrowsingBackend)?, timeout: Duration = .seconds(1), clock: any Clock<Duration> = ContinuousClock(),
                now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.backend = backend
        self.timeout = timeout
        self.clock = clock
        self.now = now
    }

    /// Whether `url` is looked up at all: web addresses on public hosts,
    /// while lookups are active.
    public func covers(_ url: URL, profile: BrowserProfileID? = nil) -> Bool {
        guard isActive, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let reach = BrowserHostReach(url: url), reach.isPublic else { return false }
        if proceeded.contains(ProceedKey(profile: profile, host: reach.host)) { return false }
        if profile != nil, proceeded.contains(ProceedKey(profile: nil, host: reach.host)) { return false }
        return true
    }

    /// The verdict from the cache alone; nil when a lookup must ask the
    /// server (or `url` is not covered: then `.safe`).
    public func cachedVerdict(_ url: URL, isMainFrame: Bool = true, profile: BrowserProfileID? = nil) -> Verdict? {
        guard covers(url, profile: profile), let parsed = SafeBrowsingURL(url.absoluteString) else { return .safe }
        let hashes = parsed.fullHashes
        let at = now()
        var threats: [SafeBrowsingThreat] = []
        for hash in hashes {
            guard let entry = cache[hash.prefix(4)], entry.expires > at else { return nil }
            threats += Self.threats(of: hash, in: entry.matches, isMainFrame: isMainFrame)
        }
        return Self.verdict(threats)
    }

    /// The cache's verdict, recorded as a lookup's would be (a refusal is
    /// remembered for the tab's warning); nil when the server must be asked.
    public func immediateVerdict(_ url: URL, isMainFrame: Bool = true, browserID: Int32? = nil,
                                 profile: BrowserProfileID? = nil) -> Verdict? {
        guard let cached = cachedVerdict(url, isMainFrame: isMainFrame, profile: profile) else { return nil }
        if covers(url, profile: profile) { stats.cacheHits += 1 }
        return record(cached, url, isMainFrame: isMainFrame, browserID: browserID)
    }

    /// The verdict for `url`: from the cache, else one request for the
    /// prefixes the cache does not hold. `.safe` when not covered, on a
    /// failure or past `timeout`.
    public func verdict(_ url: URL, isMainFrame: Bool = true, browserID: Int32? = nil,
                        profile: BrowserProfileID? = nil) async -> Verdict {
        if let cached = immediateVerdict(url, isMainFrame: isMainFrame, browserID: browserID, profile: profile) { return cached }
        guard let backend, let parsed = SafeBrowsingURL(url.absoluteString) else { return .safe }
        let hashes = parsed.fullHashes
        let at = now()
        let missing = Set(hashes.map { Data($0.prefix(4)) }.filter { cache[$0].map { $0.expires <= at } ?? true })
        let task: Task<SafeBrowsingSearchResult?, Never>
        if let existing = inFlight[missing] {
            task = existing
        } else {
            stats.requests += 1
            let created = Task<SafeBrowsingSearchResult?, Never> { @MainActor [weak self, timeout, clock, logger] in
                let result = await Self.search(backend, prefixes: missing.sorted { $0.lexicographicallyPrecedes($1) },
                                               timeout: timeout, clock: clock, logger: logger)
                if let self {
                    self.inFlight[missing] = nil
                    if let result { self.store(result, prefixes: missing) } else { self.stats.failures += 1 }
                }
                return result
            }
            inFlight[missing] = created
            task = created
        }
        let result = await task.value
        guard covers(url, profile: profile) else { return .safe }
        // Evaluate fresh matches directly in addition to cached entries so a 0s
        // TTL response still blocks without requiring a cache hit, and so every
        // coalesced waiter sees the exact same verdict.
        guard result != nil || missing.allSatisfy({ cache[$0] != nil }) else { return .safe }
        let evalAt = now()
        var threats: [SafeBrowsingThreat] = []
        for hash in hashes {
            let prefix = Data(hash.prefix(4))
            if let fresh = result, missing.contains(prefix) {
                threats += Self.threats(of: hash, in: fresh.matches, isMainFrame: isMainFrame)
            } else if let entry = cache[prefix], entry.expires > evalAt {
                threats += Self.threats(of: hash, in: entry.matches, isMainFrame: isMainFrame)
            }
        }
        return record(Self.verdict(threats), url, isMainFrame: isMainFrame, browserID: browserID)
    }

    /// The person chose "Visit this unsafe site" for `url`'s host: its pages
    /// load without a lookup until cmux quits (scoped to `profile` when given).
    public func proceed(to url: URL, profile: BrowserProfileID? = nil) {
        guard let reach = BrowserHostReach(url: url) else { return }
        proceeded.insert(ProceedKey(profile: profile, host: reach.host))
        refused.removeAll { $0.host == reach.host }
        logger.notice("Safe Browsing warning passed by the person for one host")
    }

    /// The threat a lookup refused `url` for, if it was refused lately on `browserID`.
    public func refusedThreat(for url: String, browserID: Int32? = nil) -> SafeBrowsingThreat? {
        if let browserID, let matched = refused.last(where: { $0.browserID == browserID && $0.url == url }) {
            return matched.threat
        }
        return refused.last(where: { $0.browserID == nil && $0.url == url })?.threat
    }

    /// Drops any remembered refusals for a closed tab.
    public func forgetRefusals(for browserID: Int32) {
        refused.removeAll { $0.browserID == browserID }
    }

    // MARK: - Internals

    private func record(_ verdict: Verdict, _ url: URL, isMainFrame: Bool, browserID: Int32?) -> Verdict {
        if case .unsafe(let threat) = verdict {
            if isMainFrame {
                let host = BrowserHostReach(url: url)?.host ?? ""
                refused.append(Refusal(browserID: browserID, host: host, url: url.absoluteString, threat: threat))
                if refused.count > 32 { refused.removeFirst(refused.count - 32) }
            }
            logger.notice("Safe Browsing refused a \(isMainFrame ? "page" : "resource", privacy: .public): \(threat.rawValue, privacy: .public)")
        }
        return verdict
    }

    private func store(_ result: SafeBrowsingSearchResult, prefixes: Set<Data>) {
        // The answer holds for every prefix asked; at most a day (v5).
        let duration = max(.zero, min(result.cacheDuration, .seconds(24 * 60 * 60)))
        guard duration > .zero else { return }
        let expires = now().advanced(by: duration)
        for prefix in prefixes {
            cache[prefix] = Entry(expires: expires, matches: result.matches.filter { $0.fullHash.prefix(4) == prefix })
        }
        if cache.count > Self.maxCacheEntries {
            let at = now()
            cache = cache.filter { $0.value.expires > at }
            if cache.count > Self.maxCacheEntries {
                let dropCount = cache.count - (Self.maxCacheEntries * 3 / 4)
                let oldest = cache.sorted { $0.value.expires < $1.value.expires }.prefix(dropCount)
                for (key, _) in oldest { cache.removeValue(forKey: key) }
            }
        }
    }

    /// The backend's answer, or nil on a failure or past `timeout` (a
    /// one-shot DemandTimer; the lookup itself is cancelled then).
    private nonisolated static func search(_ backend: any SafeBrowsingBackend, prefixes: [Data], timeout: Duration,
                                           clock: any Clock<Duration>, logger: Logger) async -> SafeBrowsingSearchResult? {
        let outcome = FirstOutcome<SafeBrowsingSearchResult?>()
        let deadline = DemandTimer(owner: "SafeBrowsingService.lookup", clock: clock)
        deadline.schedule(after: timeout) { outcome.resolve(nil) }
        let lookup = Task {
            do { outcome.resolve(try await backend.search(prefixes: prefixes)) } catch {
                logger.error("Safe Browsing lookup failed: \(String(describing: error), privacy: .public)")
                outcome.resolve(nil)
            }
        }
        let result = await outcome.value()
        deadline.cancel()
        lookup.cancel()
        return result
    }

    private static func threats(of hash: Data, in matches: [SafeBrowsingMatch], isMainFrame: Bool) -> [SafeBrowsingThreat] {
        matches.filter { $0.fullHash == hash && !(isMainFrame && $0.frameOnly) }.flatMap(\.threats)
    }

    private static func verdict(_ threats: [SafeBrowsingThreat]) -> Verdict {
        threats.max { $0.severity < $1.severity }.map(Verdict.unsafe) ?? .safe
    }
}
