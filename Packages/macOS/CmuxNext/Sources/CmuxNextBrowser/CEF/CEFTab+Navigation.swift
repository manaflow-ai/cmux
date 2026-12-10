public import Foundation

/// The tab's navigation commands (BrowserTab): load, Back, Forward, Reload and Hard Reload, and the answer to
/// "Page unresponsive". On a hung page each ends the renderer first and runs on the new one (`CEFTab+HungExit`).
extension CEFTab {
    public func load(_ url: URL) {
        guard !isClosed else { return }
        if endsHungPageFirst({ [weak self] in self?.load(url) }) { return }
        if firstRequestedURL == nil { firstRequestedURL = url }
        automaticDownloads.userGesture()
        refusesDownloadsUntilGesture = false
        guard browserID != nil || isCreationPending else {
            // No browser, and none on its way: a page made before any pane shows its tab (a rest on the tab, a
            // hibernated page restored in the background, an agent's read). Chromium makes its browser when a pane
            // shows it or an agent needs one, and loads nothing before, so a navigation started here never ended:
            // the tab read as loading and its strip spun forever (Lawrence 2026-11-23). It keeps the address, as
            // Chrome's unloaded tab does, and loads when its browser is on its way.
            pendingURL = url
            loadAwaitsBrowser = true
            machine.apply(.addressPending(url))
            // If this tab is already the pane's visible tab and not waiting on deferred creation (e.g. an
            // earlier creation failed or was skipped), create its browser now so Reload or typing a URL
            // recovers instead of leaving the tab permanently unloaded. Joining the live window shows it
            // (`CEFPaneHost.ensureCreated`).
            if host.visibleTab === self, !awaitsWindowMove,
               !host.deferredCreations.contains(where: { $0.tab === self }) {
                host.ensureCreated(self)
            }
            return
        }
        loadAwaitsBrowser = false
        let id = makeNavigationID()
        navigation = id
        machine.apply(.started(id, url: url))
        if let browserID {
            if placeholderThaw.waiting { placeholderThaw.url = url.absoluteString } else { runtime.shim?.loadURL(browserID, url.absoluteString) }
        } else {
            pendingURL = url
            // Creation already read the URL: `attach` loads this one.
            if isCreationPending { loadSinceCreation = url }
        }
    }

    public func goBack() {
        if endsHungPageFirst({ [weak self] in self?.goBack() }) { return }
        refusesDownloadsUntilGesture = false
        if !nativeHistory.back, restored.step(by: -1) { return }
        browserID.map { runtime.shim?.goBack($0) }
    }

    /// Saved forward entries sit right after Chromium's first entry
    /// (`BrowserRestoredHistory`), so they come first from there.
    public func goForward() {
        if endsHungPageFirst({ [weak self] in self?.goForward() }) { return }
        refusesDownloadsUntilGesture = false
        if !nativeHistory.back, restored.step(by: 1) { return }
        browserID.map { runtime.shim?.goForward($0) }
    }

    public func reload() { reload(bypassingCache: false) }

    /// Hard Reload (``BrowserCacheBypassingReload``): Chrome's Cmd-Shift-R, the entry ignoring the cache.
    public func reloadBypassingCache() { reload(bypassingCache: true) }

    fileprivate func reload(bypassingCache: Bool) {
        if endsHungPageFirst({ [weak self] in self?.reload(bypassingCache: bypassingCache) }) { return }
        refusesDownloadsUntilGesture = false
        guard let browserID else {
            if let url = pendingURL ?? state.url { load(url) }
            return
        }
        switch reloadPlan {
        case .reloadEntry:
            if bypassingCache { runtime.shim?.reloadIgnoreCache(browserID) } else { runtime.shim?.reload(browserID) }
        case .load(let url):
            // The sad tab clears now, not when the new renderer's first
            // callback arrives.
            let id = makeNavigationID()
            navigation = id
            machine.apply(.started(id, url: url))
            runtime.shim?.loadURL(browserID, url.absoluteString)
        }
    }

    /// How Reload recovers the page.
    enum ReloadPlan: Equatable {
        /// Chromium reloads its current (last committed) entry.
        case reloadEntry
        /// Load this URL (the page died before any load committed).
        case load(URL)
    }

    var reloadPlan: ReloadPlan {
        // With a committed entry Chromium reloads it (history kept); only a
        // page that died before its first commit is loaded by URL.
        guard state.processExit != nil, committedURL == nil, let url = state.url else { return .reloadEntry }
        return .load(url)
    }

    /// Answers "Page unresponsive": wait restarts Chromium's hang timer,
    /// terminate ends the renderer (the sad tab follows).
    public func answerUnresponsivePage(terminate: Bool) {
        guard state.isUnresponsive else { return }
        if let browserID, runtime.shim?.unresponsiveReply(browserID, terminate ? 1 : 0) == 1, terminate { hungExit.endIsAsked() }
        if !terminate { machine.apply(.unresponsiveChanged(false)); hiddenHangChanged() }
    }
}
