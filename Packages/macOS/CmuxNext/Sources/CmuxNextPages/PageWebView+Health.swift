public import AppKit
import CmuxNextSettings
import CmuxNextWakeups
import WebKit

/// App health's page half on the host (the shared health contract, part kind `page`): the page view
/// reports what it sees, and the App's feed turns it into the Rust health model's signals. This
/// module has no daemon and no health model, so it only calls the feed of the page host the view was
/// made with (``PageWebView/healthFeed``, ``PageChromiumHosting/healthFeed``).
@MainActor
public protocol PageHealthFeed: AnyObject {
    /// The page's heartbeat (`cmux.page.heartbeat`), with the key and pointer presses it handled.
    /// `resting`: its last beat before a rest; it beats again when something happens in it (input, a
    /// scroll, an edit, a host call) or it is shown, and its silence until then is no hang.
    func pageBeat(_ page: PageWebView, handled: UInt64, resting: Bool)
    /// Whether a page's `rest` beat stops the timing of its silence here (the linked health model
    /// knows rest beats); false keeps the page beating every 2 s, as before rests.
    var takesRestBeats: Bool { get }
    /// A real key or mouse event reached the page's view (its first since the last beat matters).
    func pageInput(_ page: PageWebView)
    /// The page's view may have been shown or hidden; read ``PageWebView/isShownForHealth``.
    func pageVisibilityChanged(_ page: PageWebView)
    /// The page's document started loading: a navigation the host started (a reload for a web source
    /// change, crash recovery, a repair) or a main-frame load WebKit began. The page loads and is not
    /// hung until ``pageLoaded(_:)``.
    func pageNavigationStarted(_ page: PageWebView)
    /// A document finished loading.
    func pageLoaded(_ page: PageWebView)
    /// A main-frame load failed (not a cancelled one).
    func pageLoadFailed(_ page: PageWebView)
    /// The page's web content process or renderer ended.
    func pageCrashed(_ page: PageWebView)
    /// The page drew a long frame while visible: busy, not dead (``PageWebView/reportBusy()``).
    func pageBusy(_ page: PageWebView)
    /// The renderer of the page's Chromium tab stopped answering (true) or answers again (false).
    func pageRenderer(_ page: PageWebView, unresponsive: Bool)
    /// The tab closed: the page is gone for good.
    func pageClosed(_ page: PageWebView)
}

extension PageWebView {
    /// This view's health part (`page:<instance>`, the `debug.page` instance).
    public var healthPartID: String { "page:\(PageRegistry.instance(of: self))" }

    /// The page in plain words for the health indicator ("Agent chat" for `agent-chat`).
    public var healthLabel: String {
        let words = descriptor.resource.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    /// Whether the person can see the page now: in a window that is on screen (not occluded, not in
    /// the Dock), under no hidden ancestor, and not told it is hidden in Chromium (a clear ancestor, the
    /// off-screen parking: ``setChromiumVisibility(_:)``). A page that cannot be seen stops its heartbeat
    /// (the document is hidden), so health never times it. A Chromium page told it is hidden was timed
    /// here, read as silent and reloaded every 10 s at idle (cmux20-bench, 2026-11-25).
    public var isShownForHealth: Bool {
        guard let window, !isHiddenOrHasHiddenAncestor, !isParkedSpare, !isDrawnAway,
              chromiumSession?.toldHidden != true else { return false }
        return window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
    }

    /// The page's own report of a long frame while visible (its `long-frame` lines): its thread runs, so
    /// app health holds a reload of a page that missed its beats and its probe under load.
    public func reportBusy() { healthFeed?.pageBusy(self) }

    /// App health's `reloadPage`: the page saves its scroll and draft (`cmux.page.save_state`, waited
    /// for at most `saveWait`; a hung page cannot answer, and its last autosave is used), then the
    /// document reloads in whichever engine shows it. Never blocks: the wait is a suspension.
    /// False when it did not reload: the page closed, or holds unsaved edits once the save wait ends.
    @discardableResult
    public func reloadKeepingState(saveWait: Duration = .milliseconds(500)) async -> Bool {
        guard !isClosed else { return false }
        // A document that never loaded or whose process ended has nothing to save, and a WebKit
        // `reload()` of a view whose process ended does nothing: load it in a new process.
        guard loaded else {
            // A crashed page its host holds (``holdsCrash``) is the host's to bring back.
            guard !declinesCrashRepair("reloadPage") else { return false }
            reloadCause = .appHealth
            reloadAfterCrashes()
            return true
        }
        await saveState(within: saveWait)
        // An edit that came while the page saved (a hung page that answers again) is not reloaded away.
        guard !isClosed, !holdsEdits else { return false }
        reloadCause = .appHealth
        reloadPage()
        return true
    }

    /// The person's reload (Cmd-R in an agent chat, "Agent Chat: Reload"; Leo, 2026-11-22: "apparently i cant cmd r
    /// to refresh an agent page"): the page saves its scroll and draft (at most `saveWait`), then reloads under a
    /// picture of itself that fades once the new document settled, so the pane never blanks. A page whose document
    /// never loaded or whose process ended loads again in a new process.
    public func reloadForPerson(saveWait: Duration = .milliseconds(500)) async {
        guard !isClosed else { return }
        reloadCause = .user
        guard loaded else { return reloadAfterCrashes() }
        await saveState(within: saveWait)
        guard !isClosed, !Task.isCancelled else { return }
        // The web layer watcher's reloader: one owner of every page's reload cover.
        WebDevOverrideWatcher.shared.pageReload.reloadUnderCover(self)
    }

    /// App health's `probePage`: whether the page's thread still runs, asked before any reload. The page
    /// saves its scroll and draft (`cmux.page.save_state`, harmless) and answers; true when it answered
    /// within `wait`. A visible page Chromium throttles (its frames a second apart while the window's
    /// occlusion flaps) beats late but answers this, so it is not reloaded under the person (Leo's chat,
    /// 2026-11-29 06:29:19Z). False when it closed or did not answer.
    public func probe(within wait: Duration = .milliseconds(1500)) async -> Bool {
        guard !isClosed, loaded else { return false }
        return await saveState(within: wait)
    }

    /// Asks the page to save its scroll and draft (`cmux.page.save_state`) and returns when it answered or after
    /// `saveWait` (a hung page cannot answer; its last autosave is used). Never blocks: the wait is a suspension.
    /// True when the page answered before the wait ended.
    @discardableResult
    private func saveState(within saveWait: Duration) async -> Bool {
        let done = PageHealthOnce()
        // task-owner: one save request; ends with the page's reply or its reset (the reload that follows).
        Task { [weak self] in
            let reply = try? await self?.router.callPage(PageNativeOp.pageSaveState, params: .object([:]))
            done.finish(answered: reply != nil)
        }
        let deadline = DemandTimer(owner: "page.health.saveState")
        // wakeup-allow: one bound on the save request, cancelled when the page answers first.
        deadline.schedule(after: saveWait) { @MainActor in done.finish(answered: false) }
        let answered = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in done.hold(continuation) }
        deadline.cancel()
        return answered
    }

