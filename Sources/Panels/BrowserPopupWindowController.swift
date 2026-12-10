import CmuxCloud
import AppKit
import Bonsplit
import CmuxBrowser
import CmuxCore
import CmuxFoundation
import CmuxSettings
import ObjectiveC
import WebKit
#if canImport(Security)
import Security
#endif

/// Hosts a popup `CmuxWebView` in a standalone `NSPanel`, created when a page
/// calls `window.open()` (scripted new-window requests).
///
/// Lifecycle:
/// - The controller self-retains via `objc_setAssociatedObject` on its panel.
/// - Released in `windowWillClose(_:)` when the panel closes.
/// - The opener `BrowserPanel` also keeps a strong reference for deterministic
///   cleanup when the opener tab or workspace is closed.
@MainActor
final class BrowserPopupWindowController: NSObject, NSWindowDelegate {

    static let maxNestingDepth = 3

    let webView: CmuxWebView
    private let browserContext: BrowserPopupBrowserContext
    var refusesProxyAuthenticationChallenges: Bool {
        browserContext.refusesProxyAuthenticationChallenges
    }
    private let panel: NSPanel
    private let urlLabel: NSTextField, urlLabelHeightConstraint: NSLayoutConstraint
    private weak var openerPanel: BrowserPanel?
    private weak var parentPopupController: BrowserPopupWindowController?
    private let nestingDepth: Int
    private var titleObservation: NSKeyValueObservation?
    private var urlObservation: NSKeyValueObservation?
    private var childPopups: [BrowserPopupWindowController] = []
    private let popupUIDelegate: PopupUIDelegate
    private let popupNavigationDelegate: PopupNavigationDelegate
    private let downloadDelegate: BrowserDownloadDelegate
    private let externalNavigationHandler: BrowserExternalNavigationHandler
    private let webAuthnCoordinator: BrowserWebAuthnCoordinator
    private var sslTrustBypassMessageHandler: BrowserSSLTrustBypassMessageHandler?
    private var globalFontObserver: GlobalFontMagnificationChangeObserver?

    private static var associatedObjectKey: UInt8 = 0

    init(
        configuration: WKWebViewConfiguration,
        windowFeatures: WKWindowFeatures,
        browserContext: BrowserPopupBrowserContext,
        openerPanel: BrowserPanel?,
        parentPopupController: BrowserPopupWindowController? = nil,
        nestingDepth: Int = 0
    ) {
        self.browserContext = browserContext
        self.openerPanel = openerPanel
        self.parentPopupController = parentPopupController
        self.nestingDepth = nestingDepth

        BrowserPanel.configureWebViewConfiguration(
            configuration,
            websiteDataStore: browserContext.websiteDataStore
        )

        // Create popup web view with WebKit's supplied configuration after
        // overlaying the opener's browser context so OAuth popups keep cmux's
        // shared cookie/storage scope and opener linkage.
        let webView = CmuxWebView(frame: .zero, configuration: configuration, host: CmuxWebViewAppHost())
        webView.allowsBackForwardNavigationGestures = true
        if #available(macOS 13.3, *) {
            webView.isInspectable = true
        }
        webView.underPageBackgroundColor = GhosttyBackgroundTheme.currentColor()
        webView.applyBrowserUserAgentPolicy(for: nil)
        BrowserThemeSettings.apply(openerPanel?.currentBrowserThemeMode ?? BrowserThemeSettings.mode(), to: webView)
        self.webView = webView
        self.webAuthnCoordinator = BrowserWebAuthnCoordinator()

        // --- Window sizing from WKWindowFeatures ---
        let defaultWidth: CGFloat = 800
        let defaultHeight: CGFloat = 600
        let minWidth: CGFloat = 200
        let minHeight: CGFloat = 150

        let w = max(windowFeatures.width?.doubleValue ?? defaultWidth, minWidth)
        let h = max(windowFeatures.height?.doubleValue ?? defaultHeight, minHeight)

        // Screen-clamping: use opener's screen or main screen
        let screen = openerPanel?.webView.window?.screen ?? NSScreen.main ?? NSScreen.screens.first
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let contentRect = browserPopupContentRect(
            requestedWidth: w,
            requestedHeight: h,
            requestedX: windowFeatures.x.map { CGFloat($0.doubleValue) },
            requestedTopY: windowFeatures.y.map { CGFloat($0.doubleValue) },
            visibleFrame: visibleFrame,
            defaultWidth: defaultWidth,
            defaultHeight: defaultHeight,
            minWidth: minWidth,
            minHeight: minHeight
        )

