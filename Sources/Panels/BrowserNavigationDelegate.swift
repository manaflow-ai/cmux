import CmuxCloud
import AppKit
import CmuxBrowser
import CmuxCore
import CmuxSettings
import Foundation
import WebKit

@MainActor final class BrowserNavigationDelegate: NSObject, WKNavigationDelegate {
    enum PolicyCancellationKind { case terminal(restoreAttemptID: UUID?) }
    private let subframeDownloadIntents = BrowserSubframeDownloadIntentTracker()
    private let externalNavigationPolicy = BrowserExternalNavigationPolicy(
        trustedOrigin: AuthEnvironment.appWebOrigin
    )
    private let externalNavigationHandler: BrowserExternalNavigationHandler
    private var shouldPrintAfterCurrentNavigationFinishes = false
    var didStartProvisionalNavigation: (@MainActor (WKWebView, WKNavigation?) -> Void)?
    var didCommit: (@MainActor (WKWebView, WKNavigation?) -> Void)?
    var didFinish: (@MainActor (WKWebView) -> Void)?
    var didFailNavigation: (@MainActor (WKWebView, String, String, WKNavigation?) -> Void)?
    var didCancelProvisionalNavigation: (@MainActor (WKWebView, WKNavigation?) -> Void)?
    var didChooseMainFrameDownloadPolicy: (@MainActor (WKWebView, WKNavigation?) -> Void)?
    var didInterruptProvisionalNavigationByPolicy: (@MainActor (WKWebView, WKNavigation?) -> Bool)?
    var didCancelNavigationPolicy: (@MainActor (WKWebView, PolicyCancellationKind) -> Void)?
    var didBecomeDownload: (@MainActor (WKWebView, Bool, UUID?) -> Void)?
    var didTerminateWebContentProcess: (@MainActor (WKWebView) -> Void)?
    var handleBlockedURLAllowlistNavigation: (@MainActor (URL, WKWebView) -> Void)?
    var openInNewTab: (@MainActor (URL) -> Void)?
    var openLinkInMarkdownViewer: (@MainActor (URL) -> Bool)?
    var openAppLinkInBrowserSplit: (@MainActor (URL) -> Bool)?
    var requestNavigation: (@MainActor (URLRequest, BrowserInsecureHTTPNavigationIntent, (@MainActor (WKNavigation?) -> Void)?) -> Void)?
    var presentAlert: BrowserAlertPresenter = browserPresentAlert
    var shouldBlockInsecureHTTPNavigation: (@MainActor (URL) -> Bool)?
    var shouldBlockInsecureHTTPSubframeDownload: (@MainActor (URL) -> Bool)?
    var handleBlockedInsecureHTTPNavigation: (@MainActor (URLRequest, BrowserInsecureHTTPNavigationIntent) -> Void)?
    var handleDroppedFileNavigation: (@MainActor ([URL]) -> Bool)?
    var currentRestoreAttemptID: (@MainActor () -> UUID?)?
    var terminalPolicyCancellationReporter: (@MainActor (WKNavigationAction, WKWebView) -> @MainActor () -> Void)?
    var willReplaceNavigationForUserAgentPolicy: (@MainActor (WKWebView, WKNavigation?) -> Void)?
    var didReplaceNavigationForUserAgentPolicy: (@MainActor (WKWebView, WKNavigation?, WKNavigation?) -> Void)?
    var didRenderPDFDocument: (@MainActor (URL, Bool) -> Void)?
    var didClearPDFDocument: (@MainActor () -> Void)?
    /// Direct reference to the download delegate - must be set synchronously in didBecome callbacks.
    var downloadDelegate: WKDownloadDelegate?
    /// Last attempted navigation URL, used to preserve the omnibar URL after provisional failures.
    var lastAttemptedURL: URL?
    private(set) var activeErrorPageDisplayURL: URL?
    private(set) var activePolicyBlockedURL: URL?
    private let basicAuthPromptCoordinator = BrowserHTTPBasicAuthPromptCoordinator()
    private let clientCertificateAuthenticationController = BrowserClientCertificateAuthenticationController()
    weak var owner: BrowserPanel?
    private let sslBypassState = BrowserSSLTrustBypassState()
    private var lastAttemptedRequest: URLRequest?
    private var lastAttemptedRequestWasDiscardedForReplay = false
    private var acceptsSSLTrustBypassMessages = false
    private var activeSSLTrustBypassErrorPageFailedURL: String?
    private var activeSSLTrustBypassReplayRequest: URLRequest?
    private var activeSSLTrustBypassErrorPageRetryRequest: URLRequest?
    private var pendingMainFrameDownloadRestoreAttemptID: UUID?
    private var trustedInternalNavigationURL: URL?
    // WKNavigation is WebKit's only public identity linking a load to its lifecycle callbacks.
    private var activeMainFrameNavigation: WKNavigation?
    // Transient-failure auto-retry for loopback main-frame navigations: a dev
    // server restarting, or the shared WebKit networking process whose
    // per-host HTTP/1.1 pool is pinned by long-lived SSE/HMR connections,
    // fails "connection refused" while curl succeeds. One or two quick
    // retries recover both without showing the misleading error page.
    private var loopbackAutoRetryAttemptCount = 0
    private var loopbackAutoRetryFailedURL: String?
    private var loopbackAutoRetryTask: Task<Void, Never>?
    /// Backoff schedule; tests shrink it to keep suites fast.
    /// One quick retry, then one longer one — enough to survive a dev-server
    /// restart or a draining connection pool without hiding real failures.
    var loopbackAutoRetryDelays: [TimeInterval] = [1.5, 4.0]

    init(
        externalNavigationHandler: BrowserExternalNavigationHandler
    ) {
        self.externalNavigationHandler = externalNavigationHandler
        super.init()
    }

    func cancelPendingAuthenticationPrompts(allowFuturePrompts: Bool = false) {
        basicAuthPromptCoordinator.cancelAll(allowFuturePrompts: allowFuturePrompts)
        clientCertificateAuthenticationController.cancelAll(allowFuturePrompts: allowFuturePrompts)
    }

    func recordAttemptedRequest(_ request: URLRequest, displayURL: URL? = nil) {
        sslBypassState.beginObservingServerTrustForNavigation()
        acceptsSSLTrustBypassMessages = false
        activeSSLTrustBypassErrorPageFailedURL = nil
        activeSSLTrustBypassReplayRequest = nil
        activeSSLTrustBypassErrorPageRetryRequest = nil
        activeErrorPageDisplayURL = nil
        activePolicyBlockedURL = nil
        lastAttemptedURL = displayURL ?? request.url
        if sslBypassState.canRetainRequestForReplay(request) {
            lastAttemptedRequest = request
            lastAttemptedRequestWasDiscardedForReplay = false
        } else {
            lastAttemptedRequest = nil
            lastAttemptedRequestWasDiscardedForReplay = true
        }
    }

    func clearAttemptedRequest(discardPendingBypasses: Bool = false) {
        if discardPendingBypasses {
            sslBypassState.clearPendingBypasses()
            acceptsSSLTrustBypassMessages = false
            activeSSLTrustBypassErrorPageFailedURL = nil
        }
        activeSSLTrustBypassReplayRequest = nil
        activeSSLTrustBypassErrorPageRetryRequest = nil
        activeErrorPageDisplayURL = nil
        activePolicyBlockedURL = nil
        lastAttemptedRequest = nil
        lastAttemptedRequestWasDiscardedForReplay = false
        lastAttemptedURL = nil
    }