    /// App health's `restartRenderer`: ends the page's renderer and brings the page back in a new
    /// one. Chromium: the tab's own unresponsive-renderer answer (terminate), then its reload.
    /// WebKit: its web content process ends (WebKit's `_killWebContentProcess`) and the crash path
    /// reloads it (``contentProcessTerminated()``); a WebKit without that call loads the document again.
    /// False when it did nothing: the page closed, or crashed and its host holds it (``holdsCrash``).
    @discardableResult
    public func restartRenderer() -> Bool {
        guard !isClosed else { return false }
        guard loaded else {
            guard !declinesCrashRepair("restartRenderer") else { return false }
            reloadAfterCrashes()
            return true
        }
        rendererRestartPending = true
        if let chromiumPage {
            // At once, not through the bridge's navigate (which waits on the renderer to turn the
            // Runtime domain on): the new document gets the binding with its commit.
            chromiumPage.restartRenderer()
            return true
        }
        if !killWebContentProcess() {
            rendererRestartPending = false
            reloadAfterCrashes()
        }
        return true
    }

    /// Whether app health's `repair` of this unloaded page must not run: its process ended and its host
    /// holds it (the crash notice, the agent chat's own retry). A health reload here loaded the page under
    /// the notice and reset its crash count (``reloadAfterCrashes()``), so a page that crashes as it loads
    /// came back every few minutes forever instead of resting on the notice (hq#27887, class 2). Logged
    /// with the crash's reason: the refusal names its cause.
    private func declinesCrashRepair(_ repair: String) -> Bool {
        guard holdsCrash else { return false }
        let termination = lastTermination ?? .unknown
        logger.error("page \(self.descriptor.id, privacy: .public) health \(repair, privacy: .public) declined: the page crashed (reason=\(termination.reason.rawValue, privacy: .public) pid=\(termination.pid)) and its host holds it for Reload")
        return true
    }

    /// Ends this page's WebContent process: SIGKILL to its pid, which WebKit reports as the process ending
    /// (`webViewWebContentProcessDidTerminate`). On macOS 27 WebKit's `_killWebContentProcess` returned and
    /// the process still ran 30 s later, so the restart never reloaded the page; it stays only for a page
    /// whose pid WebKit does not give. False when neither can end it.
    func killWebContentProcess() -> Bool {
        guard let webView = webViewIfLoaded else { return false }
        let pid = PageTermination.webContentPid(of: webView)
        if pid > 0, kill(pid, SIGKILL) == 0 { return true }
        let selector = NSSelectorFromString("_killWebContentProcess")
        guard webView.responds(to: selector) else { return false }
        webView.perform(selector)
        return true
    }

    /// Debug builds only: allows the page's fault injection (`window.__cmuxHealthInjectAllowed`, read by
    /// webviews/src/pages/shared/pageHealth.ts before page code runs), at the start of every document.
    func allowHealthInjection() {
        #if DEBUG
        webViewIfLoaded?.configuration.userContentController.addUserScript(
            WKUserScript(source: "window.__cmuxHealthInjectAllowed = true;", injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        #endif
    }

    /// Debug fault injection (`debug.health.inject`, Debug and tagged builds): the page's own
    /// `__cmuxHealthInject({fault: "hang"})`, which exists only when the host allowed it before page
    /// code ran (``allowHealthInjection()``). Returns whether the page has the function.
    public func injectHealthHang() async -> Bool {
        let script = "if (typeof window.__cmuxHealthInject !== 'function') { return false; } window.__cmuxHealthInject({fault: 'hang'}); return true;"
        return await callPageFunction(script) as? Bool == true
    }
}

/// Resumes a wait once, from whichever of its ends comes first (also one that came before the wait),
/// with whether the page answered.
@MainActor
private final class PageHealthOnce {
    private var continuation: CheckedContinuation<Bool, Never>?
    private var result: Bool?

    func hold(_ continuation: CheckedContinuation<Bool, Never>) {
        if let result { continuation.resume(returning: result) } else { self.continuation = continuation }
    }

    func finish(answered: Bool) {
        guard result == nil else { return }
        result = answered
        continuation?.resume(returning: answered)
        continuation = nil
    }
}
