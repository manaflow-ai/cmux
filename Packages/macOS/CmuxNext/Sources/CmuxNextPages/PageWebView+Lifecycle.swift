import CmuxNextDesign
import CmuxNextWakeups
public import WebKit

@MainActor
extension PageWebView {
    /// The tab closed: cancels subscriptions and stops the bridge.
    public func close() {
        guard !isClosed else { return }
        isClosed = true
        overlayStartTimer.cancel()
        endHeldCrashRetry(resetBackoff: true)
        _ = claimState.end()
        router.close()
        webKitBridge?.uninstall()
        endChromium()
        if let loadedWebView = webViewIfLoaded {
            loadedWebView.configuration.userContentController.removeScriptMessageHandler(forName: PagePaintProbe.handlerName, contentWorld: .page)
            PageAccessibilityPress.uninstall(from: loadedWebView)
            resumeLoadWaiters()
            loadedWebView.stopLoading()
            WebViewRetirement.retire(loadedWebView)
        } else {
            resumeLoadWaiters()
        }
        healthFeed?.pageClosed(self)
    }

    /// Waits for the current document to finish loading or fail, and for a pending claim to be
    /// acknowledged (or its fallback reload to finish). A cancelled wait returns at once and leaves
    /// no waiter on the page.
    public func waitUntilLoaded() async {
        _ = await waitForLoad(deadline: nil)
    }

    /// ``waitUntilLoaded()`` for at most `deadline` (a one-shot DemandTimer): false when the deadline
    /// or a cancel came first, so a page that never loads cannot hold its caller. `clock` times the
    /// deadline (a test's manual clock).
    public func waitUntilLoaded(within deadline: Duration, clock: any Clock<Duration> = ContinuousClock()) async -> Bool {
        await waitForLoad(deadline: deadline, clock: clock)
    }