        // Style mask: titled + closable + resizable by default.
        // allowsResizing is a separate property from chrome-visibility flags
        // (toolbarsVisibility, menuBarVisibility, statusBarVisibility).
        var styleMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable]
        if windowFeatures.allowsResizing?.boolValue != false {
            styleMask.insert(.resizable)
        }

        let panel = BrowserPopupPanel(
            contentRect: contentRect,
            styleMask: styleMask,
            backing: .buffered,
            defer: false
        )
        panel.identifier = NSUserInterfaceItemIdentifier("cmux.browser-popup")
        panel.level = NSWindow.Level.normal
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: minWidth, height: minHeight)
        panel.title = String(localized: "browser.popup.loadingTitle", defaultValue: "Loading\u{2026}")
        self.panel = panel

        let urlLabel = NSTextField(labelWithString: "")
        self.urlLabel = urlLabel
        self.urlLabelHeightConstraint = urlLabel.heightAnchor.constraint(equalToConstant: 16)

        // Build delegate objects before super.init so they can be assigned
        let externalNavigationHandler = BrowserExternalNavigationHandler()
        self.externalNavigationHandler = externalNavigationHandler
        let uiDel = PopupUIDelegate(externalNavigationHandler: externalNavigationHandler)
        let navDel = PopupNavigationDelegate(externalNavigationHandler: externalNavigationHandler)
        let dlDel = BrowserDownloadDelegate()
        let appLinkHandler: (URL) -> Bool = { [weak openerPanel] url in
            openerPanel?.openAppLinkInBrowserSplit?(url) ?? false
        }
        uiDel.openAppLinkInBrowserSplit = appLinkHandler
        navDel.openAppLinkInBrowserSplit = appLinkHandler
        self.popupUIDelegate = uiDel
        self.popupNavigationDelegate = navDel
        self.downloadDelegate = dlDel

        super.init()

        // --- URL label for phishing protection ---
        urlLabel.translatesAutoresizingMaskIntoConstraints = false
        urlLabel.textColor = .secondaryLabelColor
        urlLabel.lineBreakMode = .byTruncatingMiddle
        urlLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        applyGlobalFont()
        globalFontObserver = GlobalFontMagnificationChangeObserver { [weak self] in
            self?.applyGlobalFont()
        }

        let containerView = NSView()
        containerView.translatesAutoresizingMaskIntoConstraints = false
        containerView.addSubview(urlLabel)
        containerView.addSubview(webView)
        webView.translatesAutoresizingMaskIntoConstraints = false

        panel.contentView = containerView
        NSLayoutConstraint.activate([
            urlLabel.topAnchor.constraint(equalTo: containerView.topAnchor, constant: 4),
            urlLabel.leadingAnchor.constraint(equalTo: containerView.leadingAnchor, constant: 8),
            urlLabel.trailingAnchor.constraint(equalTo: containerView.trailingAnchor, constant: -8),
            urlLabelHeightConstraint,

            webView.topAnchor.constraint(equalTo: urlLabel.bottomAnchor, constant: 2),
            webView.leadingAnchor.constraint(equalTo: containerView.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: containerView.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: containerView.bottomAnchor),
        ])

        // --- Delegates ---
        uiDel.controller = self
        navDel.controller = self
        navDel.downloadDelegate = dlDel
        dlDel.savePanelParentWindow = { [weak panel] in
            panel
        }
        webView.cmuxDownloadDelegate = dlDel
        webView.onSubframeDownloadIntent = { [weak navDel] in navDel?.recordSubframeDownloadIntent($0) }
        webView.uiDelegate = uiDel
        webView.navigationDelegate = navDel
        let sslTrustBypassMessageHandler = BrowserSSLTrustBypassMessageHandler(
            canHandleToken: { [weak navDel] token in
                navDel?.canHandleSSLTrustBypassToken(token) ?? false
            },
            handleToken: { [weak navDel, weak webView] token in
                guard let webView else { return }
                navDel?.handleSSLTrustBypassToken(token, in: webView)
            }
        )
        self.sslTrustBypassMessageHandler = sslTrustBypassMessageHandler
        let userContentController = webView.configuration.userContentController
        userContentController.removeScriptMessageHandler(forName: BrowserSSLTrustBypassMessageHandler.name)
        userContentController.add(sslTrustBypassMessageHandler, name: BrowserSSLTrustBypassMessageHandler.name)
        webAuthnCoordinator.install(on: webView)

        // Context menu "Open Link in New Tab" → open in opener's workspace,
        // not as a nested popup. Falls back to system browser if opener is gone.
        webView.onContextMenuOpenLinkInNewTab = { [weak self] url, sourceIsLocalFile in
            if let opener = self?.openerPanel {
                opener.openContextMenuLinkInNewTab(url: url, sourceIsLocalFile: sourceIsLocalFile)
                return
            }

            // A popup without an opener cannot create a sibling tab, but a
            // configured rule still gets the shared canonicalization and
            // fail-closed opener handling before the system fallback.
            guard let self else { return }
            switch self.externalNavigationHandler.openConfiguredExternallyResult(
                url,
                navigationType: .linkActivated,
                targetFrameIsMain: true
            ) {
            case .opened:
                return
            case .failed:
                browserPresentExternalNavigationFailure(for: url, in: self.webView)
            case .notConfigured:
                _ = NSWorkspace.shared.open(url)
            }
        }

        // --- KVO for title and URL ---
        titleObservation = webView.observe(\.title, options: [.new]) { [weak self] _, change in
            guard let newTitle = change.newValue ?? nil, !newTitle.isEmpty else { return }
            Task { @MainActor [weak self] in
                self?.panel.title = newTitle
            }
        }
        urlObservation = webView.observe(\.url, options: [.new]) { [weak self, weak navDel] _, change in
            let observedDisplayURL = change.newValue??.absoluteString ?? ""
            Task { @MainActor [weak self, weak navDel] in
                self?.urlLabel.stringValue = navDel?.activePolicyBlockedURL
                    .map { BrowserURLAllowlistBlockedPage.safeDisplayOrigin(for: $0) }
                    ?? navDel?.activeErrorPageDisplayURL?.absoluteString
                    ?? observedDisplayURL
            }
        }

        // --- Self-retention via associated object on panel ---
        objc_setAssociatedObject(panel, &Self.associatedObjectKey, self, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        panel.delegate = self

        #if DEBUG
        cmuxDebugLog("popup.init depth=\(nestingDepth) size=\(Int(contentRect.width))x\(Int(contentRect.height)) opener=\(openerPanel?.id.uuidString.prefix(5) ?? "nil")")
        #endif

        panel.makeKeyAndOrderFront(self)
    }

    private func applyGlobalFont() {
        let font = GlobalFontMagnification.systemFont(ofSize: 11)
        urlLabel.font = font; urlLabelHeightConstraint.constant = max(16, ceil(font.ascender - font.descender + font.leading) + 2)
    }

    // MARK: - Child popup tracking

    /// This popup's web view and those of its nested popups.
    var webViewsIncludingChildPopups: [WKWebView] {
        [webView] + childPopups.flatMap(\.webViewsIncludingChildPopups)
    }

    func addChildPopup(_ child: BrowserPopupWindowController) {
        childPopups.append(child)
    }

    func removeChildPopup(_ child: BrowserPopupWindowController) {
        childPopups.removeAll { $0 === child }
    }

    func setBrowserThemeMode(_ mode: BrowserThemeMode) {
        BrowserThemeSettings.apply(mode, to: webView)
        for child in childPopups {
            child.setBrowserThemeMode(mode)
        }
    }

    // MARK: - Popup lifecycle

    func closePopup() {
        WebViewInspectorTeardown.closeAllInspectors(in: panel)
        panel.close() // triggers windowWillClose
    }

    /// Applies the current URL allowlist to this popup and nested popups.
    func enforceURLAllowlistPolicy() {
        popupNavigationDelegate.enforceURLAllowlistPolicy(in: webView)
        for child in childPopups {
            child.enforceURLAllowlistPolicy()
        }
    }

    fileprivate func showBlockedURLAllowlist(_ url: URL) {
        urlLabel.stringValue = BrowserURLAllowlistBlockedPage.safeDisplayOrigin(for: url)
        let policy = BrowserURLAllowlistPolicy(defaults: .standard)
        panel.title = BrowserURLAllowlistBlockedPage.title(isManaged: policy.isManaged)
    }

    fileprivate func blockURLAllowlistNavigation(_ url: URL, in webView: WKWebView) {
        popupNavigationDelegate.blockURLAllowlistNavigation(url, in: webView)
    }

    func closeAllChildPopups() {
        let children = childPopups
        childPopups.removeAll()
        for child in children {
            child.closeAllChildPopups()
            child.closePopup()
        }
    }

    // MARK: - NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        WebViewInspectorTeardown.closeAllInspectors(in: sender)
        return true
    }

    func windowWillClose(_ notification: Notification) {
        #if DEBUG
        cmuxDebugLog("popup.close depth=\(nestingDepth)")
        #endif

        WebViewInspectorTeardown.closeInspector(for: webView)
        closeAllChildPopups()
        popupNavigationDelegate.cancelPendingAuthenticationPrompts()

        // Invalidate observations
        titleObservation?.invalidate()
        titleObservation = nil
        urlObservation?.invalidate()
        urlObservation = nil

        // Tear down web view
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: BrowserSSLTrustBypassMessageHandler.name
        )
        sslTrustBypassMessageHandler = nil
        webAuthnCoordinator.tearDown(from: webView); webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil

        // Unregister from parent (opener panel or parent popup)
        openerPanel?.removePopupController(self)
        parentPopupController?.removeChildPopup(self)

        // Release self-retention
        objc_setAssociatedObject(panel, &Self.associatedObjectKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    // MARK: - Nested popup creation

    func createNestedPopup(
        configuration: WKWebViewConfiguration,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        let nextDepth = nestingDepth + 1
        if nextDepth > Self.maxNestingDepth {
            #if DEBUG
            cmuxDebugLog("popup.nested.blocked depth=\(nextDepth) max=\(Self.maxNestingDepth)")
            #endif
            return nil
        }
        let child = BrowserPopupWindowController(
            configuration: configuration,
            windowFeatures: windowFeatures,
            browserContext: browserContext,
            openerPanel: openerPanel,
            parentPopupController: self,
            nestingDepth: nextDepth
        )
        addChildPopup(child)
        return child.webView
    }

    func openInOpenerTab(_ request: URLRequest) {
        if let openerPanel {
            openerPanel.openLinkInNewTab(request: request)
        } else if let url = request.url {
            NSWorkspace.shared.open(url)
        }
    }

    fileprivate func handleWebContentProcessTermination(for terminatedWebView: WKWebView) {
        guard terminatedWebView === webView else { return }
#if DEBUG
        cmuxDebugLog("popup.webcontent.terminated depth=\(nestingDepth)")
#endif
        closePopup()
    }

    fileprivate func requestNavigation(_ request: URLRequest, in webView: WKWebView) {
        guard let url = request.url else { return }

        guard BrowserURLAllowlistPolicy(defaults: .standard).allows(url) else {
            popupNavigationDelegate.blockURLAllowlistNavigation(url, in: webView)
            return
        }

        if browserShouldBlockInsecureHTTPURL(url) {
            presentInsecureHTTPAlert(for: url, in: webView) { [weak webView] policy in
                guard policy == .allow, let webView else { return }
                browserLoadRequest(request, in: webView)
            }
            return
        }

        browserLoadRequest(request, in: webView)
    }

    // MARK: - Insecure HTTP prompt (parity with main browser)

    /// Shows the same 3-button insecure HTTP alert as the main browser.
    /// Reuses the global helpers from BrowserPanel.swift.
    fileprivate func presentInsecureHTTPAlert(
        for url: URL,
        in webView: WKWebView,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let host = BrowserInsecureHTTPSettings.normalizeHost(url.host ?? "") else {
            decisionHandler(.cancel)
            return
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "browser.error.insecure.title", defaultValue: "Connection isn\u{2019}t secure")
        alert.informativeText = String(localized: "browser.error.insecure.message", defaultValue: "\(host) uses plain HTTP, so traffic can be read or modified on the network.\n\nOpen this URL in your default browser, or proceed in cmux.")
        alert.addButton(withTitle: String(localized: "browser.openInDefaultBrowser", defaultValue: "Open in Default Browser"))
        alert.addButton(withTitle: String(localized: "browser.proceedInCmux", defaultValue: "Proceed in cmux"))
        alert.addButton(withTitle: String(localized: "common.cancel", defaultValue: "Cancel"))
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = String(localized: "browser.alwaysAllowHost", defaultValue: "Always allow this host in cmux")

        let handleResponse: (NSApplication.ModalResponse) -> Void = { [weak alert] response in
            if browserShouldPersistInsecureHTTPAllowlistSelection(
                response: response,
                suppressionEnabled: alert?.suppressionButton?.state == .on
            ) {
                BrowserInsecureHTTPSettings.addAllowedHost(host)
            }
            switch response {
            case .alertFirstButtonReturn:
                // Open in default browser, cancel popup navigation
                NSWorkspace.shared.open(url)
                decisionHandler(.cancel)
            case .alertSecondButtonReturn:
                // Proceed in popup
                decisionHandler(.allow)
            default:
                decisionHandler(.cancel)
            }
        }

        if let window = webView.window {
            alert.beginSheetModal(for: window, completionHandler: handleResponse)
            return
        }
        handleResponse(alert.runModal())
    }
}

