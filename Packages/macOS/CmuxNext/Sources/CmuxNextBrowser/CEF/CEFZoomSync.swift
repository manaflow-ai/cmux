import Foundation

/// When a Chromium tab tells Chromium its page zoom (`cmux_shim_set_zoom_level`).
///
/// Chromium keeps page zoom per host by itself: `SetZoomLevel`, in Chrome's default zoom mode, stores the
/// level for the host of the tab's last *committed* document (`HostZoomMap::SetZoomLevel`, saved in the
/// profile's `partition.per_host_zoom_levels`), and Chromium applies a stored level to every later document
/// on that host, in every tab of the profile. cmux keeps zoom per site itself (``SiteZoomLevels``), so
/// Chromium may hear a level only for the document it belongs to:
/// - A zoom set while a navigation is on its way is the destination's (``SiteZoomFollower`` applies a
///   host's level as soon as the tab's address names it, which is at the load's start). Sent then, it
///   was stored for the page being left: a new tab's `about:blank`, or the site the person came from
///   (https://github.com/manaflow-ai/cmux/issues/78889: github.com, mail.google.com, about:blank
///   stuck at 90% though nobody zoomed them, while cmux showed 100%). It waits for the commit.
/// - A browser's first document (`about:blank`) never hears one; its first real commit does.
/// - A commit on another site than the last one (or with a level waiting) hears the tab's level, even
///   100%: the level Chromium applied by itself for the host (stored before this rule, or by Chromium's
///   own zoom) never outlives the commit, and a stale stored level is replaced by cmux's. A commit on
///   the same site hears nothing: Chromium already has this tab's level for it (no Preferences write
///   per navigation).
nonisolated struct CEFZoomSync: Equatable {
    /// A main-frame document committed in this browser.
    private(set) var committed = false
    /// The committed document's site (``siteKey(_:)``).
    private(set) var site: String?
    /// cmux zoomed while the level could not be sent: the next commit sends it (or the end of a load
    /// that never committed, while the tab is back on the committed document's site).
    private(set) var owed = false

    /// The tab's Chromium browser was made: nothing of it committed yet.
    mutating func browserCreated() {
        (committed, owed, site) = (false, false, nil)
    }

    /// cmux set the tab's zoom to `zoom` (a factor, 1 = 100%). The Chromium level to send now, or nil
    /// when it waits: before the browser's first commit, or while a navigation is on its way (`navigating`).
    mutating func zoomChanged(_ zoom: Double, navigating: Bool) -> Double? {
        guard committed, !navigating else {
            owed = true
            return nil
        }
        owed = false
        return CEFZoom.level(forFactor: zoom)
    }

    /// A main-frame document committed at `url`: the Chromium level to send at once (the tab's `zoom`), or
    /// nil when Chromium already has it (the browser's last commit was on the same site, nothing waits).
    mutating func documentCommitted(_ url: URL?, zoom: Double) -> Double? {
        let next = Self.siteKey(url)
        let sends = !committed || owed || next != site
        (committed, owed, site) = (true, false, next)
        return sends ? CEFZoom.level(forFactor: zoom) : nil
    }

    /// A load ended with no commit (stopped, replaced, failed before a response). The owed level, if the
    /// tab's address is on the committed document's site again (`onCommittedSite`); else it keeps waiting.
    mutating func loadEnded(zoom: Double, onCommittedSite: Bool) -> Double? {
        guard owed, committed, onCommittedSite else { return nil }
        owed = false
        return CEFZoom.level(forFactor: zoom)
    }

    /// The zoom key Chromium stores a level under for `url`: its host, else the whole URL
    /// (`net::GetHostOrSpecFromURL`: `about:blank` is its own key).
    static func siteKey(_ url: URL?) -> String? {
        guard let url else { return nil }
        if let host = url.host(), !host.isEmpty { return host.lowercased() }
        return url.absoluteString
    }
}
