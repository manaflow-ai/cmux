import AppKit
public import CmuxNextBrowserCore
import CmuxNextCompat
public import CmuxNextTabs
import CmuxNextWakeups
public import Foundation
public import Observation

/// Favicons for tab strips, per browser profile: the live page's icon or,
/// for a tab without a live page (not yet shown, hibernated, in another
/// window), the one its daemon record names.
///
/// Reading `image(for:profile:)` inside an observed scope (a strip
/// snapshot) starts one fetch for an icon it does not have and re-renders
/// that scope when the icon arrives: no polling. A live page's icon is fetched
/// as that page fetches it (a Chromium tab through its own request context);
/// others go through `BrowserFaviconLoader` (http(s) only, no cookies, 1 MiB
/// cap, per-profile cache, shared with the engines' own fetches). A failed URL is not
/// fetched again for ``failureMemory``, doubling for each failure in a row up to
/// ``longestFailureMemory`` (a site with no icon is not fetched every minute); when that ends, the scopes that read it re-render and
/// fetch it again (one failure, offline at launch or a timeout, kept a site's globe for the
/// session, #42435). Failures end in batches, one timer per backoff step (``FailureBatch``): 500 pages with no icon
/// wake the app once a minute at most, not 500 times, each time mapping every row again.
@MainActor
@Observable
public final class TabFaviconStore {
    private nonisolated struct Key: Hashable, Sendable {
        var profile: BrowserProfileID
        var url: URL
    }

    /// Icons per profile and URL. `TabImage` identity is stable per entry,
    /// so a strip redraws an icon only when it changes. Not observed itself: a reader observes its own icon's
    /// ``changes`` cell, so an icon that lands re-maps the strip items and sidebar rows that show that icon, not
    /// every one that shows any icon (1,451 workspaces: each landed icon mapped every browser row again).
    @ObservationIgnored private var images = LRUCache<Key, TabImage>(capacity: 256)
    /// One change count per icon, moved when it lands or its failure memory ends: the one cell a reader of that icon
    /// observes. Entries of icons no longer here are discarded unobserved (``discardGone()``).
    @ObservationIgnored private let changes = ObservedMap<Key, UInt64>()
    /// Counts landed icons: a reader outside an observed strip (Search Tabs, the bookmarks
    /// bars) re-reads when it moves. Never read per tab or row (each reads its own icon's cell).
    public private(set) var revision = 0
    private struct FreshWaiter {
        var origin: String?
        var persist: Bool
        var keeps: Bool
        var current: TabImage
        var onFresh: (@MainActor (TabImage) -> Void)?
    }

    /// One fetch per missing icon; each ends on its own (the loader's timeout).
    @ObservationIgnored private var pending: [Key: Task<Void, Never>] = [:]
    /// Callers that already showed a cached disk icon while a fresher network fetch for `Key` is in flight.
    @ObservationIgnored private var freshWaiters: [Key: [FreshWaiter]] = [:]
    /// Failed URLs, each until its ``failureMemory`` ends.
    @ObservationIgnored private var failed: Set<Key> = []
    /// The failures waiting to end, per backoff step (0 is one ``failureMemory``).
    @ObservationIgnored private var batches: [Int: FailureBatch] = [:]
    /// Failures in a row per URL, for the backoff; a landed icon clears its count.
    @ObservationIgnored private var failures = LRUCache<Key, Int>(capacity: 4096)
    /// Icons a page's own fetch put in the loader's cache, as this store hands them out (`adopt`), with the
    /// loader's image each came from: one stable `TabImage` per icon, made without writing observed state.
    @ObservationIgnored private var adopted = LRUCache<Key, (source: NSImage, image: TabImage)>(capacity: 256)
    @ObservationIgnored private let loader: any BrowserFaviconLoading
    /// The last good icon of each site origin: a page's face never goes back to the globe once its site's icon was known.
    @ObservationIgnored public let kept: OriginFaviconKeeper
    /// Times the failure memory (a test moves its own).
    @ObservationIgnored private let clock: any Clock<Duration>