// MARK: - PopupUIDelegate

@MainActor
private final class PopupUIDelegate: BrowserPDFPreviewActionUIDelegate {
    private let externalNavigationHandler: BrowserExternalNavigationHandler
    weak var controller: BrowserPopupWindowController?
    var openAppLinkInBrowserSplit: ((URL) -> Bool)?

    init(externalNavigationHandler: BrowserExternalNavigationHandler) {
        self.externalNavigationHandler = externalNavigationHandler
        super.init()
    }

    deinit {}

    func webViewDidClose(_ webView: WKWebView) {
        #if DEBUG
        cmuxDebugLog("popup.webViewDidClose")
        #endif
        controller?.closePopup()
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url {
            if navigationAction.navigationType == .linkActivated,
               navigationAction.targetFrame?.isMainFrame != false,
               let appLink = BrowserAppLinkOpenRequest(
                   url: url,
                   webOrigin: AuthEnvironment.appSessionHandoffOrigin
               ),
               openAppLinkInBrowserSplit?(appLink.destinationURL) == true {
                return nil
            }
            switch externalNavigationHandler.openConfiguredExternallyResult(
                url,
                navigationType: navigationAction.navigationType,
                targetFrameIsMain: navigationAction.targetFrame?.isMainFrame
            ) {
            case .opened:
                return nil
            case .failed:
                browserPresentExternalNavigationFailure(
                    for: url,
                    in: webView
                )
                return nil
            case .notConfigured:
                break
            }
        }

        if let url = navigationAction.request.url,
           navigationAction.targetFrame?.isMainFrame != false,
           url.scheme?.lowercased() != AuthEnvironment.callbackScheme.lowercased(),
           !BrowserURLAllowlistPolicy(defaults: .standard).allows(url) {
            return nil
        }

        if let url = navigationAction.request.url,
           BrowserAuthCallbackNavigationPolicy.shouldBlockExternalNavigation(url) {
#if DEBUG
            cmuxDebugLog(
                "popup.createWebView kind=blockUntrustedAuthCallback scheme=\(url.scheme ?? "nil")"
            )
#endif
            return nil
        }

        if let url = navigationAction.request.url,
           browserShouldRouteExternalNavigation(url) {
            browserHandleExternalNavigation(
                url,
                source: "popupUIDelegate",
                webView: webView,
                loadFallbackRequest: { [weak controller] request in
                    controller?.requestNavigation(request, in: webView)
                }
            )
            return nil
        }

        let isScriptedPopup = browserNavigationShouldCreatePopup(
            navigationType: navigationAction.navigationType,
            modifierFlags: navigationAction.modifierFlags,
            buttonNumber: navigationAction.buttonNumber,
            popupFeaturesWereSpecified: browserNavigationPopupFeaturesWereSpecified(windowFeatures: windowFeatures),
            hasRecentMiddleClickIntent: CmuxWebView.hasRecentMiddleClickIntent(for: webView)
        )

        if isScriptedPopup {
            let popupWebView = controller?.createNestedPopup(
                configuration: configuration,
                windowFeatures: windowFeatures
            )
            popupWebView?.applyBrowserUserAgentPolicy(for: navigationAction.request.url)
            return popupWebView
        }

        if navigationAction.request.url != nil {
            controller?.openInOpenerTab(navigationAction.request)
        }
        return nil
    }

