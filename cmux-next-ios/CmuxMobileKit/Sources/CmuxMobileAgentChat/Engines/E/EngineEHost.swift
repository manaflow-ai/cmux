#if os(iOS)
import CmuxMobileDesign
import UIKit
import WebKit

/// Where the reader is in the page's transcript (the page's `cmuxPhone` `place` message).
struct EngineEPlace: Equatable {
    /// At the newest row (within the page's 24 px).
    var atLatest: Bool
    /// 0 at the oldest row loaded, 1 at the bottom.
    var position: CGFloat
    /// The transcript scroller's offset and its scroll range, in CSS px (points).
    var scrollTop: CGFloat
    var range: CGFloat
}

/// The rows the page drew in one frame, for the bench (`cmuxPhone` `rows`): ids and rects in the web view's
/// coordinates, with the scroller's offset when they were read.
struct EngineEDrawnRows {
    var scrollTop: CGFloat
    var rows: [(id: String, frame: CGRect)]
}

/// The Mac's agent chat page in a web view, as engine E hosts it: the page's bundle from the app (EngineEPage),
/// its native host calls (`agentSession`, the Mac's protocol) answered here, its acpmux frames carried to an
/// ``EngineEBridge`` over the chat store, and the phone's own calls (`cmuxPhone`: where the reader is, drawn rows).
///
/// A host is made before a chat needs it (``EngineEPool``): the page loads and runs, and its handshake (`ready`)
/// waits until ``claim(_:)`` names the chat, so an opened chat only attaches and draws.
@MainActor
final class EngineEWebHost: NSObject {
    /// The size the last chat laid its page out at (EngineEController), for the next prewarmed page.
    static var lastSize: CGSize?

    let webView: WKWebView
    private(set) var bridge: EngineEBridge?
    /// The page's `ready` asks, waiting for a chat.
    private var waitingReady: [@MainActor @Sendable (Any?, String?) -> Void] = []
    /// Frames the page sent before the chat was named.
    private var earlyFrames: [String] = []
    private var handshake: EngineEJSON?
    private var connection = 0
    private var pushSeq = 0
    private var outbox: [String] = []
    private var flushQueued = false
    /// The page's `__cmuxPhoneHost` seed, kept current, so a page that reloads starts from it.
    private var seed: EngineEJSON
    /// The page asked for its chat (`ready`): its host hooks are in, so a seed change reaches it at once.
    /// Before that a script evaluated now lands in the blank document the load replaces, and the page
    /// starts from its document-start script, which is kept current instead.
    private var pageReady = false

    var onPlace: ((EngineEPlace) -> Void)?
    var onRows: ((EngineEDrawnRows) -> Void)?
    /// The page drew its first chat frame (`pane.painted`).
    var onPainted: (() -> Void)?
    var openURL: ((URL) -> Void)?
    private(set) var painted = false

    init(root: URL, seed: EngineEJSON) {
        self.seed = seed
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(EngineESchemeHandler(root: root), forURLScheme: EngineEPage.scheme)
        // The page keeps nothing between launches: its state is the store's.
        configuration.websiteDataStore = .nonPersistent()
        configuration.suppressesIncrementalRendering = false
        configuration.dataDetectorTypes = []
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        let controller = WKUserContentController()
        configuration.userContentController = controller
        controller.addUserScript(Self.seedScript(seed))
        // The last chat's size (or a phone-sized placeholder before the first) until the chat's view places it,
        // so a prewarmed page lays out once at about its size.
        let size = Self.lastSize ?? CGSize(width: 402, height: 874) // width-allow: a placeholder frame replaced at layout
        let frame = CGRect(origin: .zero, size: size)
        webView = WKWebView(frame: frame, configuration: configuration)
        super.init()
        let proxy = EngineEMessageProxy(owner: self)
        controller.addScriptMessageHandler(proxy, contentWorld: .page, name: "agentSession")
        controller.add(proxy, contentWorld: .page, name: "cmuxPhone")
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.isOpaque = false
        let background = UIColor.cmuxMobileBackground
        webView.backgroundColor = background
        webView.underPageBackgroundColor = background
        // The document never scrolls: the transcript is the page's own scroller (a WKChildScrollView).
        let scroll = webView.scrollView
        scroll.isScrollEnabled = false
        scroll.bounces = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.backgroundColor = background
        scroll.pinchGestureRecognizer?.isEnabled = false
        #if DEBUG
        webView.isInspectable = true
        #endif
        webView.load(URLRequest(url: EngineEPage.indexURL))
    }

    // MARK: The chat

