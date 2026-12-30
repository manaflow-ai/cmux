public import CmuxNextCompat
public import Observation

/// What every toolbar's media hub button shows (`BrowserToolbarMedia`), kept from one follow per page: a change of
/// one page wakes that page's follow, which writes `value` only when the button's facts change. Every live page has a
/// toolbar, and toolbars that each read every page's state woke on any page's state change (a load's progress, a
/// title, a media position tick) and then walked every page: pages x pages per change (1,451 workspaces, 2,957 browser
/// tabs: a stalled main thread).
@Observable
public final class BrowserToolbarMediaSummary {
    public private(set) var value = BrowserToolbarMedia()

    /// Each followed page's session: true while it plays, false while paused; no entry while it has none.
    @ObservationIgnored private var sessionPlays: [String: Bool] = [:]
    @ObservationIgnored private var playing = 0
    @ObservationIgnored private var follows: [String: Task<Void, Never>] = [:]

    public init() {}

    /// The media the hub lists for a page: nil for none and for Web Audio (speaker only, nothing to control).
    public static func session(_ media: BrowserMediaState?) -> BrowserMediaState? {
        media.flatMap { $0.isSoundOnly ? nil : $0 }
    }

    /// Tab `key`'s page counts in `value` as its media changes; a page followed again under the same key replaces
    /// the last one.
    public func follow(_ page: any BrowserTab, key: String) {
        stop(key)
        follows[key] = Task { [weak self, weak page] in
            for await plays in ObservationStream({ [weak page] in page.map { Self.session($0.state.media)?.isPlaying } }) {
                guard let self, let plays else { return }
                self.set(key, plays: plays)
            }
        }
    }

    /// Tab `key`'s page is gone: it no longer counts.
    public func stop(_ key: String) {
        follows.removeValue(forKey: key)?.cancel()
        set(key, plays: nil)
    }

    private func set(_ key: String, plays: Bool?) {
        let old = sessionPlays[key]
        guard old != plays else { return }
        if old == true { playing -= 1 }
        if plays == true { playing += 1 }
        sessionPlays[key] = plays
        let next = BrowserToolbarMedia(sessions: sessionPlays.count, isPlaying: playing > 0)
        if next != value { value = next }
    }
}