    // MARK: - JS Dialogs (parity with main browser)

    private func javaScriptDialogTitle(for webView: WKWebView) -> String {
        if let absolute = webView.url?.absoluteString, !absolute.isEmpty {
            return String(localized: "browser.dialog.pageSaysAt", defaultValue: "The page at \(absolute) says:")
        }
        return String(localized: "browser.dialog.pageSays", defaultValue: "This page says:")
    }

    private func presentDialog(
        _ alert: NSAlert,
        for webView: WKWebView,
        completion: @escaping (NSApplication.ModalResponse) -> Void
    ) {
        if let window = webView.window {
            alert.beginSheetModal(for: window, completionHandler: completion)
            return
        }
        completion(alert.runModal())
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = javaScriptDialogTitle(for: webView)
        alert.informativeText = message
        alert.addButton(withTitle: String(localized: "common.ok", defaultValue: "OK"))
        presentDialog(alert, for: webView) { _ in completionHandler() }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = javaScriptDialogTitle(for: webView)
        alert.informativeText = message
        alert.addButton(withTitle: String(localized: "common.ok", defaultValue: "OK"))
        alert.addButton(withTitle: String(localized: "common.cancel", defaultValue: "Cancel"))
        presentDialog(alert, for: webView) { response in
            completionHandler(response == .alertFirstButtonReturn)
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (String?) -> Void
    ) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = javaScriptDialogTitle(for: webView)
        alert.informativeText = prompt
        alert.addButton(withTitle: String(localized: "common.ok", defaultValue: "OK"))
        alert.addButton(withTitle: String(localized: "common.cancel", defaultValue: "Cancel"))

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.font = GlobalFontMagnification.systemFont(ofSize: NSFont.systemFontSize)
        field.stringValue = defaultText ?? ""
        alert.accessoryView = field

        presentDialog(alert, for: webView) { response in
            if response == .alertFirstButtonReturn {
                completionHandler(field.stringValue)
            } else {
                completionHandler(nil)
            }
        }
    }

