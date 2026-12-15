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
/// - Before Chromium hears a commit's level, the tab resolves the committing host against
///   ``SiteZoomLevels`` synchronously. Background tabs (middle-click, Cmd-click, popups) have no
///   ``BrowserChromeView``/``SiteZoomFollower``, and even foreground tabs observe URL changes
///   asynchronously on the next main-actor turn; without synchronous resolution, a newly opened
///   background tab on a zoomed site sent 100% (`0.0`) on commit and reset Chromium's `HostZoomMap`
///   for every open tab on that host until the follower later snapped it back.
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
    /// The site (``siteKey(_:)``) the tab's address named when `owed` was recorded, so a cancelled load
    /// or cross-host redirect never applies another host's owed zoom to the wrong site.
    private(set) var owedSite: String?

    /// The tab's Chromium browser was made: nothing of it committed yet.
    mutating func browserCreated() {
        (committed, owed, site, owedSite) = (false, false, nil, nil)
    }

    /// cmux set the tab's zoom to `zoom` (a factor, 1 = 100%). The Chromium level to send now, or nil
    /// when it waits: before the browser's first commit, or while a navigation is on its way (`navigating`).
    mutating func zoomChanged(_ zoom: Double, navigating: Bool, site targetSite: String? = nil) -> Double? {
        guard committed, !navigating else {
            owed = true
            owedSite = targetSite
            return nil
        }
        (owed, owedSite) = (false, nil)
        return CEFZoom.level(forFactor: zoom)
    }

    /// A main-frame document committed at `url`: the Chromium level to send at once (the tab's `zoom`), or
    /// nil when Chromium already has it (the browser's last commit was on the same site, nothing waits),
    /// or when an initial `about:blank` / empty URL arrived before any real document committed.
    mutating func documentCommitted(_ url: URL?, zoom: Double) -> Double? {
        let next = Self.siteKey(url)
        if !committed, Self.isInitialBlank(next) { return nil }
        let sends = !committed || owed || next != site
        (committed, owed, site, owedSite) = (true, false, next, nil)
        return sends ? CEFZoom.level(forFactor: zoom) : nil
    }

    /// A load ended with no commit (stopped, replaced, failed before a response). The owed level, if the
    /// tab's address is on the committed document's site again (`onCommittedSite`); else it keeps waiting.
    mutating func loadEnded(zoom: Double, onCommittedSite: Bool) -> Double? {
        guard owed, committed, onCommittedSite else { return nil }
        (owed, owedSite) = (false, nil)
        return CEFZoom.level(forFactor: zoom)
    }

    /// Another tab of the same profile already applied this host's zoom in Chromium (`HostZoomMap`):
    /// clear a pending owed send for that same host so the next same-host navigation does not resend it.
    mutating func noteAppliedBySibling(forHost host: String) {
        guard committed, site == host, owed, owedSite == nil || owedSite == host else { return }
        (owed, owedSite) = (false, nil)
    }

    /// Resolves the zoom factor a committing document at `url` should carry before Chromium hears it.
    /// Returns `nil` when the profile's persisted ``SiteZoomLevels`` file is still loading from disk and
    /// no non-default zoom is known yet, so Chromium is not prematurely reset to 100%.
    func resolvedCommitZoom(
        for url: URL?,
        currentZoom: Double,
        previousStateURL: URL?,
        storedSiteZoom: Double?,
        siteZoomLoaded: Bool,
        siteZoomWasReset: Bool
    ) -> Double? {
        guard let host = url?.host(), !host.isEmpty else { return currentZoom }
        if let storedSiteZoom { return storedSiteZoom }
        if !siteZoomLoaded {
            if siteZoomWasReset { return 1 }
            return abs(currentZoom - 1) > 0.001 ? currentZoom : nil
        }
        if siteZoomWasReset { return 1 }
        if !committed { return currentZoom }
        let next = Self.siteKey(url)
        if next == site { return currentZoom }
        let owedMatches = owed && (owedSite ?? Self.siteKey(previousStateURL)) == next
        return owedMatches ? currentZoom : 1
    }

    /// Resolves the zoom factor to apply when a provisional load ends without committing and the tab
    /// returns to its previously committed document (`committedURL`).
    func resolvedLoadEndZoom(
        currentZoom: Double,
        storedSiteZoom: Double?,
        siteZoomLoaded: Bool,
        siteZoomWasReset: Bool
    ) -> Double {
        if let storedSiteZoom { return storedSiteZoom }
        if siteZoomWasReset { return 1 }
        if siteZoomLoaded, let owedSite, owedSite != site { return 1 }
        return currentZoom
    }

    /// Whether `siteKey` is the initial blank document that never receives a zoom before the first real commit.
    static func isInitialBlank(_ siteKey: String?) -> Bool {
        siteKey == nil || siteKey == "about:blank"
    }

    /// The zoom key Chromium stores a level under for `url`: its host, else the whole URL
    /// (`net::GetHostOrSpecFromURL`: `about:blank` is its own key).
    static func siteKey(_ url: URL?) -> String? {
        guard let url else { return nil }
        if let host = url.host(), !host.isEmpty { return host.lowercased() }
        return url.absoluteString
    }
}