    func clearSSLTrustState() {
        sslBypassState.clearAllTrustState()
        acceptsSSLTrustBypassMessages = false
        activeSSLTrustBypassErrorPageFailedURL = nil
        activeSSLTrustBypassReplayRequest = nil
        activeSSLTrustBypassErrorPageRetryRequest = nil
        activeErrorPageDisplayURL = nil
        activePolicyBlockedURL = nil
        lastAttemptedRequest = nil
        lastAttemptedRequestWasDiscardedForReplay = false
        lastAttemptedURL = nil
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        activeMainFrameNavigation = navigation
        (webView as? CmuxWebView)?.clearTrustedInternalNavigationGrants()
        lastAttemptedURL = lastAttemptedURL ?? webView.url ?? lastAttemptedRequest?.url
        // A navigation to a different URL supersedes the pending retry. Our
        // own retry has already recorded the retry URL as the attempted one,
        // so a mismatch means the user (or panel) started something else.
        if loopbackAutoRetryTask != nil,
           let attempted = lastAttemptedURL?.absoluteString,
           loopbackAutoRetryFailedURL != nil,
           attempted != loopbackAutoRetryFailedURL {
            cancelLoopbackAutoRetry(resetBudget: false)
        }
        shouldPrintAfterCurrentNavigationFinishes = false
        didClearPDFDocument?()
        didStartProvisionalNavigation?(webView, navigation)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        let isCurrentNavigation = isCurrentMainFrameNavigation(navigation)
        if isCurrentNavigation {
            cancelLoopbackAutoRetry(resetBudget: true)
        }
        if activeSSLTrustBypassReplayRequest != nil || activeSSLTrustBypassErrorPageRetryRequest != nil {
            clearAttemptedRequest(discardPendingBypasses: true)
        }
        didCommit?(webView, navigation)
        if isCurrentNavigation, let committedURL = webView.url {
            // The response callback consumes the one-shot delegate marker
            // before commit; the panel keeps the pending marker until this
            // point so document trust survives WebView replacement.
            owner?.commitTrustedLocalFileNavigation(committedURL)
            owner?.clearTrustedLocalFileDocumentIfNeeded(for: committedURL)
        }
        if isCurrentNavigation {
            trustedInternalNavigationURL = nil
        }
        clearActiveMainFrameNavigation(ifMatching: navigation)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let isCurrentNavigation = isCurrentMainFrameNavigation(navigation)
        didFinish?(webView)
        if isCurrentNavigation, let finishedURL = webView.url {
            owner?.commitTrustedLocalFileNavigation(finishedURL)
            owner?.clearTrustedLocalFileDocumentIfNeeded(for: finishedURL)
        }
        if isCurrentNavigation {
            trustedInternalNavigationURL = nil
        }
        clearActiveMainFrameNavigation(ifMatching: navigation)
        if shouldPrintAfterCurrentNavigationFinishes {
            shouldPrintAfterCurrentNavigationFinishes = false
            webView.cmuxRunPrintOperation()
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let isCurrentNavigation = isCurrentMainFrameNavigation(navigation)
        NSLog("BrowserPanel navigation failed: %@", error.localizedDescription)
        // Treat committed-navigation failures the same as provisional ones so
        // stale favicon/title state from the prior page gets cleared.
        let failedURL = webView.url?.absoluteString ?? ""
        didFailNavigation?(webView, failedURL, error.localizedDescription, navigation)
        if isCurrentNavigation {
            owner?.failTrustedLocalFileNavigation()
            (webView as? CmuxWebView)?.clearTrustedInternalNavigationGrants()
            trustedInternalNavigationURL = nil
        }
        clearActiveMainFrameNavigation(ifMatching: navigation)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let isCurrentNavigation = isCurrentMainFrameNavigation(navigation)
        if isCurrentNavigation {
            trustedInternalNavigationURL = nil
            owner?.failTrustedLocalFileNavigation()
            (webView as? CmuxWebView)?.clearTrustedInternalNavigationGrants()
        }
        let nsError = error as NSError
        NSLog("BrowserPanel provisional navigation failed: %@", error.localizedDescription)

        // Cancelled navigations (e.g. rapid typing) are not real errors.
        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
            didCancelProvisionalNavigation?(webView, navigation)
            clearActiveMainFrameNavigation(ifMatching: navigation)
            return
        }

        // "Frame load interrupted" (WebKitErrorDomain code 102) can result from
        // several policy transfers. Only an explicit .download decision is success.
        if nsError.domain == "WebKitErrorDomain", nsError.code == 102 {
            let isDownload = didInterruptProvisionalNavigationByPolicy?(webView, navigation) == true
            if !isDownload {
                didCancelProvisionalNavigation?(webView, navigation)
            }
            clearActiveMainFrameNavigation(ifMatching: navigation)
            return
        }

        let failedURL = nsError.userInfo[NSURLErrorFailingURLStringErrorKey] as? String
            ?? lastAttemptedURL?.absoluteString
            ?? ""
        didFailNavigation?(webView, failedURL, error.localizedDescription, navigation)
        clearActiveMainFrameNavigation(ifMatching: navigation)
        if isCurrentNavigation,
           shouldAutoRetryLoopbackConnectionFailure(nsError, failedURL: failedURL) {
            scheduleLoopbackAutoRetry(webView: webView, failedURL: failedURL)
            return
        }
        loadErrorPage(
            in: webView,
            failedURL: failedURL,
            retry: retryForFailedNavigation(failedURL: failedURL),
            error: nsError
        )
    }

    func webView(
        _ webView: WKWebView,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if owner?.refusesProxyAuthenticationChallenges == true {
            let disposition = ManagedProxySessionDelegate.disposition(for: challenge.protectionSpace)
            if disposition == .cancelAuthenticationChallenge {
                completionHandler(disposition, nil)
                return
            }
        }

        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust,
           BrowserSSLTrustScope(protectionSpace: challenge.protectionSpace) != nil {
            if sslBypassState.isBypassed(protectionSpace: challenge.protectionSpace, serverTrust: trust) {
                completionHandler(.useCredential, URLCredential(trust: trust))
                return
            }
            sslBypassState.recordObservedServerTrust(trust, for: challenge.protectionSpace)
        }

        // A tab a REPL session drives has nobody to answer a prompt.
        if let panel = owner,
           let answer = BrowserReplTabAttachments.shared.attachment(for: panel.id)?.answerAuthenticationChallenge(challenge) {
            completionHandler(answer.0, answer.1)
            return
        }

        if basicAuthPromptCoordinator.handle(
            challenge: challenge,
            startPrompt: { [presentAlert, owner] finishPrompt, registerCancelPrompt in
                browserHandleHTTPBasicAuthenticationChallenge(
                    in: webView,
                    challenge: challenge,
                    presentAlert: presentAlert,
                    browserPanel: owner,
                    registerCancelPrompt: registerCancelPrompt,
                    completionHandler: finishPrompt
                )
            },
            completionHandler: completionHandler
        ) {
            return
        }

        if clientCertificateAuthenticationController.handle(
            challenge: challenge,
            in: webView,
            presentAlert: { [weak owner, presentAlert] alert, webView, completion, cancel in
                if let owner {
                    owner.presentMobileClientCertificateAlert(
                        alert,
                        webView: webView,
                        completion: completion,
                        cancel: cancel
                    )
                } else {
                    presentAlert(alert, webView, completion, cancel)
                }
            },
            completionHandler: completionHandler
        ) {
            return
        }

        completionHandler(.performDefaultHandling, nil)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
#if DEBUG
        cmuxDebugLog("browser.webcontent.terminated panel=\(String(describing: self))")
#endif
        didTerminateWebContentProcess?(webView)
    }