    /// How long a failed icon is not fetched again (#42435).
    public static let failureMemory: Duration = .seconds(60)
    /// The longest a URL that keeps failing is held off.
    public static let longestFailureMemory: Duration = .seconds(30 * 60)

    /// How long a URL is held off after `count` failures in a row, at least: its failure ends with its step's batch,
    /// at most this much later.
    public static func failureMemory(after count: Int) -> Duration {
        min(failureMemory * (1 << step(after: count)), longestFailureMemory)
    }

    /// The backoff step of `count` failures in a row.
    private static func step(after count: Int) -> Int { min(max(count - 1, 0), 5) }

    /// The failures of one backoff step: `ending` end when `timer` fires, `next` (failed while it ran) one
    /// memory after that, so no failure ends early and a step wakes the app once per memory at most.
    private struct FailureBatch {
        let timer: DemandTimer
        var ending: [Key] = []
        var next: [Key] = []
    }

    /// Creates a favicon store over the supplied loader.
    ///
    /// - Parameters:
    ///   - loader: the browser favicon loader used for pages without a live tab.
    ///   - clock: times the failure memory.
    ///   - originDirectory: where each site origin's last good icon persists (``OriginFaviconKeeper``); nil keeps them in memory.
    public init(loader: any BrowserFaviconLoading, clock: any Clock<Duration> = ContinuousClock(), originDirectory: URL? = nil) {
        self.loader = loader
        self.clock = clock
        kept = OriginFaviconKeeper(directory: originDirectory)
        kept.onLoaded = { [weak self] in self?.revision += 1 }
    }

    /// ``image(for:profile:tab:)`` for a page at `page` (or `origin`, `https://host[:port]`), which never answers nil for a
    /// site whose icon was known (an in-site navigation, a reload, a fetch that failed or is still out, a cold start, a
    /// tab made again): the origin's last good icon stands in until a new one arrives. `persist` off for an incognito tab.
    /// `fetching` off reads only what is here (a list of every bookmark must not fetch every site's icon).
    public func face(for address: String?, profile: BrowserProfileID, tab: (any FaviconTabSource)? = nil, page: URL? = nil,
                     origin: String? = nil, persist: Bool = true, fetching: Bool = true) -> TabImage? {
        let fresh = fetching ? image(for: address, profile: profile, tab: tab) : known(at: address, profile: profile, tab: tab)
        return kept.face(fresh: fresh, origin: origin ?? OriginFaviconKeeper.origin(of: page), profile: profile, persist: persist,
                         keeps: OriginFaviconKeeper.keeps(tab))
    }

    /// ``face(for:profile:tab:page:origin:persist:fetching:)`` for a reader that cannot observe and so draws once per
    /// ask (an omnibar row, of any kind): on a miss it awaits the local origin disk read first so a kept icon appears
    /// immediately without stalling behind a slow network fetch. Only when no disk icon is kept does it wait for the
    /// in-flight network fetch. When a kept disk icon is returned while a network fetch is still running, `onFresh` is
    /// called on the main actor if that fetch lands a fresher image (and the origin keeper is updated too).
    public func settledFace(for address: String?, profile: BrowserProfileID, tab: (any FaviconTabSource)? = nil,
                            origin: String?, persist: Bool = true, fetching: Bool = true,
                            onFresh: (@MainActor (TabImage) -> Void)? = nil) async -> TabImage? {
        let read = { self.face(for: address, profile: profile, tab: tab, origin: origin, persist: persist, fetching: fetching) }
        if let image = read() {
            registerFreshWaiter(address: address, profile: profile, tab: tab, origin: origin, persist: persist, current: image, onFresh: onFresh)
            return image
        }
        if let origin, let diskRead = kept.pendingRead(origin: origin, profile: profile) {
            await diskRead.value
            guard !Task.isCancelled else { return nil }
            if let image = read() {
                registerFreshWaiter(address: address, profile: profile, tab: tab, origin: origin, persist: persist, current: image, onFresh: onFresh)
                return image
            }
        }
        guard !Task.isCancelled else { return nil }
        if let address, let fetch = pendingFetch(address, profile: profile) {
            await fetch.value
            guard !Task.isCancelled else { return nil }
            return read()
        }
        return nil
    }

