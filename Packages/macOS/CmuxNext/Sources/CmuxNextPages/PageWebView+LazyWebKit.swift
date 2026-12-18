public import AppKit
import CmuxNextDesign
import CmuxNextErrorJournal
import CmuxNextSettings
public import WebKit

/// Lazy WebKit materialization for Chromium-first ``PageWebView`` instances.
/// Healthy Chromium pages never allocate a hidden `PageWKWebView` or `WKWebViewConfiguration`
/// (saving ~15 ms on creation and ~6-20 ms on window attach/detach), while keeping full
/// fallback fidelity if Chromium fails or a caller explicitly accesses ``PageWebView/webKitView``.
@MainActor
extension PageWebView {
    /// Materializes the WebKit view and bridge on demand (WebKit fallback or direct `webKitView` access).
    @discardableResult
    func ensureWebView() -> PageWKWebView {
        if let existing = _webView { return existing }
        let blueprint = webKitBlueprint
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = blueprint?.overlayProcess?.dataStore ?? .nonPersistent(); configuration.preferences.isElementFullscreenEnabled = false
        configuration.processPool = PageProcessPool.forNewView
        if engineOptions.fullFrameRate { WebKitRenderRate.apply(fullRate: true, to: configuration.preferences) }
        if let root = blueprint?.root ?? Self.servedRoot(for: descriptor) {
            let handler = PageSchemeHandler(page: descriptor, root: root, dynamicSource: dynamicResources)
            configuration.setURLSchemeHandler(handler, forURLScheme: PageDescriptor.scheme)
        }
        inputReadiness.install(on: configuration)
        Self.installPageScripts(configuration.userContentController, documentAttributes: blueprint?.documentAttributes ?? storedDocumentAttributes)
        blueprint?.overlayProcess?.prepare(configuration)
        // webview-allow: lazy WebKit fallback host for a Chromium-first PageWebView
        let made = PageWKWebView(frame: bounds, configuration: configuration)
        _webView = made
        blueprint?.overlayProcess?.joined(made)
        inputReadiness.attach(made)
        if engineOptions.keepsLoadedWeb { WebBundleServedViews.shared.keepLoadedTree(made) }
        let madeBridge = WebKitPageHostBridge(webView: made)
        webKitBridge = madeBridge
        let hideBehindChromium = chromiumSession != nil || chromiumStart != nil
        configureWebView(made, bridge: madeBridge, hidden: hideBehindChromium)
        installDocumentStartTheme()
        allowHealthInjection()
        for (name, handler) in chromiumMessageHandlers {
            let controller = made.configuration.userContentController
            controller.removeScriptMessageHandler(forName: name, contentWorld: .page)
            controller.add(PageMessageRelay(view: self, handler: handler), contentWorld: .page, name: name)
        }
        return made
    }

    func ensureWebKitBridge() -> any PageHostBridge {
        _ = ensureWebView()
        return webKitBridge ?? DeferredPageHostBridge()
    }

    func configureWebView(_ madeWebView: PageWKWebView, bridge madeBridge: WebKitPageHostBridge, hidden: Bool) {
        // The web view got the keyboard: WebKit focuses no element by itself, so the page focuses its
        // primary input (Monaco) when nothing has focus (pane-focus-DESIGN.md P1).
        madeWebView.onBecameFirstResponder = { [weak self] in self?.send(command: PageNativeOp.focusContent) }
        madeWebView.contextMenuTail = { [weak self] menu in self?.appendDeveloperTools(to: menu) }
        madeWebView.autoresizingMask = [.width, .height]
        madeWebView.allowsBackForwardNavigationGestures = false
        madeWebView.allowsLinkPreview = false
        madeWebView.clearPageBackground()
        // Web Inspector in every build (Inspect Element, Cmd-Opt-I), but never on a page that refuses probes.
        madeWebView.isInspectable = !refusesProbes
        madeWebView.navigationDelegate = self
        madeWebView.uiDelegate = fileChooser
        madeWebView.onUserEvent = { [weak self] press in self?.noteTouch(press: press) }
        madeWebView.pageAcceptsFirstMouse = { [weak self] in
            guard let self else { return false }
            return descriptor.acceptsFirstMouse || engineOptions.acceptsFirstMouse
        }
        madeWebView.refusesKeyFocus = storedRefusesKeyFocus
        madeWebView.passesScrollWheel = storedPassesScrollWheel
        madeWebView.fileDrop = storedFileDrop
        madeWebView.onFilesDropped = onFilesDropped
        madeWebView.onPaste = onPaste
        madeWebView.contextMenuEditor = storedContextMenuEditor
        madeWebView.pageZoom = pageZoom
        madeWebView.frame = bounds
        madeWebView.isHidden = hidden
        if let chromiumView = chromiumSession?.page.contentView, chromiumView.superview === self {
            addSubview(madeWebView, positioned: .below, relativeTo: chromiumView)
        } else {
            addSubview(madeWebView)
        }
        #if DEBUG || CMUX_BENCH_HOOKS
        // Automation launches (no activation, a GUI host whose windows macOS reports occluded):
        // WebKit stops drawing an occluded window, so captures saw an empty page. DEBUG only;
        // users keep WebKit's occlusion throttling.
        if Self.rendersWhenCovered(ProcessInfo.processInfo.environment) { keepRenderingWhenCovered() }
        #endif
        // Console errors, uncaught errors and rejections go to the error journal (`cmux errors`).
        ConsoleErrorCapture(page: descriptor.id).install(in: madeWebView.configuration.userContentController)
        PagePaintProbe.install(in: madeWebView.configuration.userContentController) { [weak self] in
            self?.drawn.confirmPaint() // painted once a frame at the size it shows at is on screen (PageDrawnSize)
        }
        // A page the router serves no host ops (an app page) gets no title row press either: its report
        // would move, zoom or minimize the window, a host op outside its namespace.
        if descriptor.servesHostOps {
            PageTitleRowPress.install(in: madeWebView.configuration.userContentController) { [weak self] in self?.titleRowPressed($0) }
        }
        // A VoiceOver press sends the view no event; its trusted click in the page counts instead (manaflow-ai/cmux#37809).
        PageAccessibilityPress.install(on: madeWebView) { [weak self] in self?.webViewIfLoaded?.noteAccessibilityPress() }
        madeBridge.install { [weak self] message in
            await self?.receive(message)
        }
    }
}

/// Placeholder bridge held by a Chromium-first ``PageWebView`` until Chromium attaches (or WebKit
/// materializes on fallback), avoiding eager `WKWebView` creation on the main thread.
@MainActor
final class DeferredPageHostBridge: PageHostBridge {
    let engine: PageHostEngine = .cef
    func install(_ handler: @escaping PageHostHandler) {}
    func evaluate(_ script: String) {}
    func uninstall() {}
}