    /// Names the chat this page shows: its handshake answers, and its acpmux frames go to the chat's bridge.
    func claim(_ store: AgentChatStore, seed: EngineEJSON) {
        updateSeed(seed)
        let bridge = EngineEBridge(store: store)
        bridge.send = { [weak self] frames in self?.push(frames) }
        self.bridge = bridge
        handshake = [
            "protocolVersion": 2,
            "transport": "acpmux-bridge",
            "sessionId": bridge.session,
            "sessionMustExist": true,
            "linkScheme": "cmux",
            "machineName": store.summary.macName,
        ]
        let waiting = waitingReady
        waitingReady = []
        for reply in waiting { reply(Self.success(handshake), nil) }
        let frames = earlyFrames
        earlyFrames = []
        for frame in frames { bridge.receive(frame) }
    }

    /// Sets the page's theme, insets, text scale or bench flag (any subset): kept for a reload and sent now.
    func updateSeed(_ changes: EngineEJSON) {
        for (key, value) in changes { seed[key] = value }
        if pageReady { apply(changes) } else { replaceSeedScript() }
    }

    /// Hands `changes` to the loaded page's host hooks (phoneHost.ts `cmuxPhoneHost`).
    private func apply(_ changes: EngineEJSON) {
        let json = EngineEBridge.frame(changes)
        evaluate("""
        (function (c) {
          window.__cmuxPhoneHost = Object.assign(window.__cmuxPhoneHost || {}, c);
          var h = window.cmuxPhoneHost;
          if (!h) return;
          if (c.theme) h.theme(c.theme);
          if (c.top !== undefined || c.dock !== undefined) h.insets({ top: c.top, dock: c.dock });
          if (c.textScale) h.textScale(c.textScale);
          if (c.bench !== undefined) h.bench(c.bench);
        })(\(json));
        """)
    }

    func evaluate(_ script: String) {
        webView.evaluateJavaScript(script, in: nil, in: .page) { _ in }
    }

    // MARK: Pushes

    private func push(_ frames: [String]) {
        outbox.append(contentsOf: frames)
        guard !flushQueued else { return }
        flushQueued = true
        // Every frame of one main-actor turn goes in one push (a page applies a push in one task).
        Task { @MainActor [weak self] in self?.flush() }
    }

    private func flush() {
        flushQueued = false
        guard connection > 0, !outbox.isEmpty else { return }
        pushSeq += 1
        let event: [String: Any] = ["connection": connection, "frames": outbox, "seq": pushSeq]
        outbox = []
        webView.callAsyncJavaScript("window.cmuxAcpmuxTransport?.receive(event);", arguments: ["event": event], in: nil, in: .page) { _ in }
    }

    // MARK: The page's calls

    fileprivate func handle(method: String, params: [String: Any], reply: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        switch method {
        case "ready":
            // The page's hooks are in: it gets the whole seed now, whatever it started from (a spare's
            // placeholder insets, or changes made while it loaded).
            pageReady = true
            apply(seed)
            if let handshake { reply(Self.success(handshake), nil) } else { waitingReady.append(reply) }
        case "transport.open":
            connection += 1
            reply(Self.success(["connection": connection]), nil)
            if !outbox.isEmpty { flush() }
        case "transport.send":
            let frames = params["frames"] as? [String] ?? []
            reply(Self.success(nil), nil)
            if let bridge { for frame in frames { bridge.receive(frame) } } else { earlyFrames.append(contentsOf: frames) }
        case "transport.ack", "transport.close":
            reply(Self.success(nil), nil)
        case "cmux.page.heartbeat":
            reply(Self.success(["rest": true]), nil)
        case "pane.painted":
            reply(Self.success(nil), nil)
            if !painted {
                painted = true
                onPainted?()
            }
        case "pane.context":
            reply(Self.success(["cwd": bridge?.store.summary.cwd ?? "", "urls": [String]()]), nil)
        case "browser.open", "link.open":
            reply(Self.success(nil), nil)
            if let text = params["url"] as? String, let url = URL(string: text) { openURL?(url) }
        case "session.persist", "chat.persistSession", "file.open", "link.openPath":
            reply(Self.success(nil), nil)
        default:
            if Self.quietOps.contains(method) || method.hasPrefix("chat.tail") || method.hasPrefix("chat.snapshot")
                || method.hasPrefix("chat.scrollAnchor") || method.hasPrefix("newTab.") || method.hasPrefix("pane.") {
                reply(Self.success(nil), nil)
            } else {
                reply(["ok": false, "error": ["code": "native.unsupported", "origin": "native", "message": "Not on this device"]], nil)
            }
        }
    }