    private func waitForLoad(deadline: Duration?, clock: any Clock<Duration> = ContinuousClock()) async -> Bool {
        guard !loaded || claimState.pending else { return true }
        let id = UUID()
        let timer = DemandTimer(owner: "page.load.deadline", clock: clock)
        defer { timer.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                guard !Task.isCancelled else { return continuation.resume(returning: false) }
                loadWaiters.append((id, continuation))
                if let deadline { timer.schedule(after: deadline) { @MainActor [weak self] in self?.resumeLoadWaiter(id) } }
            }
        } onCancel: {
            MainDelivery().later { [weak self] in self?.resumeLoadWaiter(id) }
        }
    }

    func resumeLoadWaiters() {
        let waiters = loadWaiters
        loadWaiters.removeAll()
        for waiter in waiters { waiter.continuation.resume(returning: true) }
    }

    /// Ends one wait unloaded (its deadline or its cancel).
    private func resumeLoadWaiter(_ id: UUID) {
        guard let index = loadWaiters.firstIndex(where: { $0.id == id }) else { return }
        loadWaiters.remove(at: index).continuation.resume(returning: false)
    }

    // crash-allow: WebKit delegate signature uses nullable navigation handles.
    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation?, withError error: any Error) {
        navigationPending = webView.isLoading // a newer load that cancelled this one is still on its way
        if !navigationPending { resumeLoadWaiters() } // else they wait for the newer document
        noteLoadFailed(error)
    }

    // crash-allow: WebKit delegate signature uses nullable navigation handles.
    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation?, withError error: any Error) {
        navigationPending = webView.isLoading // a newer load that cancelled this one is still on its way
        if !navigationPending { resumeLoadWaiters() } // else they wait for the newer document
        noteLoadFailed(error)
    }

    /// A failed main-frame load tells app health (the page host's `loadFailed`), unless it was only
    /// cancelled (a newer navigation replaced it) or a policy change interrupted it.
    private func noteLoadFailed(_ error: any Error) {
        let error = error as NSError
        if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled { return }
        if error.domain == "WebKitErrorDomain", error.code == 102 { return } // frame load interrupted by a policy change
        healthFeed?.pageLoadFailed(self)
        // An overlay's document that failed to load: every page falls back to the bundle, this one now.
        if overlayStartFailed("its load failed (\(error.localizedDescription))") { reloadAfterCrashes() }
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webContentEnded(PageTermination(reason: .unknown, pid: PageTermination.webContentPid(of: webView)))
    }

    /// WebKit's reason for the end (`WKNavigationDelegatePrivate`); a WebKit that has it calls this
    /// instead of ``webViewWebContentProcessDidTerminate(_:)``.
    @objc(_webView:webContentProcessDidTerminateWithReason:)
    public func webView(_ webView: WKWebView, webContentProcessDidTerminateWithReason reason: Int) {
        webContentEnded(PageTermination(reason: .init(webKit: reason), pid: PageTermination.webContentPid(of: webView)))
    }

    /// The WebKit page's process ended with `termination` (an injected end in tests).
    public func webContentEnded(_ termination: PageTermination) {
        // A page that shows in Chromium lives in its Chromium renderer: the end of its hidden
        // WebKit view's process ends nothing the person sees. WebKit ends every web content
        // process after its GPU process fails three times (Leo's Mac, 2026-11-01: 19 Chromium
        // chats showed the crash notice over pages that still worked, and their bridges were reset).
        guard !showsChromium else {
            logger.error("page \(self.descriptor.id, privacy: .public) hidden WebKit web content ended reason=\(termination.reason.rawValue, privacy: .public) pid=\(termination.pid); the page shows in Chromium, nothing ended")
            return
        }
        lastTermination = termination.withPid(fallback: knownWebContentPid)
        contentProcessTerminated()
    }

    /// The page's web content process ended (either engine): reload unless it keeps crashing or
    /// its host shows the crash notice instead (``reloadsAfterCrash``). Logged at error level
    /// either way, with what follows.
    func contentProcessTerminated() {
        // Before anything else: the page shows nothing from here until a new document paints.
        onDocumentWillChange?(rendererRestartPending ? .rendererRestart : .contentEnded)
        loaded = false
        router.reset()
        if rendererRestartPending {
            // App health ended this renderer to repair the page: bring it back, never the notice.
            rendererRestartPending = false
            logger.error("page \(self.descriptor.id, privacy: .public) renderer restarted by app health; reloading")
            return reloadPage()
        }
        healthFeed?.pageCrashed(self)
        // An overlay's document that ended before its page code spoke: every page falls back to the
        // bundle, and this one reloads from it now instead of showing the crash notice.
        if overlayStartFailed("its web content process ended") {
            logger.error("page \(self.descriptor.id, privacy: .public) ended before it started from the overlay; reloading bundled")
            return reloadAfterCrashes()
        }
        guard reloadsAfterCrash else {
            // A renderer that crashed before the page reached the host leaves the Chromium start
            // deadline armed: its fallback would load the page in WebKit by itself.
            chromiumSession?.deadline.cancel()
            let termination = lastTermination ?? .unknown
            holdsCrash = true
            logger.error("page \(self.descriptor.id, privacy: .public) web content ended reason=\(termination.reason.rawValue, privacy: .public) pid=\(termination.pid); no automatic reload (the crash notice offers Reload)")
            onCrash?(self, false)
            return
        }
        let reloading = crashReloads.shouldReload(at: now())
        if reloading {
            // Crashes back inside the limit: a later hold waits the shortest time again.
            endHeldCrashRetry(resetBackoff: true)
            logger.error("page \(self.descriptor.id, privacy: .public) web content ended; reloading automatically cause=renderer-exit")
            reloadPage()
        } else {
            holdsCrash = true
            let termination = lastTermination ?? .unknown
            logger.error("page \(self.descriptor.id, privacy: .public) keeps crashing; not reloaded reason=\(termination.reason.rawValue, privacy: .public) pid=\(termination.pid) crashes=\(PageCrashReloads.limit + 1) in \(Int(PageCrashReloads.window))s")
            // No host shows this page a notice (a viewer): it loads again after a backoff, never stays blank.
            scheduleHeldCrashRetry()
        }
        onCrash?(self, reloading)
    }

    /// Brings back a page whose process ended, in a new process, and forgets its crashes (the
    /// host's automatic retry, or the crash notice's Reload). Chromium reloads the tab (a new
    /// renderer); WebKit loads the document, which starts a new web content process (a `reload()`
    /// does nothing for a view whose process ended before its document committed: it has no URL).
    public func reloadAfterCrashes() {
        if reloadCause == nil { reloadCause = .crashRetry }
        crashReloads = PageCrashReloads()
        holdsCrash = false
        endHeldCrashRetry(resetBackoff: true)
        guard chromiumSession == nil else { return reloadPage() }
        // Chromium ended while the notice showed: the page reopens in WebKit now.
        webKitLoadsOnReload = false
        onDocumentWillChange?(.reload)
        documentStarted()
        webView.load(URLRequest(url: descriptor.url(route: route)))
    }
}