    private func retryForFailedNavigation(failedURL: String) -> BrowserErrorPageRetry {
        if let lastAttemptedRequest {
            guard lastAttemptedRequest.url != nil,
                  lastAttemptedRequest.browserMatchesFailedNavigationURLString(failedURL) else {
                return lastAttemptedRequest.browserCanReloadWithURLOnly ? .urlOnly : .disabled
            }
            return .request(lastAttemptedRequest)
        }
        if lastAttemptedRequestWasDiscardedForReplay {
            return .disabled
        }
        return .urlOnly
    }

    func activeErrorPageRetry() -> BrowserErrorPageRetry? {
        guard activePolicyBlockedURL == nil else { return .disabled }
        guard let failedURL = activeErrorPageDisplayURL?.absoluteString else { return nil }
        return retryForFailedNavigation(failedURL: failedURL)
    }

    private func loadErrorPage(in webView: WKWebView, failedURL: String, retry: BrowserErrorPageRetry, error: NSError) {
        activeSSLTrustBypassReplayRequest = nil
        activeSSLTrustBypassErrorPageRetryRequest = nil
        activeErrorPageDisplayURL = URL(string: failedURL)
        let canBypass = BrowserErrorPage(
            failedURL: failedURL,
            retry: retry,
            error: error,
            sslBypassState: sslBypassState
        ).load(in: webView)
        acceptsSSLTrustBypassMessages = canBypass
        activeSSLTrustBypassErrorPageFailedURL = canBypass ? failedURL : nil
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        let decisionHandler = BrowserNavigationActionDecisionHandler(
            decisionHandler,
            fallbackPolicy: WKNavigationActionPolicy.cancel,
            label: "BrowserNavigationDelegate.navigationAction"
        ).closure

        // Who makes each opaque document (data:, about:, an opaque blob:):
        // a browser REPL session's domain policy judges it by its maker.
        BrowserReplDocumentProvenance.note(navigationAction, in: webView)

        // While a browser REPL session's guarded input or capture is in
        // flight in this web view, no child frame loads a new document: the
        // frame gate judged the frames before it started
        // (BrowserReplSubframeLoadHold). The navigation is decided once
        // that ends.
        if BrowserReplSubframeLoadHold.shared.holdsBack(navigationAction.targetFrame, in: webView, until: { [weak self, weak webView] in
            // A dropped decision cancels (the guard's fallback).
            guard let self, let webView else { return }
            self.webView(webView, decidePolicyFor: navigationAction, decisionHandler: decisionHandler)
        }) {
            return
        }

        // A download this navigation becomes goes to a browser REPL session
        // only when that session's own input started it (a user's tab); the
        // claim is bound to this navigation, not its URL.
        if let owner {
            BrowserReplTabAttachments.shared.noteNavigationAction(navigationAction, panelID: owner.id)
        }

        // A tab a browser REPL session created loads nothing while the
        // session's content rules for its latest policy compile: the page
        // would load its subresources under the previous rules. The
        // navigation is judged once they are on the tab, and refused when
        // WebKit refused them (BrowserReplNavigationGuard.hold).
        if let owner {
            switch BrowserReplNavigationGuard.shared.hold(panelID: owner.id, url: navigationAction.request.url) {
            case .none:
                break
            case .refused:
                decisionHandler(.cancel)
                return
            case .untilRulesSettle(let sessionID):
                BrowserReplNavigationGuard.shared.whenRulesSettle(sessionID: sessionID) { [weak self, weak webView] in
                    // A dropped decision cancels (the guard's fallback).
                    guard let self, let webView else { return }
                    self.webView(webView, decidePolicyFor: navigationAction, decisionHandler: decisionHandler)
                }
                return
            }
        }

        // A tab a browser REPL session created (and its popups) loads local
        // files, in any frame, only from the session's own directories.
        if let url = navigationAction.request.url,
           let owner,
           BrowserReplNavigationGuard.shared.cancelsLocalFile(panelID: owner.id, url: url) {
            decisionHandler(.cancel)
            return
        }

        // A load of a file a browser REPL session governs, in any frame,
        // also one WebKit starts itself (back/forward, a reload, a restored
        // page, a link, a child frame), is checked now, before the browser
        // opens the file, and its response commits only while the file is
        // still where this check found it (BrowserReplPinnedFileLoads).
        if let targetFrame = navigationAction.targetFrame,
           let url = navigationAction.request.url,
           url.isFileURL,
           let owner,
           !BrowserReplNavigationGuard.shared.pinsFileNavigation(
               panelID: owner.id,
               url: url,
               isMainFrame: targetFrame.isMainFrame,
               in: webView
           ) {
            decisionHandler(.cancel)
            return
        }

        let hasRecentMiddleClickIntent = CmuxWebView.hasRecentMiddleClickIntent(for: webView)
        let shouldOpenInNewTab = browserNavigationShouldOpenInNewTab(
            navigationType: navigationAction.navigationType,
            modifierFlags: navigationAction.modifierFlags,
            buttonNumber: navigationAction.buttonNumber,
            hasRecentMiddleClickIntent: hasRecentMiddleClickIntent
        )
        let navigationIntent: BrowserInsecureHTTPNavigationIntent = shouldOpenInNewTab ? .newTab : .currentTab

        // A browser REPL session's domain policy: a tab the session created
        // never loads a page the policy blocks (links, redirects, scripts).
        if navigationAction.targetFrame?.isMainFrame == true,
           let url = navigationAction.request.url,
           let owner,
           BrowserReplNavigationGuard.shared.cancels(panelID: owner.id, url: url, initiator: navigationAction.browserReplSourceDocument) {
            decisionHandler(.cancel)
            return
        }

        // A link, redirect or script navigation to loopback in a managed SSH
        // workspace goes to the SSH host, never this Mac's same-port service.
        if navigationAction.targetFrame?.isMainFrame == true,
           let url = navigationAction.request.url,
           let owner, owner.owningWorkspaceRoutesThroughSSHTui,
           let model = owner.cloudAccess.model,
           model.route == .loopback,
           BrowserURLAllowlistPolicy(defaults: .standard).allows(url),
           let serviceURL = owner.sshLoopbackServiceURL(for: url),
           owner.cloudAccess.owns(serviceURL),
           let listenerURL = model.url(for: url),
           listenerURL != url {
            // A service may redirect back to its canonical localhost origin.
            // Once this pane owns a live forward, rewrite that request to the
            // existing listener instead of reconfiguring the route and
            // reloading the forward indefinitely. Keep the original method,
            // headers, and body intact. Preserve the service Host as well: a
            // number of dev servers redirect a loopback listener back to
            // localhost when the forwarded request presents the listener's
            // ephemeral host, which would otherwise repeat this interception.
            var request = navigationAction.request
            request.url = listenerURL
            if let host = serviceURL.host {
                let hostValue = host.contains(":") ? "[\(host)]" : host
                let port = serviceURL.port.map { ":\($0)" } ?? ""
                request.setValue(hostValue + port, forHTTPHeaderField: "Host")
            }
            decisionHandler(.cancel)
            requestNavigation?(request, navigationIntent, nil)
            return
        }

        if navigationAction.targetFrame?.isMainFrame == true,
           let url = navigationAction.request.url,
           let owner, owner.owningWorkspaceRoutesThroughSSHTui,
           owner.sshLoopbackServiceURL(for: url) != nil {
            decisionHandler(.cancel)
            requestNavigation?(navigationAction.request, navigationIntent, nil)
            return
        }

        if navigationAction.targetFrame?.isMainFrame == true,
           let url = navigationAction.request.url,
           BrowserURLAllowlistPolicy(defaults: .standard).allows(url),
           let rewritten = owner?.cloudAccess.rewrittenLoopbackURL(url), rewritten != url {
            var request = navigationAction.request
            request.url = rewritten
            decisionHandler(.cancel)
            requestNavigation?(request, .currentTab, nil)
            return
        }

        if let url = navigationAction.request.url,
           url.scheme == "cmux-browser-action",
           url.host == "bypass-ssl" {
            decisionHandler(.cancel)
            handleSSLTrustBypassAction(url, in: webView)
            return
        }

        // Authenticated cmux app links carry an in-process handoff action.
        // Consume them before generic URL rules so a broad external pattern
        // cannot divert the signed-in split placement to LaunchServices.
        // In a tab a browser REPL session drives, only the user's own click
        // opens the split; any other activation loads the link in the tab.
        if navigationAction.navigationType == .linkActivated,
           navigationAction.targetFrame?.isMainFrame != false,
           let url = navigationAction.request.url,
           let appLink = BrowserAppLinkOpenRequest(
               url: url,
               webOrigin: AuthEnvironment.appSessionHandoffOrigin
           ),
           BrowserReplNavigationGuard.shared.allowsExternal(panelID: owner?.id, action: navigationAction, target: .appLink),
           openAppLinkInBrowserSplit?(appLink.destinationURL) == true {
            clearAttemptedRequest(discardPendingBypasses: true)
            let reportTerminalCancellation: @MainActor () -> Void = terminalPolicyCancellationReporter?(
                navigationAction,
                webView
            ) ?? {}
            reportTerminalCancellation()
#if DEBUG
            cmuxDebugLog(
                "browser.nav.decidePolicy.action kind=openAppLinkInBrowserSplit " +
                "url=\(browserNavigationDebugURL(appLink.destinationURL))"
            )
#endif
            decisionHandler(.cancel)
            return
        }

        // A tab a browser REPL session drives hands a link to the external
        // browser only when the user activated it there: an agent's click
        // or the page's own activation loads in the tab, under its guards.
        if let url = navigationAction.request.url,
           BrowserReplNavigationGuard.shared.allowsExternal(panelID: owner?.id, action: navigationAction, target: .configuredBrowser) {
            let openResult = externalNavigationHandler.openConfiguredExternallyResult(
                url,
                navigationType: navigationAction.navigationType,
                targetFrameIsMain: navigationAction.targetFrame?.isMainFrame,
                onOpened: { [self] in
                    clearAttemptedRequest(discardPendingBypasses: true)
                    let reportTerminalCancellation: @MainActor () -> Void = terminalPolicyCancellationReporter?(
                        navigationAction,
                        webView
                    ) ?? {}
                    reportTerminalCancellation()
                }
            )
            switch openResult {
            case .failed:
                clearAttemptedRequest(discardPendingBypasses: true)
                let reportTerminalCancellation: @MainActor () -> Void = terminalPolicyCancellationReporter?(
                    navigationAction,
                    webView
                ) ?? {}
                reportTerminalCancellation()
                decisionHandler(.cancel)
                browserPresentExternalNavigationFailure(
                    for: url,
                    in: webView,
                    presentAlert: presentAlert
                )
                return
            case .notConfigured:
                break
            case .opened:
#if DEBUG
                cmuxDebugLog(
                    "browser.nav.decidePolicy.action kind=openConfiguredExternalURL " +
                    "url=\(browserNavigationDebugURL(url))"
                )
#endif
                decisionHandler(.cancel)
                return
            }
        }

        if let url = navigationAction.request.url {
            let isMainFrame = navigationAction.targetFrame?.isMainFrame != false
            let isTrustedInternal = trustedInternalNavigation(for: url, in: webView)
            if isMainFrame, !isTrustedInternal {
                (webView as? CmuxWebView)?.clearTrustedInternalNavigationGrants()
            }
            let isTrustedDocument = isMainFrame && url.isFileURL
                && owner?.isTrustedLocalFileDocument(url) == true
            if !isTrustedInternal,
               !isTrustedDocument,
               url.scheme?.lowercased() != AuthEnvironment.callbackScheme.lowercased(),
               !BrowserURLAllowlistPolicy(defaults: .standard).allows(url) {
                decisionHandler(.cancel)
                if isMainFrame {
                    blockURLAllowlistNavigation(url, in: webView)
                }
                return
            }
        }

        if let url = navigationAction.request.url,
           BrowserFileDropNavigationGuard.isDropFallbackNavigation(
               url: url,
               isMainFrame: navigationAction.targetFrame?.isMainFrame == true,
               navigationType: navigationAction.navigationType
           ),
           let droppedURLs = BrowserFileDropNavigationGuard.shared.consumeDropNavigation(webView: webView, url: url),
           handleDroppedFileNavigation?(droppedURLs) == true {
#if DEBUG
            cmuxDebugLog("browser.nav.decidePolicy.action kind=dropFilePreview url=\(browserNavigationDebugURL(url))")
#endif
            decisionHandler(.cancel)
            return
        }

        let replAttachment = owner.flatMap { BrowserReplTabAttachments.shared.attachment(for: $0.id) }
        let ownerID = owner?.id
        let opener = replAttachment == nil ? nil : navigationAction.browserReplSourceDocument
        let openRequestInNewTab: (URLRequest) -> Void = { [requestNavigation, openInNewTab] request in
            // A REPL session sees the new tab as a popup it can attach to,
            // when it passes as an untrusted navigation (popupRoute).
            if let replAttachment, let ownerID {
                switch BrowserReplNavigationGuard.shared.popupRoute(panelID: ownerID, url: request.url, opener: opener) {
                case .refused:
                    return
                case .browser:
                    // Not the user's tab in front of them: a background tab.
                    if replAttachment.opensPopupsInBackground,
                       replAttachment.handlePopup(request: request, announce: false) { return }
                case .session:
                    // A tab that could not open (for example, the user
                    // turned the browser off) refuses the new tab: it never
                    // falls through to the user's new tab or the system
                    // browser.
                    _ = replAttachment.handlePopup(request: request)
                    return
                case .inputSession(let sessionID):
                    // A user's tab opening a tab for an agent's click: a
                    // background tab for that agent, never a focused one,
                    // and refused when it could not open.
                    _ = replAttachment.handlePopup(request: request, forInputSession: sessionID)
                    return
                }
            }
            if let requestNavigation {
                requestNavigation(request, .newTab, nil)
                return
            }
            if let url = request.url {
                openInNewTab?(url)
            }
        }
        let hasUserActivation = browserNavigationHasSimpleUserActivation()
        subframeDownloadIntents.updateIfNeeded(navigationAction, hasUserActivation: hasUserActivation)
        if navigationAction.targetFrame?.isMainFrame == true {
            pendingMainFrameDownloadRestoreAttemptID = currentRestoreAttemptID?()
        }
#if DEBUG
        let currentEventType = NSApp.currentEvent.map { String(describing: $0.type) } ?? "nil"
        let currentEventButton = NSApp.currentEvent.map { String($0.buttonNumber) } ?? "nil"
        let navType = String(describing: navigationAction.navigationType)
        let requestMethod = navigationAction.request.httpMethod ?? "nil"
        let requestURL = browserNavigationDebugURL(navigationAction.request.url)
        let targetMainFrame = navigationAction.targetFrame.map { $0.isMainFrame ? "1" : "0" } ?? "nil"
        cmuxDebugLog(
            "browser.nav.decidePolicy navType=\(navType) button=\(navigationAction.buttonNumber) " +
            "mods=\(navigationAction.modifierFlags.rawValue) targetNil=\(navigationAction.targetFrame == nil ? 1 : 0) " +
            "targetMain=\(targetMainFrame) method=\(requestMethod) url=\(requestURL) " +
            "eventType=\(currentEventType) eventButton=\(currentEventButton) " +
            "recentMiddleIntent=\(hasRecentMiddleClickIntent ? 1 : 0) " +
            "openInNewTab=\(shouldOpenInNewTab ? 1 : 0)"
        )
#endif

        if let url = navigationAction.request.url,
           shouldOpenInSystemBrowser(navigationAction, url: url),
           BrowserReplNavigationGuard.shared.allowsExternal(panelID: owner?.id, action: navigationAction, target: .systemBrowser) {
            clearAttemptedRequest(discardPendingBypasses: true)
            let reportTerminalCancellation: @MainActor () -> Void = terminalPolicyCancellationReporter?(navigationAction, webView) ?? {}
            let opened = NSWorkspace.shared.open(url)
#if DEBUG
            cmuxDebugLog(
                "browser.nav.decidePolicy.action kind=openExternalIntentInSystemBrowser opened=\(opened ? 1 : 0) " +
                "url=\(browserNavigationDebugURL(url))"
            )
#endif
            if opened {
                reportTerminalCancellation()
            } else if restartNavigationForUserAgentPolicyIfNeeded(
                navigationAction,
                in: webView,
                decisionHandler: decisionHandler
            ) {
                return
            }
            decisionHandler(opened ? .cancel : .allow)
            return
        }

        if handleAuthCallbackNavigationAction(navigationAction, webView: webView, decisionHandler: decisionHandler) {
            return
        }

        if let url = navigationAction.request.url,
           navigationAction.targetFrame?.isMainFrame != false,
           shouldBlockInsecureHTTPNavigation?(url) == true {
            let intent: BrowserInsecureHTTPNavigationIntent
            if shouldOpenInNewTab || navigationAction.targetFrame == nil {
                intent = .newTab
            } else {
                intent = .currentTab
            }
#if DEBUG
            cmuxDebugLog(
                "browser.nav.decidePolicy.action kind=blockedInsecure intent=\(intent == .newTab ? "newTab" : "currentTab") " +
                "url=\(url.absoluteString)"
            )
#endif
            handleBlockedInsecureHTTPNavigation?(navigationAction.request, intent)
            decisionHandler(.cancel)
            return
        }

        if let url = navigationAction.request.url,
           browserShouldRouteExternalNavigation(url) {
            clearAttemptedRequest(discardPendingBypasses: true)
            let reportTerminalCancellation: @MainActor () -> Void = terminalPolicyCancellationReporter?(navigationAction, webView) ?? {}
            // Another app's scheme in a tab a browser REPL session drives
            // opens nothing (no prompt over the user's work) unless the user
            // clicked it there.
            guard BrowserReplNavigationGuard.shared.allowsExternal(panelID: owner?.id, action: navigationAction, target: .otherApp) else {
                reportTerminalCancellation()
                decisionHandler(.cancel)
                return
            }
            // WKNavigationAction has no public WKNavigation identity. Keep the replacement
            // unbound so the exact original policy cancellation terminates automation.
            browserHandleExternalNavigation(
                url,
                source: "navDelegate",
                webView: webView,
                loadFallbackRequest: { [requestNavigation] request in
                    requestNavigation?(request, .currentTab, nil)
                },
                presentAlert: presentAlert,
                onTerminalExternalNavigation: reportTerminalCancellation
            )
            decisionHandler(.cancel)
            return
        }

        if navigationAction.shouldPerformDownload {
            // Action-policy downloads expose no WKNavigation identity. Only a response-policy
            // conversion can authorize automation success for an exact provisional navigation.
            if navigationAction.targetFrame?.isMainFrame == false {
                guard let url = navigationAction.request.url else {
                    decisionHandler(.cancel)
                    return
                }
                let hasRecordedIntent = subframeDownloadIntents.consume(for: url)
                guard hasUserActivation || hasRecordedIntent else { decisionHandler(.cancel); return }
                if shouldBlockInsecureHTTPSubframeDownload?(url) == true {
                    #if DEBUG
                    cmuxDebugLog("browser.nav.decidePolicy.action kind=cancelDownload reason=insecureHTTPSubframe url=\(url.absoluteString)")
                    #endif
                    decisionHandler(.cancel)
                    return
                }
            }
            clearAttemptedRequest(discardPendingBypasses: true)
            decisionHandler(.download)
            return
        }

        // The user's click on a link to a local Markdown file opens it in the
        // Markdown viewer, like a link in a Markdown panel. Only links from a
        // local file document qualify (web origins cannot open local files). The
        // page's own clicks, subframe-targeted navigations, and tabs a browser
        // REPL session drives keep loading it here.
        if navigationAction.navigationType == .linkActivated,
           navigationAction.targetFrame?.isMainFrame != false || shouldOpenInNewTab,
           navigationAction.browserReplIsUserInitiated,
           replAttachment == nil,
           navigationAction.browserReplSourceDocument?.local != nil,
           let url = navigationAction.request.url,
           openLinkInMarkdownViewer?(url) == true {
#if DEBUG
            cmuxDebugLog("browser.nav.decidePolicy.action kind=openMarkdownViewer url=\(browserNavigationDebugURL(url))")
#endif
            clearAttemptedRequest(discardPendingBypasses: true)
            let reportTerminalCancellation: @MainActor () -> Void = terminalPolicyCancellationReporter?(navigationAction, webView) ?? {}
            reportTerminalCancellation()
            decisionHandler(.cancel)
            return
        }

        // Cmd+click and middle-click on regular links should always open in a new tab.
        if shouldOpenInNewTab,
           let requestURL = navigationAction.request.url {
#if DEBUG
            cmuxDebugLog(
                "browser.nav.decidePolicy.action kind=openInNewTab url=\(requestURL.absoluteString)"
            )
#endif
            clearAttemptedRequest(discardPendingBypasses: true)
            let reportTerminalCancellation: @MainActor () -> Void = terminalPolicyCancellationReporter?(navigationAction, webView) ?? {}
            openRequestInNewTab(navigationAction.request)
            reportTerminalCancellation()
            decisionHandler(.cancel)
            return
        }
        if navigationAction.targetFrame == nil,
           browserNavigationShouldFallbackNilTargetToNewTab(
               navigationType: navigationAction.navigationType
           ),
           let requestURL = navigationAction.request.url {
#if DEBUG
            cmuxDebugLog(
                "browser.nav.decidePolicy.action kind=openInNewTabFromNilTarget url=\(requestURL.absoluteString)"
            )
#endif
            clearAttemptedRequest(discardPendingBypasses: true)
            let reportTerminalCancellation: @MainActor () -> Void = terminalPolicyCancellationReporter?(navigationAction, webView) ?? {}
            openRequestInNewTab(navigationAction.request)
            reportTerminalCancellation()
            decisionHandler(.cancel)
            return
        }

#if DEBUG
        let targetURL = navigationAction.request.url?.absoluteString ?? "nil"
        cmuxDebugLog("browser.nav.decidePolicy.action kind=allow url=\(targetURL)")
#endif
        if navigationAction.targetFrame?.isMainFrame != false {
            if shouldPreserveSSLTrustBypassForErrorPageNavigation(navigationAction) {
#if DEBUG
                cmuxDebugLog("browser.nav.decidePolicy.action kind=preserveSSLBypassErrorPage url=\(targetURL)")
#endif
            } else if let url = navigationAction.request.url,
                      let scheme = url.scheme?.lowercased(),
                      scheme == "http" || scheme == "https" {
                recordAttemptedRequest(navigationAction.request)
            } else {
                clearAttemptedRequest()
            }
        }
        if restartNavigationForUserAgentPolicyIfNeeded(
            navigationAction,
            in: webView,
            decisionHandler: decisionHandler
        ) {
            return
        }

        if navigationAction.targetFrame?.isMainFrame == true,
           let url = navigationAction.request.url,
           let owner {
            // WebKit decodes the response after this decision. Defer only the
            // accepted main-frame action while the bounded file probe runs so
            // other navigation policy branches remain synchronous.
            let encodingPolicy = owner.localFileEncodingPolicy
            Task { @MainActor [weak owner, weak webView, weak self, encodingPolicy] in
                guard let owner, let webView, let self,
                      owner.webView === webView else {
                    decisionHandler(.cancel)
                    return
                }
                // Capture the policy for the initiating WebView. A replacement
                // can occur while the detached probe is suspended; using the
                // panel's current policy here would mutate that replacement
                // before the identity check below can reject this navigation.
                guard await encodingPolicy.prepare(for: url) else {
                    decisionHandler(.cancel)
                    return
                }
                guard owner.webView === webView else {
                    decisionHandler(.cancel)
                    return
                }
                self.recordAllowedNavigationRequest(navigationAction)
                decisionHandler(.allow)
            }
            return
        }
        recordAllowedNavigationRequest(navigationAction)
        decisionHandler(.allow)
    }