extension CEFTab {
    /// A main-frame document committed at `url`: reconcile against ``SiteZoomLevels`` synchronously
    /// before Chromium hears the tab's level (``CEFZoomSync``), so background tabs, popups, and
    /// cross-host commits never reset Chromium's `HostZoomMap` to a stale 100% or previous-site zoom.
    func zoomDocumentCommitted(_ url: URL?, previousStateURL: URL? = nil) {
        let next = CEFZoomSync.siteKey(url)
        if !zoomSync.committed, CEFZoomSync.isInitialBlank(next) { return }
        let levels = runtime.stores.siteZoom
        let host = url?.host()?.lowercased()
        let stored = host.flatMap { levels.level(host: $0, profile: profileID) }
        let loaded = levels.isLoaded(profileID)
        let wasReset = host.map { levels.wasReset(host: $0, profile: profileID) } ?? false
        guard let target = zoomSync.resolvedCommitZoom(
            for: url,
            currentZoom: state.zoom,
            previousStateURL: previousStateURL,
            storedSiteZoom: stored,
            siteZoomLoaded: loaded,
            siteZoomWasReset: wasReset
        ) else {
            // Persisted SiteZoom file is still loading from disk: wait for it rather than flashing 100%.
            let expectedSite = next
            levels.whenLoaded(profileID) { [weak self] in
                guard let self, !self.isClosed else { return }
                let current = self.committedURL ?? self.state.url
                guard CEFZoomSync.siteKey(current) == expectedSite else { return }
                self.zoomDocumentCommitted(current, previousStateURL: self.state.url)
            }
            return
        }
        if abs(state.zoom - target) > 0.001 { machine.apply(.zoomChanged(target)) }
        guard let browserID, let level = zoomSync.documentCommitted(url, zoom: state.zoom) else { return }
        runtime.shim?.setZoomLevel(browserID, level)
    }

    /// Chromium's load ended: a zoom that waited for a commit that never came applies if the tab is back
    /// on the committed document's site, reconciled so a cancelled cross-host load's zoom never leaks.
    func zoomLoadEnded() {
        guard zoomSync.owed, zoomSync.committed else { return }
        let back = CEFZoomSync.siteKey(state.url) == CEFZoomSync.siteKey(committedURL)
        guard back else { return }
        if let host = committedURL?.host()?.lowercased() {
            let levels = runtime.stores.siteZoom
            let target = zoomSync.resolvedLoadEndZoom(
                currentZoom: state.zoom,
                storedSiteZoom: levels.level(host: host, profile: profileID),
                siteZoomLoaded: levels.isLoaded(profileID),
                siteZoomWasReset: levels.wasReset(host: host, profile: profileID)
            )
            if abs(state.zoom - target) > 0.001 { machine.apply(.zoomChanged(target)) }
        }
        guard let browserID, let level = zoomSync.loadEnded(zoom: state.zoom, onCommittedSite: true) else { return }
        runtime.shim?.setZoomLevel(browserID, level)
    }

    /// Updates Swift state when another tab in the same profile already applied `zoom` to Chromium's
    /// `HostZoomMap` for `host`, avoiding redundant `SetZoomLevel` IPCs.
    func syncZoomStateFromSite(_ zoom: Double, host: String) {
        if abs(state.zoom - zoom) > 0.001 { machine.apply(.zoomChanged(zoom)) }
        zoomSync.noteAppliedBySibling(forHost: host)
    }
}

extension CEFRuntime {
    /// Keeps every live Chromium tab (including hidden background tabs and popups without a
    /// ``BrowserChromeView``) in sync with ``SiteZoomLevels`` changes and resets.
    func observeSiteZoom() {
        let observed = stores
        observed.siteZoom.observe { [weak self, weak observed] profile, host in
            guard let self, let observed, self.stores === observed else { return false }
            self.siteZoomDidChange(profile: profile, host: host, levels: observed.siteZoom)
            return true
        }
    }

    func siteZoomDidChange(profile: BrowserProfileID, host: String, levels: SiteZoomLevels) {
        let target = levels.level(host: host, profile: profile) ?? 1
        var appliedInChromium = tabsByBrowser.values.contains { tab in
            !tab.isClosed && tab.profileID == profile && tab.zoomSync.committed && !tab.zoomSync.owed
                && tab.zoomSync.site == host && abs(tab.state.zoom - target) <= 0.001
        }
        var seen: Set<ObjectIdentifier> = []
        let allTabs = Array(tabsByBrowser.values) + hosts.values.flatMap(\.tabs)
        for tab in allTabs where !tab.isClosed && tab.profileID == profile && seen.insert(ObjectIdentifier(tab)).inserted {
            guard CEFZoomSync.siteKey(tab.state.url ?? tab.committedURL) == host else { continue }
            guard abs(tab.state.zoom - target) > 0.001 else { continue }
            if appliedInChromium {
                tab.syncZoomStateFromSite(target, host: host)
            } else {
                tab.setZoom(target)
                if tab.browserID != nil && tab.zoomSync.committed && !tab.zoomSync.owed && tab.zoomSync.site == host {
                    appliedInChromium = true
                }
            }
        }
    }
}