    func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping ([URL]?) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        panel.begin { result in
            completionHandler(result == .OK ? panel.urls : nil)
        }
    }

    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        decisionHandler(.prompt)
    }
}

// MARK: - PopupNavigationDelegate

@MainActor private class PopupNavigationDelegate: NSObject, WKNavigationDelegate {
    weak var controller: BrowserPopupWindowController?
    private let externalNavigationHandler: BrowserExternalNavigationHandler
    var openAppLinkInBrowserSplit: ((URL) -> Bool)?
    var downloadDelegate: WKDownloadDelegate?
    private let authCallbackNavigationPolicy = BrowserAuthCallbackNavigationPolicy(
        trustedSourcePageOrigin: AuthEnvironment.appSessionHandoffOrigin,
        callbackScheme: AuthEnvironment.callbackScheme
    )
    private let subframeDownloadIntents = BrowserSubframeDownloadIntentTracker()
    private let basicAuthPromptCoordinator = BrowserHTTPBasicAuthPromptCoordinator()
    private let clientCertificateAuthenticationController = BrowserClientCertificateAuthenticationController()
    private let sslBypassState = BrowserSSLTrustBypassState()
    private var lastAttemptedURL: URL?
    private var lastAttemptedRequest: URLRequest?
    private var lastAttemptedRequestWasDiscardedForReplay = false
    private var acceptsSSLTrustBypassMessages = false
    private var activeSSLTrustBypassErrorPageFailedURL: String?
    private var activeSSLTrustBypassReplayRequest: URLRequest?
    private(set) var activeErrorPageDisplayURL: URL?
    private var activeSSLTrustBypassErrorPageRetryRequest: URLRequest?
    private(set) var activePolicyBlockedURL: URL?