    let authCallbackNavigationPolicy = BrowserAuthCallbackNavigationPolicy(
        trustedSourcePageOrigin: AuthEnvironment.appSessionHandoffOrigin,
        callbackScheme: AuthEnvironment.callbackScheme
    )

    /// Handles auth-callback-shaped navigation actions. Returns `true` when
    /// the navigation was consumed (delivered in-app or blocked); the caller
    /// must stop policy evaluation in that case.
    private func handleAuthCallbackNavigationAction(
        _ navigationAction: WKNavigationAction,
        webView: WKWebView,
        decisionHandler: (WKNavigationActionPolicy) -> Void
    ) -> Bool {
        guard let url = navigationAction.request.url else { return false }
        let disposition = authCallbackNavigationPolicy.disposition(
            for: navigationAction,
            url: url
        )
        return authCallbackNavigationPolicy.consume(
            disposition: disposition,
            callbackURL: url,
            sourcePageURL: webView.url,
            cancelNavigation: { [self] in
                clearAttemptedRequest(discardPendingBypasses: true)
                decisionHandler(.cancel)
            },
            reportTerminalCancellation: { [self] in
                let report: @MainActor () -> Void = terminalPolicyCancellationReporter?(navigationAction, webView) ?? {}
                report()
            },
            deliver: authCallbackNavigationPolicy.deliverAuthCallbackInApp,
            completion: { [weak self, weak webView] delivered, returnURL in
                guard let self, let webView else { return }
#if DEBUG
                cmuxDebugLog(
                    "browser.nav.decidePolicy.action kind=deliverNativeAuthCallbackInApp " +
                    "delivered=\(delivered ? 1 : 0) scheme=\(url.scheme ?? "nil")"
                )
#endif
                BrowserAuthCallbackNavigationPolicy.finishDelivery(
                    delivered: delivered,
                    returnURL: returnURL,
                    in: webView,
                    prepareReturnRequest: { [weak self] request in
                        self?.recordAttemptedRequest(request)
                    },
                    presentAlert: presentAlert
                )
            }
        )
    }

