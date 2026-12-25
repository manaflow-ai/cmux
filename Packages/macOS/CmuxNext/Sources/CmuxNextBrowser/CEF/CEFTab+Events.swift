public import AppKit; public import CmuxNextBrowserCore
import Foundation

extension CEFTab {
    /// Translates shim events into `BrowserNavigationEvent`s.
    ///
    /// CEF order for a navigation: OnLoadingStateChange(loading) ->
    /// OnLoadStart (after commit) -> OnLoadEnd or OnLoadError ->
    /// OnLoadingStateChange(!loading). Same-document navigations only change
    /// the address and the loading state.
    func handle(_ event: CEFShimEvent) {
        defer { CEFAgentURLGuard.check(self, after: event); runtime.failureReports.note(event, tab: self) }
        if case .title = event {} else if let waiting = titleCoalescer.flush(now: ProcessInfo.processInfo.systemUptime) {
            // A title that waited goes before this event, so the state sees them in order.
            titleTimer.cancel()
            machine.apply(.titleChanged(waiting.title))
        }
        switch event {
        case .loadingState(_, let loading, let back, let forward, let visible):
            nativeHistory = (back, forward)
            restored.applyAvailability()
            restored.dropForwardIfLeftFirstEntry()
            if loading, !chromiumLoading { (paintBeforeCommit, committedThisLoad) = (false, false) } // Chromium's new load: no commit or early paint of it yet
            if loading, !state.isLoading {
                let id = makeNavigationID()
                navigation = id
                capturesTitleBeforeCommit = true
                // The address Chrome's omnibox shows from the load's start (Chromium's visible
                // entry): a tab a page opened shows where it goes, not an empty field, until commit.
                machine.apply(.started(id, url: visible.isEmpty ? nil : URL(string: visible)))
            } else if !loading, state.isLoading, let navigation {
                machine.apply(.finished(navigation))
            }
            withdrawsAdoptedAddress(loading: loading, visible: visible)
            if loading, !chromiumLoading { reassertSeeThrough(.loadStart) } // a new load: maybe a new render process
            (loadingStopped, chromiumLoading) = (!loading, loading)
            if !hasDocument { host.lifecycleTrace.record(id, "cef-loading \(loading)") } // the ready-for-keys signals (lead on STATUS 8457)
            if !loading {
                CEFZoomSync.loadEnded(on: self)
                documentMayTakeKeys() // CEF reports this after every load end and error of the load
                clearTitleBeforeCommit()
                // A load that ends without OnLoadEnd (stopped, aborted) also leaves the page area to its document,
                // through its background read like a load end (`documentDidPaint`; bounded wait).
                documentDidPaint()
                readDocumentFaviconIfUnreported() // a document restored or prerendered gets no favicon report (#42435)
            }
        case .loadStart(_, let url, let fromPost):
            // A new document: the link the pointer was over is gone (Chrome clears its bubble too).
            if linkStatus != nil { linkStatus = nil }
            let previousURL = state.url
            if navigation == nil || !state.isLoading {
                let id = makeNavigationID()
                navigation = id
                machine.apply(.started(id, url: URL(string: url)))
            }
            if let navigation { machine.apply(.committed(navigation, url: URL(string: url))) }
            documentFaviconCommitted()
            restored.navigationCommitted(url: URL(string: url))
            restored.documentCommitted(url: URL(string: url), formPost: fromPost)
            if let title = titleBeforeCommit { machine.apply(.titleChanged(title)) }
            clearTitleBeforeCommit()
            committedURL = URL(string: url)
            CEFZoomSync.documentCommitted(on: self, url: committedURL, previousStateURL: previousURL)
            adoptedAddress = nil
            adoptedCommitCheck?.cancel()
            adoptedCommitCheck = nil
            if firstCommittedURL == nil { firstCommittedURL = committedURL } // the tab's first page: was it opened for a sign-in (BrowserExternalApps.openOwn)
            // A new document: the one before is gone. Its own first paint may have come first, if this is the load's first commit.
            (documentLoaded, documentPainted, committedIsErrorPage) = (false, paintBeforeCommit && !committedThisLoad, false)
            (paintBeforeCommit, committedThisLoad) = (false, true)
            refusesDownloadsUntilGesture = false // a document committed: its own downloads ask its gate
            paintAsk?.cancel() // an answer about the document before is not this one's
            paintAsk = nil
            if !hasDocument { host.lifecycleTrace.record(id, "cef-commit real=\(PageBackground.isRealPage(committedURL)) painted=\(documentPainted)") }
            pageInfoDocumentCommitted(URL(string: url))
            resetPageBackdrop(for: committedURL, clearsChrome: !PageBackground.isRealPage(committedURL))
            // The document that just committed is the only one that can hear
            // `prefers-color-scheme`, and after a renderer restart it never did
            // (`rendererTerminated` forgets what the dead one was told). Costs
            // nothing on an ordinary navigation: the memo already matches.
            reapplyColorScheme()
            if PageBackground.isRealPage(URL(string: url)) { reachedFirstRealPage() }
            reassertSeeThrough(.commit) // a committed document, maybe in a new render process (`SeeThroughReassert`)
        case .loadEnd:
            if PageBackground.isRealPage(committedURL) || blankIsDocument { documentLoaded = true } // its script ran: a focused field and listeners exist
            if !hasDocument { host.lifecycleTrace.record(id, "cef-load-end loaded=\(documentLoaded) painted=\(documentPainted) loading=\(chromiumLoading)") }
            documentMayTakeKeys() // loading may have stopped before this load end
            askPaintIfLoaded() // no paint report yet: the page's own answer, which cannot be lost
            if let navigation { machine.apply(.finished(navigation)) }
            // Read-then-settle, as at the first paint (one read per document), and a fresh read after it.
            documentDidFinishLoad()
            restored.documentLoaded()
            // Mixed content shows up while the page loads subresources.
            syncSecurityFromChromium()
            // Extensions load after the first window and badges are per page: read on each load, at once only on screen.
            runtime.extensionActionReads.refresh(self)
        case .loadError(_, let code, let text, let url, let chromiumInterstitial):
            clearTitleBeforeCommit()
            let error = Self.loadError(code: code, text: text, url: url, chromiumInterstitial: chromiumInterstitial)
            if !error.isBenignInterruption { (documentLoaded, committedIsErrorPage) = (true, true) } // an error page; an aborted load (replaced) is none
            if !hasDocument { host.lifecycleTrace.record(id, "cef-load-error code=\(code) page=\(!error.isBenignInterruption)") }
            documentMayTakeKeys()
            guard let navigation else { return }
            machine.apply(.failed(navigation, error))
            if !error.isBenignInterruption, !error.engineShowsPage { pageChromeSampling.clear(); if pageChromeARGB != nil { pageChromeARGB = nil } }
            if !error.isBenignInterruption, let failing = error.failingURL, PageBackground.isRealPage(failing) {
                // The failed address is the tab's document now (Chrome's
                // omnibox shows it), even when Chromium sends no address
                // change for its error page, as after a New Tab page. After
                // `.failed` the machine also takes it as the committed URL,
                // so a later cancelled load does not revert to the New Tab.
                machine.apply(.urlChanged(failing))
                committedURL = failing
                // Chromium's interstitial commits with no OnLoadStart: it ends
                // the New Tab page's hole, as a committed page does (cx-2nfi).
                // The interstitial has not committed yet, so the page area
                // keeps the theme base until `.loadingState` ends the load:
                // handing it back here would show white until the error page
                // paints, the very flash this stands in for.
                if error.engineShowsPage { reachedFirstRealPage() }
            }
        case .address(_, let url):
            let previousURL = state.url
            let next = URL(string: url)
            let changed = next != state.url
            machine.apply(.urlChanged(next))
            // Chromium reports an address only at a commit: a tab adopted after its first load start never
            // heard that commit, and its zoom waits for one.
            if !zoomSync.committed { CEFZoomSync.documentCommitted(on: self, url: next, previousStateURL: previousURL) }
            if changed, documentSettled, PageBackground.isRealPage(next) { samplePageBackdrop(); PageChromeSamplingState.schedule(for: self, delay: .milliseconds(180)) }
        case .title(_, let title):
            offerTitle(title.isEmpty ? nil : title)
            if capturesTitleBeforeCommit, state.phase == .provisional { titleBeforeCommit = title.isEmpty ? nil : title }
        case .favicon(_, let url):
            let faviconURL = URL(string: url)
            // An empty report (a single-page app swapping its <head>, Chromium's list for a document without icon
            // links) keeps the icon the tab has: the state machine clears it when the host changes, and the
            // document read below answers a document that has none (the tab went back to the globe after a
            // GitHub Turbo navigation).
            if faviconURL != nil || state.faviconURL == nil {
                documentFaviconReported()
                machine.apply(.faviconChanged(faviconURL))
                loadFavicon(faviconURL)
            }
        case .progress(_, let value):
            machine.apply(.progress(value))
        case .fullscreen(_, let entering):
            machine.apply(.contentFullscreenChanged(entering))
        case .findResult(_, let identifier, let count, let active, let isFinal):
            findRequests.result(identifier: identifier, count: count, active: active, isFinal: isFinal)
        case .closeRequested:
            emit(.close)
        case .navigationReroute(_, let url, _):
            if let url = URL(string: url) {
                if delegate != nil { emit(.rerouteStore(url)) } else { pendingRerouteURL = url }
            }
        case .localFileHandoff(_, let url): if let url = URL(string: url) { emit(.openLocalFile(url)) }
        case .externalURL(_, let url, let userGesture): if let url = URL(string: url) { BrowserExternalApps.shared.open(url, from: committedURL, engine: engineKind, userGesture: userGesture, firstPage: firstCommittedURL ?? committedURL, requestedPage: firstRequestedURL, tab: ObjectIdentifier(self), close: { [weak self] in self?.closeAfterHandoff() }, ask: enqueuePrompt) }
        case .keyUnhandled(_, let keyCode, let shift):
            if keyCode == 0x1B {
                emit(.unhandledEscape)
            } else if let key = BrowserPageKey(windowsKeyCode: keyCode, shift: shift) {
                emit(.unhandledKey(key))
            }
        case .takeFocus(_, let forward):
            emit(.takeFocus(forward: forward))
        case .renderTerminated(_, let status, let code, _):
            rendererTerminated(.cef(status: status, code: code))
            reassertSeeThrough(.rendererGone)
        case .renderUnresponsive: machine.apply(.unresponsiveChanged(true)); hiddenHangChanged()
        case .renderResponsive: machine.apply(.unresponsiveChanged(false)); hiddenHangChanged()
        case .permissionPrompt, .permissionDismissed, .passwordPrompt: CEFPermissionPrompts(tab: self).handle(event)
        case .authPrompt(_, let token, let host, let realm, let isSecure): CEFHTTPAuthPrompts(tab: self).ask(token: token, host: host, realm: realm, isSecure: isSecure)
        case .beforeUnloadDismissed: beforeUnloadDismissed()
        case .jsDialogDismissed: jsDialogsDismissed()
        case .devToolsMessage(_, let json):
            agentRelay.deliver(json)
        case .statusMessage(_, let text):
            let status = text.isEmpty ? nil : text
            if linkStatus != status { linkStatus = status }
        default:
            break
        }
    }