    init(
        externalNavigationHandler: BrowserExternalNavigationHandler
    ) {
        self.externalNavigationHandler = externalNavigationHandler
        super.init()
    }

    func cancelPendingAuthenticationPrompts() {
        basicAuthPromptCoordinator.cancelAll()
        clientCertificateAuthenticationController.cancelAll()
    }

    private func recordAttemptedRequest(_ request: URLRequest) {
        sslBypassState.beginObservingServerTrustForNavigation()
        acceptsSSLTrustBypassMessages = false
        activeSSLTrustBypassErrorPageFailedURL = nil
        activeSSLTrustBypassReplayRequest = nil
        activeErrorPageDisplayURL = nil
        activePolicyBlockedURL = nil
        activeSSLTrustBypassErrorPageRetryRequest = nil
        lastAttemptedURL = request.url
        if sslBypassState.canRetainRequestForReplay(request) {
            lastAttemptedRequest = request
            lastAttemptedRequestWasDiscardedForReplay = false
        } else {
            lastAttemptedRequest = nil
            lastAttemptedRequestWasDiscardedForReplay = true
        }
    }

    private func clearAttemptedRequest(discardPendingBypasses: Bool = false) {
        if discardPendingBypasses {
            sslBypassState.clearPendingBypasses()
            acceptsSSLTrustBypassMessages = false
            activeSSLTrustBypassErrorPageFailedURL = nil
        }
        activeSSLTrustBypassReplayRequest = nil
        activeErrorPageDisplayURL = nil
        activePolicyBlockedURL = nil
        activeSSLTrustBypassErrorPageRetryRequest = nil
        lastAttemptedRequest = nil
        lastAttemptedRequestWasDiscardedForReplay = false
        lastAttemptedURL = nil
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

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        let decisionHandler = BrowserNavigationActionDecisionHandler(
            decisionHandler,
            fallbackPolicy: WKNavigationActionPolicy.cancel,
            label: "PopupNavigationDelegate.navigationAction"
        ).closure

        if let url = navigationAction.request.url,
           url.scheme == "cmux-browser-action",
           url.host == "bypass-ssl" {
            decisionHandler(.cancel)
            handleSSLTrustBypassAction(url, in: webView)
            return
        }

        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }

        if navigationAction.navigationType == .linkActivated,
           navigationAction.targetFrame?.isMainFrame != false,
           let appLink = BrowserAppLinkOpenRequest(
               url: url,
               webOrigin: AuthEnvironment.appSessionHandoffOrigin
           ),
           openAppLinkInBrowserSplit?(appLink.destinationURL) == true {
            decisionHandler(.cancel)
            return
        }

        switch externalNavigationHandler.openConfiguredExternallyResult(
            url,
            navigationType: navigationAction.navigationType,
            targetFrameIsMain: navigationAction.targetFrame?.isMainFrame,
            onOpened: { [self] in
                clearAttemptedRequest(discardPendingBypasses: true)
            }
        ) {
        case .opened:
            decisionHandler(.cancel)
            return
        case .failed:
            clearAttemptedRequest(discardPendingBypasses: true)
            decisionHandler(.cancel)
            browserPresentExternalNavigationFailure(
                for: url,
                in: webView
            )
            return
        case .notConfigured:
            break
        }

        let isMainFrame = navigationAction.targetFrame?.isMainFrame != false
        if url.scheme?.lowercased() != AuthEnvironment.callbackScheme.lowercased(),
           !BrowserURLAllowlistPolicy(defaults: .standard).allows(url) {
            decisionHandler(.cancel)
            if isMainFrame {
                blockURLAllowlistNavigation(url, in: webView)
            }
            return
        }