    fileprivate func phone(_ body: [String: Any]) {
        switch body["kind"] as? String {
        case "place":
            onPlace?(EngineEPlace(
                atLatest: body["atLatest"] as? Bool ?? true,
                position: Self.number(body["position"]) ?? 1,
                scrollTop: Self.number(body["scrollTop"]) ?? 0,
                range: Self.number(body["range"]) ?? 0))
        case "rows":
            let rows = (body["rows"] as? [[Any]] ?? []).compactMap { row -> (String, CGRect)? in
                guard row.count == 5, let id = row[0] as? String,
                      let x = Self.number(row[1]), let y = Self.number(row[2]), let w = Self.number(row[3]), let h = Self.number(row[4]) else { return nil }
                return (id, CGRect(x: x, y: y, width: w, height: h))
            }
            onRows?(EngineEDrawnRows(scrollTop: Self.number(body["scrollTop"]) ?? 0, rows: rows))
        default:
            break
        }
    }

    /// Host calls the Mac answers with work this phone has no part in (a tab row, checkpoints, the composer's own
    /// echo): answered empty, as the dev host answers them.
    private static let quietOps: Set<String> = [
        "nowPlaying.command", "shortcut.edit", "tab.jump", "tab.open", "action.run", "transport.gesture",
    ]

    static func success(_ value: Any?) -> [String: Any] { ["ok": true, "value": value ?? NSNull()] }

    static func number(_ value: Any?) -> CGFloat? {
        switch value {
        case let number as NSNumber: CGFloat(number.doubleValue)
        case let double as Double: CGFloat(double)
        default: nil
        }
    }

    /// The document-start script: marks the page as the phone's (phoneHost.ts, phoneHost.css) with its first
    /// theme and insets, and holds the page at its own scale (no pinch, no double-tap zoom).
    static func seedScript(_ seed: EngineEJSON) -> WKUserScript {
        WKUserScript(source: seedSource(seed), injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)
    }

    /// The document-start script holds the current seed, for a page still loading or about to load again.
    private func replaceSeedScript() {
        let controller = webView.configuration.userContentController
        controller.removeAllUserScripts()
        controller.addUserScript(Self.seedScript(seed))
    }

    static func seedSource(_ seed: EngineEJSON) -> String {
        """
        document.documentElement.dataset.cmuxHost = "phone";
        window.__cmuxPhoneHost = \(EngineEBridge.frame(seed));
        (function () {
          var lock = function () {
            var meta = document.querySelector('meta[name="viewport"]');
            if (!meta) { meta = document.createElement("meta"); meta.name = "viewport"; document.head.appendChild(meta); }
            meta.setAttribute("content", "width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no, viewport-fit=cover");
          };
          if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", lock, { once: true }); else lock();
        })();
        """
    }
}

extension EngineEWebHost: WKNavigationDelegate, WKUIDelegate {
    /// Only the page itself loads in the web view: a link opens outside it (Safari, or the app's own routes).
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { return decisionHandler(.cancel) }
        if url.scheme == EngineEPage.scheme, url.host == EngineEPage.host, action.targetFrame?.isMainFrame != false,
           url.path == EngineEPage.indexURL.path {
            return decisionHandler(.allow)
        }
        // Subframes the page draws itself (a rendered preview) stay on its own origin.
        if url.scheme == EngineEPage.scheme, action.targetFrame?.isMainFrame == false { return decisionHandler(.allow) }
        if url.scheme == "about" { return decisionHandler(.allow) }
        decisionHandler(.cancel)
        if action.navigationType == .linkActivated { openURL?(url) }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url { openURL?(url) }
        return nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        webView.scrollView.pinchGestureRecognizer?.isEnabled = false
    }

    /// The page's process ended (memory): the page loads again and attaches again; the chat is the store's.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        connection += 1
        outbox = []
        painted = false
        if let store = bridge?.store {
            let restored = EngineEBridge(store: store)
            restored.send = { [weak self] frames in self?.push(frames) }
            bridge = restored
        }
        pageReady = false
        replaceSeedScript()
        webView.reload()
    }
}

/// The page's message handlers. The user content controller keeps its handlers, so this keeps the host weakly.
private final class EngineEMessageProxy: NSObject, WKScriptMessageHandlerWithReply, WKScriptMessageHandler {
    weak var owner: EngineEWebHost?

    init(owner: EngineEWebHost) {
        self.owner = owner
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        MainActor.assumeIsolated {
            guard let owner, message.frameInfo.isMainFrame,
                  let body = message.body as? [String: Any], let method = body["method"] as? String else {
                return replyHandler(["ok": false, "error": ["code": "native.bad_request", "origin": "native"]], nil)
            }
            owner.handle(method: method, params: body["params"] as? [String: Any] ?? [:], reply: replyHandler)
        }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated {
            guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any] else { return }
            owner?.phone(body)
        }
    }
}