    /// A tab cmux adopted from Chromium (target=_blank, window.open) takes the load Chromium began
    /// before the adoption: its address and loading state show from the first frame, as in Chrome.
    func replayEarlyEvents() {
        guard let browserID else { return }
        for event in runtime.orphans.takeEarlyEvents(browserID) { handle(event) }
    }

    /// Chromium net error codes; -3 (ERR_ABORTED) is a cancelled load (Stop,
    /// a replacing navigation, a download, a rerouted URL). Every other
    /// main-frame failure shows Chromium's own page, as in Chrome (Lawrence
    /// 2026-10-13): its net error page or certificate interstitial, which it
    /// commits right after OnLoadError; cmux shows no page over it. cmux's
    /// page shows for a failure whose Chromium page is empty, and for a
    /// certificate error Chromium shows no interstitial for (the shim
    /// cancels it in an agent-driven tab, so only a person can Proceed).
    static func loadError(code: Int, text: String, url: String, chromiumInterstitial: Bool = false) -> BrowserLoadError {
        if code == -3 {
            return BrowserLoadError(domain: NSURLErrorDomain, code: NSURLErrorCancelled, message: text, failingURL: URL(string: url))
        }
        let cmuxPage = ChromiumNetError.certificateCodes.contains(code) || chromiumDrawsEmptyPage.contains(code)
        let chromiumPage = chromiumInterstitial || !cmuxPage
        return ChromiumNetError(code: code, text: text).loadError(failingURL: URL(string: url), engineShowsPage: chromiumPage)
    }