    private func registerFreshWaiter(address: String?, profile: BrowserProfileID, tab: (any FaviconTabSource)?,
                                     origin: String?, persist: Bool, current: TabImage,
                                     onFresh: (@MainActor (TabImage) -> Void)?) {
        guard origin != nil || onFresh != nil, let address, let url = URL(string: address) else { return }
        let key = Key(profile: profile, url: url)
        guard pending[key] != nil else { return }
        freshWaiters[key, default: []].append(FreshWaiter(
            origin: origin, persist: persist, keeps: OriginFaviconKeeper.keeps(tab), current: current, onFresh: onFresh
        ))
    }

    /// The icon at `address` already here, never fetched: the store's own, else the one a page's engine already
    /// fetched (``adopt(_:tab:)``).
    private func known(at address: String?, profile: BrowserProfileID, tab: (any FaviconTabSource)?) -> TabImage? {
        guard let address, let url = URL(string: address) else { return nil }
        let key = Key(profile: profile, url: url)
        _ = changes[key]
        return images.peek(key) ?? adopt(key, tab: tab)
    }

    /// The icon at `address` for a page of `profile`, or nil while it loads
    /// (the caller shows a globe) or when there is none. `tab`, the live page the icon is
    /// for, fetches it as that page would (a Chromium tab through its own request context).
    public func image(for address: String?, profile: BrowserProfileID, tab: (any FaviconTabSource)? = nil) -> TabImage? {
        guard let address, let url = URL(string: address),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https"
        else { return nil }
        let key = Key(profile: profile, url: url)
        // This icon's cell only: it moves when the icon lands or its failure memory ends (a read while a fetch is
        // in flight or held off re-renders then, and that read fetches it again).
        _ = changes[key]
        if let image = images.peek(key) ?? adopt(key, tab: tab) { return image }
        load(key, tab: tab)
        return nil
    }

    /// The icon a page already fetched for `key` (its engine's own fetch, kept in the loader's cache), taken
    /// without a second fetch, also while `key`'s failure is remembered: another page of the site (a Spotify
    /// album after the home page's fetch failed) loaded it, so its row and strip item show it now and not when
    /// the failure memory ends (#42435). Reading the live page's `favicon` maps the reading scope again when that
    /// page's own fetch lands. A read writes nothing observed (no other scope maps again in the middle of an
    /// update): the icon is kept in ``adopted``, and the held-off address keeps its failure until its memory ends.
    private func adopt(_ key: Key, tab: (any FaviconTabSource)?) -> TabImage? {
        _ = tab?.favicon
        guard let icon = loader.cachedFavicon(at: key.url, profile: key.profile) else { return nil }
        if let kept = adopted.peek(key), kept.source === icon { return kept.image }
        guard let cgImage = icon.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let image = TabImage(cgImage)
        adopted.set((icon, image), for: key)
        return image
    }

    /// How many times the icon at `address` for `profile` landed or ended a failure memory; read inside an observation,
    /// it observes that one icon's cell, nothing else (``image(for:profile:tab:)`` and ``face(for:profile:tab:page:origin:persist:fetching:)``
    /// observe the same cell). For a keyed feed that maps a row or tab outside its read of the icon: a row whose icon
    /// failed reads this for its address and maps again (and fetches it) when its failure memory ends, and no other row does.
    public func iconChanges(for address: String?, profile: BrowserProfileID) -> UInt64 {
        guard let address, let url = URL(string: address) else { return 0 }
        return changes[Key(profile: profile, url: url)] ?? 0
    }