    private func restartNavigationForUserAgentPolicyIfNeeded(
        _ navigationAction: WKNavigationAction,
        in webView: WKWebView,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) -> Bool {
        guard let requestNavigation else {
            _ = webView.browserUserAgentPolicyRestartRequest(
                for: navigationAction.request,
                targetFrameIsMainFrame: navigationAction.targetFrame?.isMainFrame
            )
            return false
        }

        let replacedNavigation = activeMainFrameNavigation
        let reportReplacementWillStart = willReplaceNavigationForUserAgentPolicy
        return webView.restartNavigationForBrowserUserAgentPolicyIfNeeded(
            request: navigationAction.request,
            targetFrameIsMainFrame: navigationAction.targetFrame?.isMainFrame,
            // A history navigation restores its entry; a new request would
            // replace it.
            addsAutomationHeaders: navigationAction.navigationType != .backForward,
            decisionHandler: decisionHandler,
            willRestart: {
                reportReplacementWillStart?(webView, replacedNavigation)
            },
            startReplacement: { restartRequest in
                requestNavigation(restartRequest, .currentTab, { [weak self, weak webView] replacementNavigation in
                    guard let self, let webView else { return }
                    self.didReplaceNavigationForUserAgentPolicy?(
                        webView,
                        replacedNavigation,
                        replacementNavigation
                    )
                })
            }
        )
    }