    /// Net errors whose Chromium error page is empty (seen live, cx-zjcq):
    /// cmux's error page shows for them, not a blank tab.
    static let chromiumDrawsEmptyPage: Set<Int> = [
        -338, // ERR_INVALID_AUTH_CREDENTIALS
    ]

    func loadFavicon(_ url: URL?) {
        faviconTask?.cancel()
        // A machine store's loopback icon is the machine's: never fetched from this Mac.
        guard let url, url.isAppFetchableFavicon(remoteStore: machineStore != nil) else {
            favicon = nil
            return
        }
        faviconTask = Task { [weak self] in
            let image = await self?.fetchFavicon(url)
            guard !Task.isCancelled else { return }
            self?.favicon = image
        }
    }

    /// Through this tab's own request context first (its cookies and profile, Chromium's
    /// cache; cx-d0d.8), kept in the shared loader's cache, else the app's cookieless fetch.
    public func fetchFavicon(_ url: URL) async -> NSImage? {
        let loader = BrowserFaviconLoader.shared
        if let cached = loader.cachedFavicon(at: url, profile: profileID) { return cached }
        if let browserID, let png = await runtime.favicon(browserID, url: url, maxPixels: BrowserFaviconLoader.maximumPixels),
           let image = loader.store(png, at: url, profile: profileID) {
            return image
        }
        return await loader.favicon(at: url, profile: profileID)
    }