    /// The icon at `address` for `profile` when it is already here; never fetches (a list
    /// of every bookmark must not fetch every site's icon).
    public func cachedImage(for address: String, profile: BrowserProfileID) -> TabImage? {
        URL(string: address).flatMap { images.peek(Key(profile: profile, url: $0)) }
    }

    /// The fetch of the icon at `address` for `profile` while it is out, nil when none is (an omnibar row awaits it).
    public func pendingFetch(_ address: String, profile: BrowserProfileID) -> Task<Void, Never>? {
        URL(string: address).flatMap { pending[Key(profile: profile, url: $0)] }
    }

    private func load(_ key: Key, tab: (any FaviconTabSource)?) {
        guard !failed.contains(key), pending[key] == nil else { return }
        pending[key] = Task { [weak self, weak tab, loader] in
            let icon: NSImage?
            if let tab { icon = await tab.fetchFavicon(key.url) } else { icon = await loader.favicon(at: key.url, profile: key.profile) }
            guard let self else { return }
            self.pending[key] = nil
            if let cgImage = icon?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                let landed = TabImage(cgImage)
                self.images.set(landed, for: key)
                self.failures.removeAll { $0 == key }
                self.moved(key)
                self.revision += 1
                if let waiters = self.freshWaiters.removeValue(forKey: key) {
                    for waiter in waiters {
                        if waiter.keeps, let origin = waiter.origin {
                            self.kept.keep(landed, origin: origin, profile: key.profile, persist: waiter.persist)
                        }
                        if landed !== waiter.current { waiter.onFresh?(landed) }
                    }
                }
            } else {
                self.freshWaiters.removeValue(forKey: key)
                self.remember(failed: key)
            }
        }
    }

    /// Holds `key` off for its failure memory (``failureMemory(after:)``), then lets the next read fetch it again.
    private func remember(failed key: Key) {
        failed.insert(key)
        let count = (failures.peek(key) ?? 0) + 1
        failures.set(count, for: key)
        let step = Self.step(after: count)
        guard var batch = batches[step] else {
            batches[step] = FailureBatch(timer: DemandTimer(owner: "TabFaviconStore.failureMemory", clock: clock), ending: [key])
            return arm(step)
        }
        batch.next.append(key)
        batches[step] = batch
    }

    private func arm(_ step: Int) {
        batches[step]?.timer.schedule(after: Self.failureMemory(after: step + 1)) { @MainActor [weak self] in self?.forget(step) }
    }

    /// Ends the failures of `step` whose memory is over and times the ones that came after. Each ended icon moves its
    /// own cell: the scopes that show one of them re-render (and fetch it), no other scope does.
    private func forget(_ step: Int) {
        guard var batch = batches[step] else { return }
        failed.subtract(batch.ending)
        for key in batch.ending { moved(key) }
        batch.ending = batch.next
        batch.next = []
        batches[step] = batch.ending.isEmpty ? nil : batch
        arm(step)
    }

    /// Moves `key`'s cell: the readers of that one icon re-render.
    private func moved(_ key: Key) {
        changes[key] = (changes[key] ?? 0) &+ 1
        discardGone()
    }

    /// Keeps the cells to about the icons this store still knows: past twice what it can hold, the cells of icons it
    /// dropped (out of the cache, no fetch out, no failure held) go, unobserved (a reader of one still hears its next
    /// change). Each pass drops at least half the cells, so it costs O(1) per change over time.
    private func discardGone() {
        let known = images.count + failed.count + pending.count
        guard changes.storedKeyCount > 2 * max(images.capacity, known) else { return }
        changes.discard { [images, failed, pending] key in images.peek(key) != nil || failed.contains(key) || pending[key] != nil }
    }
}