        let authCallbackDisposition = authCallbackNavigationPolicy.disposition(
            for: navigationAction,
            url: url
        )
        if authCallbackNavigationPolicy.consume(
            disposition: authCallbackDisposition,
            callbackURL: url,
            sourcePageURL: webView.url,
            cancelNavigation: { [self] in
                clearAttemptedRequest(discardPendingBypasses: true)
                decisionHandler(.cancel)
            },
            reportTerminalCancellation: {},
            deliver: authCallbackNavigationPolicy.deliverAuthCallbackInApp,
            completion: { [weak self, weak webView] delivered, returnURL in
                guard let self, let webView else { return }
#if DEBUG
                cmuxDebugLog(
                    "popup.nav kind=deliverNativeAuthCallbackInApp " +
                    "delivered=\(delivered ? 1 : 0) scheme=\(url.scheme ?? "nil")"
                )
#endif
                BrowserAuthCallbackNavigationPolicy.finishDelivery(
                    delivered: delivered,
                    returnURL: returnURL,
                    in: webView,
                    prepareReturnRequest: { [weak self] request in
                        self?.recordAttemptedRequest(request)
                    }
                )
            }
        ) {
            return
        }

        // External URL schemes → hand off to macOS
        if browserShouldRouteExternalNavigation(url) {
            clearAttemptedRequest(discardPendingBypasses: true)
            browserHandleExternalNavigation(
                url,
                source: "popupNavDelegate",
                webView: webView,
                loadFallbackRequest: { [weak controller] request in
                    controller?.requestNavigation(request, in: webView)
                }
            )
            decisionHandler(.cancel)
            return
        }
        let hasUserActivation = browserNavigationHasSimpleUserActivation()
        subframeDownloadIntents.updateIfNeeded(navigationAction, hasUserActivation: hasUserActivation)

        // Only guard main-frame navigations
        guard navigationAction.targetFrame?.isMainFrame != false else {
            if navigationAction.shouldPerformDownload {
                let hasRecordedIntent = subframeDownloadIntents.consume(for: url)
                guard hasUserActivation || hasRecordedIntent else { decisionHandler(.cancel); return }
                decisionHandler(browserShouldBlockInsecureHTTPURL(url) ? .cancel : .download)
                return
            }
            decisionHandler(.allow)
            return
        }

        // Insecure HTTP → show same prompt as main browser
        if browserShouldBlockInsecureHTTPURL(url) {
            #if DEBUG
            cmuxDebugLog("popup.nav.insecureHTTP url=\(url.absoluteString)")
            #endif
            guard let controller else {
                decisionHandler(.cancel)
                return
            }
            controller.presentInsecureHTTPAlert(for: url, in: webView) { policy in
                if policy == .allow,
                   self.restartNavigationForUserAgentPolicyIfNeeded(
                       navigationAction,
                       in: webView,
                       decisionHandler: decisionHandler
                   ) {
                    return
                }
                decisionHandler(policy)
            }
            return
        }

        if navigationAction.shouldPerformDownload {
            clearAttemptedRequest(discardPendingBypasses: true)
            decisionHandler(.download)
            return
        }