    // MARK: Scripts

    public func evaluate(_ script: String, world: BrowserScriptWorld, gesture: BrowserScriptGesture) async throws -> BrowserJSValue {
        guard let browserID, !isClosed else { throw BrowserTabError.closed }
        // `runtime` is `unowned`, so it is read once here, while it is known alive, and held for the
        // calls below: an isolated-world evaluate is four round trips, and re-reading it after one
        // of them would trap once the runtime's last owner went (see `CEFMediaBridge.run`).
        let runtime = self.runtime
        // No DevTools session for the tab's own scripts (fork API 29): its renderer stays shareable.
        if runtime.forkFeatures.rendererPaths {
            let result = try await runtime.evaluate(browserID, world: world == .isolated ? "cmux" : "", script: script,
                                                    userGesture: gesture == .agent)
            return try await result.value()
        }
        var params: [String: any Sendable] = ["expression": script, "returnByValue": true, "awaitPromise": true]
        // An agent's script runs as a user gesture: its `cmux browser click` on a target=_blank
        // link or a window.open button opens the tab instead of hitting the popup blocker
        // (browser use thread, 2026-10-19). cmux's own scripts never do (`BrowserScriptGesture`).
        if gesture == .agent { params["userGesture"] = true }
        if world == .isolated {
            let tree = try await runtime.devTools(browserID, method: "Page.getFrameTree")
            guard let frame = CEFDevToolsResult.mainFrameID(tree) else { throw BrowserTabError.javaScript("no main frame") }
            let world = try await runtime.devTools(
                browserID, method: "Page.createIsolatedWorld", params: ["frameId": frame, "worldName": "cmux"]
            )
            guard let context = CEFDevToolsResult.executionContextID(world) else {
                throw BrowserTabError.javaScript("no isolated world")
            }
            params["contextId"] = context
        }
        // An agent's script and its value can be megabytes: encoded and parsed off the main actor.
        let json = try await runtime.devTools(browserID, method: "Runtime.evaluate", payload: params)
        return try await CEFDevToolsResult.parsedEvaluation(json)
    }

    /// Applies a page title now, or keeps the latest for the end of the
    /// coalescing interval (`TitleCoalescer`): a title that changes every
    /// frame re-rendered the toolbar and the tab's rows every frame.
    private func offerTitle(_ title: String?) {
        let now = ProcessInfo.processInfo.systemUptime
        switch titleCoalescer.offer(title, now: now) {
        case .apply(let update):
            machine.apply(.titleChanged(update.title))
        case .later(let until):
            titleTimer.scheduleIfIdle(after: .milliseconds(Int64(max(0, until - now) * 1000) + 1)) { @MainActor [weak self] in
                guard let self, !self.isClosed,
                      let update = self.titleCoalescer.fire(now: ProcessInfo.processInfo.systemUptime) else { return }
                self.machine.apply(.titleChanged(update.title))
            }
        }
    }

    /// Runs a DevTools protocol method on this tab in process (an app page's script batches and replies,
    /// diagnostics, trusted-input tests). Returns the method's JSON result. Large parameters are encoded off the
    /// main actor, in this tab's call order.
    public func devTools(method: String, params: [String: any Sendable], timeout: Duration = .seconds(5)) async throws -> String {
        guard let browserID, !isClosed else { throw BrowserTabError.closed }
        return try await runtime.devTools(browserID, method: method, payload: params, timeout: timeout)
    }

    /// Calls `declaration` with `texts` in the page's main world without a DevTools envelope
    /// (``CEFRuntime/pageCall(_:declaration:texts:timeout:)``): false when it could not be sent that way.
    public func pageCall(declaration: String, texts: [String]) async throws -> Bool {
        guard let browserID, !isClosed else { throw BrowserTabError.closed }
        return try await runtime.pageCall(browserID, declaration: declaration, texts: texts)
    }