/// The page's look from the phone's own colors (the Mac's `AgentPaneTheme` keys): the stock chat's background,
/// labels, fills and status colors, so the page reads as the rest of the app in light and dark.
@MainActor
enum EngineETheme {
    static func json(_ traits: UITraitCollection) -> EngineEJSON {
        func css(_ color: UIColor) -> String {
            var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
            color.resolvedColor(with: traits).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
            let channel = { (value: CGFloat) in Int((min(max(value, 0), 1) * 255).rounded()) }
            return "rgba(\(channel(red)), \(channel(green)), \(channel(blue)), \(String(format: "%.3f", alpha)))"
        }
        let dark = traits.userInterfaceStyle == .dark
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        let palette: [UInt32] = dark
            ? [0x1C1C1E, 0xFF6961, 0x7FD88F, 0xFFD479, 0x6CB6FF, 0xDA9BFF, 0x76D6FF, 0xD1D1D6,
               0x8E8E93, 0xFF8A80, 0x9BE7A6, 0xFFE08A, 0x99CCFF, 0xE5B8FF, 0x9EE4FF, 0xFFFFFF]
            : [0x1C1C1E, 0xC4271D, 0x1F7A35, 0x8A6100, 0x0B5CAD, 0x8A3FB5, 0x0B6F8A, 0x5C5C63,
               0x6E6E73, 0xD93025, 0x237F3B, 0x9A6B00, 0x1565C0, 0x9C4DCC, 0x00809E, 0x3A3A3C]
        return [
            "isDark": dark,
            "pageBackground": css(.cmuxMobileBackground),
            "surfaceBackground": css(.cmuxMobileBackground),
            "surfaceElevatedBackground": css(.cmuxMobileCodeBackground),
            "inputBackground": css(.cmuxMobileFill),
            "border": css(.separator),
            "borderStrong": css(.opaqueSeparator),
            "text": css(.label),
            "mutedText": css(.secondaryLabel),
            "softText": css(.tertiaryLabel),
            "accent": css(.label),
            "onAccent": css(.systemBackground),
            "accentSoft": css(.cmuxMobileFillSelected),
            "litGlyph": css(.label),
            "accentText": css(.cmuxMobileBackground),
            "danger": css(.cmuxMobileDanger),
            "warning": css(.cmuxMobileWarning),
            "success": css(.cmuxMobileSuccess),
            "highlight": css(.systemBlue),
            "highlightText": css(.white),
            "shadow": dark ? "rgba(0, 0, 0, 0.5)" : "rgba(0, 0, 0, 0.12)",
            "palette": palette.map { hex in
                css(UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                            blue: CGFloat(hex & 0xFF) / 255, alpha: 1))
            },
            // The page's fades and moves, as the Mac paces its web pages; none with Reduce Motion.
            "motion": [
                "hover": 0.12, "hoverOut": 0.18, "focus": 0.12, "fadeIn": 0.15, "fadeOut": 0.12,
                "move": reduceMotion ? 0 : 0.25,
            ],
            "statusIndicators": reduceMotion ? "static" : "animated",
        ]
    }

    /// The chat's text size as a factor of the default (Dynamic Type), for `--cmux-chat-text-scale`.
    static func textScale(_ traits: UITraitCollection) -> Double {
        Double(UIFontMetrics(forTextStyle: .body).scaledValue(for: 17, compatibleWith: traits) / 17)
    }
}

/// One page loaded ahead of the chat that shows it (a cold WebContent process and the page's script cost
/// hundreds of milliseconds): taken when a chat opens on engine E, made again once that chat closes.
@MainActor
enum EngineEPool {
    private static var spare: EngineEWebHost?
    private static var refill: Task<Void, Never>?

    /// A host for a chat: the spare when there is one, else a new one.
    static func take(seed: EngineEJSON) -> EngineEWebHost? {
        guard let root = EngineEPage.root else { return nil }
        if let spare {
            self.spare = nil
            return spare
        }
        return EngineEWebHost(root: root, seed: seed)
    }

    /// Loads a spare page now if there is none (a chat on engine E closed, or the switch picked E).
    static func warm(after delay: Duration = .zero) {
        guard spare == nil, refill == nil, EngineEPage.root != nil else { return }
        refill = Task { @MainActor in
            if delay > .zero { try? await Task.sleep(for: delay) }
            refill = nil
            guard spare == nil, let root = EngineEPage.root else { return }
            let traits = UITraitCollection.current
            spare = EngineEWebHost(root: root, seed: [
                "theme": EngineETheme.json(traits), "textScale": EngineETheme.textScale(traits), "top": 0, "dock": 0,
            ])
        }
    }
}
#endif