    private func shouldOpenInSystemBrowser(_ navigationAction: WKNavigationAction, url: URL) -> Bool {
        guard navigationAction.targetFrame?.isMainFrame != false else { return false }
        guard navigationAction.navigationType == .linkActivated else { return false }
        return externalNavigationPolicy.shouldOpenInSystemBrowser(
            url,
            sourceURL: navigationAction.sourceFrame.request.url
                ?? owner?.webView.url
        )
    }

    func canHandleSSLTrustBypassToken(_ token: String) -> Bool {
        acceptsSSLTrustBypassMessages && sslBypassState.hasPendingBypassToken(token)
    }

    func handleSSLTrustBypassToken(_ token: String, in webView: WKWebView) {
        guard acceptsSSLTrustBypassMessages,
              let request = sslBypassState.consumePendingBypassToken(token) else {
            return
        }
        acceptsSSLTrustBypassMessages = false
        activeSSLTrustBypassErrorPageFailedURL = nil
        recordSSLTrustBypassReplayRequest(request)
        browserLoadRequest(request, in: webView)
    }

    func handleSSLTrustBypassAction(_ actionURL: URL, in webView: WKWebView) {
        guard acceptsSSLTrustBypassMessages,
              let request = sslBypassState.consumePendingBypassAction(actionURL) else {
            return
        }
        acceptsSSLTrustBypassMessages = false
        activeSSLTrustBypassErrorPageFailedURL = nil
        recordSSLTrustBypassReplayRequest(request)
        browserLoadRequest(request, in: webView)
    }

    private func recordSSLTrustBypassReplayRequest(_ request: URLRequest) {
        sslBypassState.clearPendingBypasses()
        activeSSLTrustBypassReplayRequest = request
        activeErrorPageDisplayURL = request.url
        lastAttemptedURL = request.url
        lastAttemptedRequest = request
        lastAttemptedRequestWasDiscardedForReplay = false
    }