    /// ``devTools(method:params:timeout:)`` sent now, in this tab's call order, with its answer awaited later: calls
    /// started one after another in one turn reach Chromium in that order, and their answers come in about one round
    /// trip instead of one each.
    public func startDevTools(method: String, params: [String: any Sendable]) -> @MainActor @Sendable () async throws -> String {
        guard let browserID, !isClosed else { return { throw BrowserTabError.closed } }
        return runtime.startDevTools(browserID, method: method, payload: params)
    }

    // MARK: Find

    public var onFindResult: ((BrowserFindResult) -> Void)? { get { findRequests.onResult } set { findRequests.onResult = newValue } }
    public func find(_ text: String, direction: BrowserFindDirection, caseSensitive: Bool) async -> BrowserFindResult { await find(text, direction: direction, caseSensitive: caseSensitive, findNext: true) }
    public func find(_ text: String, direction: BrowserFindDirection, caseSensitive: Bool, findNext: Bool) async -> BrowserFindResult {
        guard !text.isEmpty else { clearFind(); return .none }
        guard let browserID, let shim = runtime.shim else { return .none }
        return await withCheckedContinuation { shim.find(browserID, findRequests.begin($0), text, direction == .forward ? 1 : 0, caseSensitive ? 1 : 0, findNext ? 1 : 0) }
    }
    public func clearFind() { findRequests.cancel(); browserID.map { runtime.shim?.stopFinding($0, 1) } }

    // MARK: Extension actions

    func refreshExtensionActions() {
        guard let browserID, let shim = runtime.shim, runtime.forkAPIVersion >= 1 else { return }
        let actions = CEFExtensionAction.decodeList(shim.takeString(shim.extActions(browserID, CEFExtensionAction.iconPixels)) ?? "[]")
        if actions != extensionActions { extensionActions = actions }
    }

    /// An extension command names this tab (the CLI, the palette): its store refreshes, and actions that changed while it was hidden are read now.
    public func readExtensionsForCommand() { extensionStore.refresh(); runtime.extensionActionReads.readIfStale(self) }

    public var extensionStore: BrowserExtensionStore { runtime.extensionStores.readyStore(for: profileID) }

    public func runExtensionAction(_ id: String, anchor: CGRect) {
        guard let browserID else {
            // A click before the page's browser exists (right after launch) runs from `attach(browser:)`.
            pendingExtensionAction = (id, anchor)
            return
        }
        guard let shim = runtime.shim else { return }
        // The fork anchors the popup at the top edge of the browser area
        // between x and x + width (DIPs, browser view coordinates), so it
        // hangs below the toolbar button.
        let wasOpen = openExtensionPopup == id
        let ran = shim.extActionRun(browserID, id, anchor.minX.clampedInt32, max(anchor.width, 1).clampedInt32) == 1
        let closedDuringRun = wasOpen && openExtensionPopup == nil
        if ran, !closedDuringRun, extensionActions.first(where: { $0.id == id })?.hasPopup == true {
            openExtensionPopup = id; runtime.extensionPopupDismissal.opened(self)
        } else if !ran, wasOpen { openExtensionPopup = nil; runtime.extensionPopupDismissal.closed(self) }
    }

    public func hideExtensionPopups() {
        guard let open = openExtensionPopup else { return }
        // A tab whose browser is gone has no popup on screen: its state still ends, or the press monitor stays.
        if let browserID, let shim = runtime.shim { shim.extActionHidePopup(browserID, open) }
        openExtensionPopup = nil
        runtime.extensionPopupDismissal.closed(self)
    }

    /// The fork reported that this window's action popup closed.
    func extensionPopupClosed() {
        openExtensionPopup = nil
        runtime.extensionPopupDismissal.closed(self)
        refreshExtensionActions()
    }

    public func showExtensionActionMenu(_ id: String, atScreenPoint point: CGPoint) {
        guard let browserID else { return }
        // Chromium screen DIPs have a top-left origin on the primary screen.
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        runtime.shim?.extActionContextMenu(browserID, id, point.x.clampedInt32, (primaryHeight - point.y).clampedInt32)
    }

    func clearTitleBeforeCommit() {
        titleBeforeCommit = nil
        capturesTitleBeforeCommit = false
    }

    /// Holds a cross-store navigation reroute emitted before this page joined a daemon tab.
    public func rememberPendingReroute(_ url: URL) {
        pendingRerouteURL = url
    }

    /// Consumes a held cross-store navigation reroute once the tab is mounted in `TabContentCache`.
    public func takePendingRerouteURL() -> URL? {
        defer { pendingRerouteURL = nil }
        return pendingRerouteURL
    }
}