        if shouldPreserveSSLTrustBypassForErrorPageNavigation(navigationAction) {
            #if DEBUG
            cmuxDebugLog("popup.nav.preserveSSLBypassErrorPage url=\(url.absoluteString)")
            #endif
        } else if let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" {
            recordAttemptedRequest(navigationAction.request)
        } else {
            clearAttemptedRequest()
        }
        if restartNavigationForUserAgentPolicyIfNeeded(
            navigationAction,
            in: webView,
            decisionHandler: decisionHandler
        ) {
            return
        }
        decisionHandler(.allow)
    }

    private func restartNavigationForUserAgentPolicyIfNeeded(
        _ navigationAction: WKNavigationAction,
        in webView: WKWebView,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) -> Bool {
        guard let controller else {
            _ = webView.browserUserAgentPolicyRestartRequest(
                for: navigationAction.request,
                targetFrameIsMainFrame: navigationAction.targetFrame?.isMainFrame
            )
            return false
        }

        return webView.restartNavigationForBrowserUserAgentPolicyIfNeeded(
            request: navigationAction.request,
            targetFrameIsMainFrame: navigationAction.targetFrame?.isMainFrame,
            decisionHandler: decisionHandler,
            startReplacement: { restartRequest in
                controller.requestNavigation(restartRequest, in: webView)
            }
        )
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        lastAttemptedURL = lastAttemptedURL ?? webView.url ?? lastAttemptedRequest?.url
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if activeSSLTrustBypassReplayRequest != nil || activeSSLTrustBypassErrorPageRetryRequest != nil {
            clearAttemptedRequest(discardPendingBypasses: true)
        } else if activeErrorPageDisplayURL == nil && activePolicyBlockedURL == nil {
            clearAttemptedRequest()
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if activeErrorPageDisplayURL == nil && activePolicyBlockedURL == nil {
            clearAttemptedRequest()
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
            return
        }
        if nsError.domain == "WebKitErrorDomain", nsError.code == 102 {
            return
        }

        let failedURL = nsError.userInfo[NSURLErrorFailingURLStringErrorKey] as? String
            ?? lastAttemptedURL?.absoluteString
            ?? ""
        activeSSLTrustBypassReplayRequest = nil
        activeSSLTrustBypassErrorPageRetryRequest = nil
        activeErrorPageDisplayURL = URL(string: failedURL)
        let canBypass = BrowserErrorPage(
            failedURL: failedURL,
            retry: retryForFailedNavigation(failedURL: failedURL),
            error: nsError,
            sslBypassState: sslBypassState
        ).load(in: webView)
        acceptsSSLTrustBypassMessages = canBypass
        activeSSLTrustBypassErrorPageFailedURL = canBypass ? failedURL : nil
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        let decisionHandler = BrowserNavigationResponseDecisionHandler(
            decisionHandler,
            fallbackPolicy: WKNavigationResponsePolicy.cancel,
            label: "PopupNavigationDelegate.navigationResponse"
        ).closure

        if let url = navigationResponse.response.url,
           !BrowserURLAllowlistPolicy(defaults: .standard).allows(url) {
            decisionHandler(.cancel)
            if navigationResponse.isForMainFrame {
                blockURLAllowlistNavigation(url, in: webView)
            }
            return
        }

        if let scheme = navigationResponse.response.url?.scheme?.lowercased(),
           scheme != "http", scheme != "https" {
            decisionHandler(.allow)
            return
        }

        let contentDisposition = (navigationResponse.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")
        let filenameResolver = BrowserDownloadFilenameResolver()
        let isUserActivatedPreviouslyRenderedSubframePDF = subframeDownloadIntents
            .consumeUserActivatedPreviouslyRenderedSubframePDF(
                responseURL: navigationResponse.response.url,
                mimeType: navigationResponse.response.mimeType,
                isForMainFrame: navigationResponse.isForMainFrame
            )
        let allowsSubframeDownload = navigationResponse.isForMainFrame
            || subframeDownloadIntents.consume(for: navigationResponse.response.url)
            || isUserActivatedPreviouslyRenderedSubframePDF
        if filenameResolver.navigationResponseDownloadReason(
            mimeType: navigationResponse.response.mimeType,
            canShowMIMEType: navigationResponse.canShowMIMEType,
            contentDisposition: contentDisposition,
            isForMainFrame: navigationResponse.isForMainFrame,
            allowsSubframeDownload: allowsSubframeDownload,
            isUserActivatedPreviouslyRenderedSubframePDF: isUserActivatedPreviouslyRenderedSubframePDF
        ) != nil {
            if !navigationResponse.isForMainFrame,
               let url = navigationResponse.response.url,
               browserShouldBlockInsecureHTTPURL(url) {
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.download)
            return
        }

        subframeDownloadIntents.markRenderedSubframePDFIfNeeded(
            responseURL: navigationResponse.response.url,
            mimeType: navigationResponse.response.mimeType,
            isForMainFrame: navigationResponse.isForMainFrame
        )
        decisionHandler(.allow)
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

    func blockURLAllowlistNavigation(_ url: URL, in webView: WKWebView) {
        clearAttemptedRequest(discardPendingBypasses: true)
        activePolicyBlockedURL = url
        BrowserURLAllowlistBlockedPage(
            blockedURL: url,
            isManaged: BrowserURLAllowlistPolicy(defaults: .standard).isManaged
        ).load(in: webView)
        controller?.showBlockedURLAllowlist(url)
    }

    func enforceURLAllowlistPolicy(in webView: WKWebView) {
        guard let url = webView.url,
              !BrowserURLAllowlistPolicy(defaults: .standard).allows(url) else { return }
        blockURLAllowlistNavigation(url, in: webView)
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
        guard activeErrorPageDisplayURL != nil, navigationAction.navigationType == .other else {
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
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if controller?.refusesProxyAuthenticationChallenges == true {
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

        if basicAuthPromptCoordinator.handle(
            challenge: challenge,
            startPrompt: { finishPrompt, registerCancelPrompt in
                browserHandleHTTPBasicAuthenticationChallenge(
                    in: webView, challenge: challenge,
                    registerCancelPrompt: registerCancelPrompt, completionHandler: finishPrompt
                )
            },
            completionHandler: completionHandler
        ) { return }
        if clientCertificateAuthenticationController.handle(
            challenge: challenge, in: webView, completionHandler: completionHandler
        ) { return }

        completionHandler(.performDefaultHandling, nil)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        controller?.handleWebContentProcessTermination(for: webView)
    }
    func recordSubframeDownloadIntent(_ url: URL) {
        subframeDownloadIntents.record(url)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        #if DEBUG
        cmuxDebugLog("popup.download.didBecome source=navigationAction")
        #endif
        download.delegate = downloadDelegate
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        #if DEBUG
        cmuxDebugLog("popup.download.didBecome source=navigationResponse")
        #endif
        download.delegate = downloadDelegate
    }
}