    private func shouldPreserveSSLTrustBypassForErrorPageNavigation(_ navigationAction: WKNavigationAction) -> Bool {
        let request = navigationAction.request
        guard activeErrorPageDisplayURL != nil,
              navigationAction.navigationType == .other else {
            return false
        }

        guard let url = request.url,
              let scheme = url.scheme?.lowercased() else {
            return true
        }
        guard scheme == "http" || scheme == "https" else {
            return true
        }
        if let replayRequest = activeSSLTrustBypassReplayRequest,
           let replayURL = replayRequest.url?.absoluteString {
            return request.browserMatchesFailedNavigationURLString(replayURL)
        }
        guard acceptsSSLTrustBypassMessages,
              let failedURL = activeSSLTrustBypassErrorPageFailedURL,
              let lastAttemptedRequest else {
            return false
        }
        let preservesErrorPageRetry = request.browserMatchesFailedNavigationURLString(failedURL)
            && request.browserMatchesReplayShape(of: lastAttemptedRequest)
        if preservesErrorPageRetry {
            activeSSLTrustBypassErrorPageRetryRequest = request
        }
        return preservesErrorPageRetry
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        let decisionHandler = BrowserNavigationResponseDecisionHandler(
            decisionHandler,
            fallbackPolicy: WKNavigationResponsePolicy.cancel,
            label: "BrowserNavigationDelegate.navigationResponse"
        ).closure

        // A child frame's document does not commit while a browser REPL
        // session's guarded input or capture is in flight
        // (BrowserReplSubframeLoadHold); its response is decided after.
        if BrowserReplSubframeLoadHold.shared.holdsBack(response: navigationResponse.isForMainFrame, in: webView, until: { [weak self, weak webView] in
            guard let self, let webView else { return }
            self.webView(webView, decidePolicyFor: navigationResponse, decisionHandler: decisionHandler)
        }) {
            return
        }

        // A browser REPL session's file load commits only while the file
        // is still where the session's check found it: before macOS 27,
        // WebKit follows a link swapped in after the check into the user's
        // temporary and cache directories (BrowserReplPinnedFileLoads). A
        // governed file response of any frame that no check pinned is
        // refused.
        if !BrowserReplPinnedFileLoads.shared.admitsResponse(
            navigationResponse.response,
            isForMainFrame: navigationResponse.isForMainFrame,
            governed: owner.map {
                BrowserReplNavigationGuard.shared.governsFileLoad(panelID: $0.id, url: navigationResponse.response.url)
            } ?? false,
            in: webView
        ) {
            decisionHandler(.cancel)
            return
        }

        if let url = navigationResponse.response.url {
            let isMainFrame = navigationResponse.isForMainFrame
            let isTrustedInternal = trustedInternalNavigation(for: url, in: webView)
            if isMainFrame, !isTrustedInternal {
                (webView as? CmuxWebView)?.clearTrustedInternalNavigationGrants()
            }
            let isTrustedDocument = isMainFrame && url.isFileURL
                && owner?.isTrustedLocalFileDocument(url) == true
            if !isTrustedInternal,
               !isTrustedDocument,
               !BrowserURLAllowlistPolicy(defaults: .standard).allows(url) {
                decisionHandler(.cancel)
                if navigationResponse.isForMainFrame {
                    blockURLAllowlistNavigation(url, in: webView)
                }
                return
            }
            if isTrustedInternal {
                trustedInternalNavigationURL = nil
            }
        }

        let mime = navigationResponse.response.mimeType ?? "unknown"
        let canShow = navigationResponse.canShowMIMEType

        if let scheme = navigationResponse.response.url?.scheme?.lowercased(),
           scheme != "http", scheme != "https" {
            decisionHandler(.allow)
            return
        }

        #if DEBUG
        cmuxDebugLog(
            "browser.nav.response mime=\(mime) canShow=\(canShow ? 1 : 0) mainFrame=\(navigationResponse.isForMainFrame ? 1 : 0)"
        )
        #endif

        let contentDisposition = (navigationResponse.response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Disposition")
        let filenameResolver = BrowserDownloadFilenameResolver()
        let hasTrustedPDFPrintIntent = subframeDownloadIntents.consumePDFPrintIntent(
            responseURL: navigationResponse.response.url,
            mimeType: mime,
            isForMainFrame: navigationResponse.isForMainFrame
        )
        if filenameResolver.shouldPrintPDFAfterLoad(
            mimeType: mime,
            responseURL: navigationResponse.response.url,
            isForMainFrame: navigationResponse.isForMainFrame,
            hasTrustedPrintIntent: hasTrustedPDFPrintIntent
        ) {
            shouldPrintAfterCurrentNavigationFinishes = true
        }
        let isUserActivatedPreviouslyRenderedSubframePDF = subframeDownloadIntents
            .consumeUserActivatedPreviouslyRenderedSubframePDF(
                responseURL: navigationResponse.response.url,
                mimeType: mime,
                isForMainFrame: navigationResponse.isForMainFrame
            )
        let allowsSubframeDownload = navigationResponse.isForMainFrame
            || subframeDownloadIntents.consume(for: navigationResponse.response.url)
            || isUserActivatedPreviouslyRenderedSubframePDF
        if let reason = filenameResolver.navigationResponseDownloadReason(
            mimeType: mime,
            canShowMIMEType: canShow,
            contentDisposition: contentDisposition,
            isForMainFrame: navigationResponse.isForMainFrame,
            allowsSubframeDownload: allowsSubframeDownload,
            isUserActivatedPreviouslyRenderedSubframePDF: isUserActivatedPreviouslyRenderedSubframePDF
        ) {
            if !navigationResponse.isForMainFrame,
               let url = navigationResponse.response.url,
               shouldBlockInsecureHTTPSubframeDownload?(url) == true {
                #if DEBUG
                cmuxDebugLog("download.policy=cancel reason=insecureHTTPSubframe url=\(url.absoluteString)")
                #endif
                decisionHandler(.cancel)
                return
            }
            #if DEBUG
            cmuxDebugLog("download.policy=download reason=\(reason) mime=\(mime) mainFrame=\(navigationResponse.isForMainFrame ? 1 : 0)")
            #endif
            if navigationResponse.isForMainFrame {
                // A main-frame response follows didStartProvisionalNavigation, so this is the
                // exact WKNavigation whose response WebKit is converting into a download.
                didChooseMainFrameDownloadPolicy?(webView, activeMainFrameNavigation)
            }
            decisionHandler(.download)
            return
        }

        subframeDownloadIntents.markRenderedSubframePDFIfNeeded(
            responseURL: navigationResponse.response.url,
            mimeType: mime,
            isForMainFrame: navigationResponse.isForMainFrame
        )
        if isPDFMIMEType(mime), let url = navigationResponse.response.url {
            didRenderPDFDocument?(url, navigationResponse.isForMainFrame)
        } else if navigationResponse.isForMainFrame {
            didClearPDFDocument?()
        }
        decisionHandler(.allow)
    }

    func recordSubframeDownloadIntent(_ url: URL) {
        subframeDownloadIntents.record(url)
    }

    /// Replaces a disallowed document with the localized policy explanation.
    /// The caller has already cancelled WebKit's navigation decision.
    func blockURLAllowlistNavigation(_ url: URL, in webView: WKWebView) {
        clearAttemptedRequest(discardPendingBypasses: true)
        activePolicyBlockedURL = url
        if let handleBlockedURLAllowlistNavigation {
            handleBlockedURLAllowlistNavigation(url, webView)
        } else {
            BrowserURLAllowlistBlockedPage(
                blockedURL: url,
                isManaged: BrowserURLAllowlistPolicy(defaults: .standard).isManaged
            ).load(in: webView)
        }
    }

    private func trustedInternalNavigation(for url: URL, in webView: WKWebView) -> Bool {
        if trustedInternalNavigationURL?.absoluteString == url.absoluteString {
            return true
        }
        guard let cmuxWebView = webView as? CmuxWebView,
              cmuxWebView.consumeTrustedInternalNavigation(url) else {
            return false
        }
        if url.isFileURL {
            owner?.beginTrustedLocalFileNavigation(url)
        } else {
            owner?.clearTrustedLocalFileDocumentIfNeeded(for: url)
        }
        trustedInternalNavigationURL = url
        return true
    }

    func resetTrustedInternalNavigationState() {
        trustedInternalNavigationURL = nil
        activeMainFrameNavigation = nil
    }

    /// Applies a newly changed policy to the currently displayed document.
    func enforceURLAllowlistPolicy(in webView: WKWebView, displayURL: URL? = nil) {
        guard let url = displayURL ?? webView.url else { return }
        let policy = BrowserURLAllowlistPolicy(defaults: .standard)
        if policy.allows(url) { return }
        if let owner,
           url.isFileURL,
           owner.isTrustedLocalFileDocument(url),
           policy.allowsTrustedInternalURL(url) {
            return
        }
        blockURLAllowlistNavigation(url, in: webView)
    }

    func recordPDFPrintIntent(_ url: URL) {
        subframeDownloadIntents.recordPDFPrintIntent(url)
    }

    func recordPDFPrintIntentIfNeeded(_ request: URLRequest, sourceFrame: WKFrameInfo?) {
        guard let url = request.url else { return }
        subframeDownloadIntents.recordPDFPrintIntent(
            url,
            sourceFrameURL: sourceFrame?.request.url,
            sourceIsMainFrame: sourceFrame?.isMainFrame ?? true
        )
    }

    private func isPDFMIMEType(_ mimeType: String?) -> Bool {
        mimeType?.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare("application/pdf") == .orderedSame
    }

    // MARK: Transient loopback connection failures

    /// Connection-level errors that are transient on loopback: the dev server
    /// is restarting or its pool is momentarily wedged. Scoped to these codes
    /// so certificate, policy, and body-level failures keep their error page.
    /// TimedOut is deliberately absent: a slow server is a server problem,
    /// not a transient connect failure, and an automatic retry would make a
    /// slow load wait a second full timeout before surfacing.
    private static let loopbackAutoRetryErrorCodes: Set<Int> = [
        NSURLErrorCannotConnectToHost,
        NSURLErrorNetworkConnectionLost,
    ]

    private func shouldAutoRetryLoopbackConnectionFailure(
        _ error: NSError,
        failedURL: String
    ) -> Bool {
        guard error.domain == NSURLErrorDomain,
              Self.loopbackAutoRetryErrorCodes.contains(error.code),
              let url = URL(string: failedURL),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host,
              RemoteLoopbackProxyAlias.isLoopbackHost(host) else {
            return false
        }
        // Match the manual Retry link's replayability rules: a streamed or
        // oversized upload must not become an automatic replay.
        guard BrowserErrorPage.retryURL(
            from: failedURL,
            retry: retryForFailedNavigation(failedURL: failedURL)
        ) != nil else {
            return false
        }
        if loopbackAutoRetryFailedURL != failedURL {
            loopbackAutoRetryAttemptCount = 0
            loopbackAutoRetryFailedURL = failedURL
        }
        guard loopbackAutoRetryAttemptCount < loopbackAutoRetryDelays.count else {
            return false
        }
        loopbackAutoRetryAttemptCount += 1
        return true
    }

    private func scheduleLoopbackAutoRetry(webView: WKWebView, failedURL: String) {
        let delay = loopbackAutoRetryDelays[loopbackAutoRetryAttemptCount - 1]
        loopbackAutoRetryTask?.cancel()
        loopbackAutoRetryTask = Task { [weak self, weak webView] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            self.loopbackAutoRetryTask = nil
            self.performLoopbackAutoRetry(webView: webView, failedURL: failedURL)
        }
    }

    private func performLoopbackAutoRetry(webView: WKWebView?, failedURL: String) {
        guard let webView else { return }
        // The user navigated elsewhere while the retry was pending: leave
        // their navigation alone.
        guard lastAttemptedURL == nil || lastAttemptedURL?.absoluteString == failedURL else {
            return
        }
        // A newer provisional navigation is in flight; do not stomp it.
        guard activeMainFrameNavigation == nil else { return }
        guard let retryURL = BrowserErrorPage.retryURL(
            from: failedURL,
            retry: retryForFailedNavigation(failedURL: failedURL)
        ) else { return }
        var request = URLRequest(url: retryURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        NSLog("BrowserPanel auto-retrying loopback navigation after transient failure: %@", failedURL)
        owner?.navigateWithoutInsecureHTTPPrompt(
            request: request,
            recordTypedNavigation: false,
            preserveRestoredSessionHistory: true
        )
    }

    /// Cancellation hook for the panel's explicit Stop: a pending retry must
    /// not fire after the user says stop.
    func cancelLoopbackAutoRetryIfPending() {
        cancelLoopbackAutoRetry(resetBudget: true)
    }

    private func cancelLoopbackAutoRetry(resetBudget: Bool) {
        loopbackAutoRetryTask?.cancel()
        loopbackAutoRetryTask = nil
        if resetBudget {
            loopbackAutoRetryAttemptCount = 0
            loopbackAutoRetryFailedURL = nil
        }
    }

    private func clearActiveMainFrameNavigation(ifMatching navigation: WKNavigation?) {
        guard activeMainFrameNavigation === navigation else { return }
        activeMainFrameNavigation = nil
    }

    private func isCurrentMainFrameNavigation(_ navigation: WKNavigation?) -> Bool {
        guard let navigation else { return true }
        guard let activeMainFrameNavigation else { return false }
        return activeMainFrameNavigation === navigation
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        let restoreAttemptID = isMainFrame ? pendingMainFrameDownloadRestoreAttemptID : nil
        #if DEBUG
        cmuxDebugLog("download.didBecome source=navigationAction")
        #endif
        NSLog("BrowserPanel download didBecome from navigationAction")
        didBecomeDownload?(webView, isMainFrame, restoreAttemptID)
        if isMainFrame { pendingMainFrameDownloadRestoreAttemptID = nil }
        if let owner {
            BrowserReplTabAttachments.shared.claimDownload(download, panelID: owner.id, fromNavigationAction: navigationAction)
        }
        download.delegate = downloadDelegate
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        let restoreAttemptID = navigationResponse.isForMainFrame ? pendingMainFrameDownloadRestoreAttemptID : nil
        #if DEBUG
        cmuxDebugLog("download.didBecome source=navigationResponse")
        #endif
        NSLog("BrowserPanel download didBecome from navigationResponse")
        didBecomeDownload?(webView, navigationResponse.isForMainFrame, restoreAttemptID)
        if navigationResponse.isForMainFrame { pendingMainFrameDownloadRestoreAttemptID = nil }
        if let owner {
            BrowserReplTabAttachments.shared.claimDownload(download, panelID: owner.id, fromResponse: navigationResponse)
        }
        download.delegate = downloadDelegate
    }
}
