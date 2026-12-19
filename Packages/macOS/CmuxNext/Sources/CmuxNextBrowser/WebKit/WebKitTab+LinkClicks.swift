import AppKit
import WebKit

/// Link clicks of a WebKit tab. Modified clicks follow the engine's
/// `BrowserLinkClickMapping` (Chrome's defaults: Cmd-click and middle click
/// open a background tab, Shift-Cmd-click a foreground tab, Shift-click a
/// new window, Option-click downloads). The link menu is the host's
/// (`WebKitContextHit`, `BrowserHitMenu` in the App).
extension WebKitTab {
    typealias LinkClick = WebKitLinkClick

    /// The last right-click's hit when it is fresh, once.
    func takeContextHit(now: ContinuousClock.Instant = .now) -> BrowserContextMenuTarget? {
        defer { contextHit = nil }
        guard let hit = contextHit, now - hit.at <= WebKitContextHit.freshness else { return nil }
        return hit.target
    }
}

/// What a link click with modifiers does in a WebKit tab.
enum WebKitLinkClick: Equatable {
    /// A plain click: the page's own behavior (a link loads here, a
    /// `target=_blank` link opens a selected tab).
    case pageDefault
    /// A modified click mapped to the current tab.
    case navigate
    case open(BrowserNewTabDisposition)
    case download

    /// What a click does in `tab` (`WebKitEngine.linkClicks`).
    @MainActor
    init(_ action: WKNavigationAction, in tab: WebKitTab) {
        self.init(flags: action.modifierFlags, button: action.buttonNumber, mapping: tab.engine?.linkClicks ?? .chrome)
    }

    /// The modifiers of a link click (`button` 2 is the middle button) through `mapping`, from Rust (cmux-browser-rules
    /// `links.rs`, op `browser_rules_webkit_link_click`); the page's own behavior when it gives none.
    init(flags: NSEvent.ModifierFlags, button: Int, mapping: BrowserLinkClickMapping) {
        let reply = BrowserLinkRulesFFI.rules("webkit_link_click", [
            "command": flags.contains(.command), "shift": flags.contains(.shift), "option": flags.contains(.option),
            "button": button, "mapping": mapping.wire,
        ]) as? [String: Any]
        switch reply?.first?.key {
        case "navigate": self = .navigate
        case "download": self = .download
        case "open":
            let name = ((reply?["open"] as? [String: Any])?["_0"] as? String).flatMap(BrowserNewTabDisposition.init(rawValue:))
            self = name.map(WebKitLinkClick.open) ?? .pageDefault
        default: self = .pageDefault
        }
    }

    /// A modified click mapped to the current tab or to a download, on a
    /// link that opens a page window: the opener loads or downloads it, and
    /// no page is created. False for every other click.
    @MainActor
    func runsInOpener(_ request: URLRequest, tab: WebKitTab) -> Bool {
        switch self {
        case .navigate:
            if tab.resumeIfSuspended() { tab.webView.load(request) }
        case .download:
            guard let url = request.url, WebKitTab.isWebScheme(url), tab.resumeIfSuspended() else { return true }
            tab.admitDownload(url) { allowed in
                guard allowed, tab.resumeIfSuspended() else { return }
                tab.webView.startDownload(using: request) { [weak tab] download in tab?.downloads.register(download, source: url) }
            }
        case .open, .pageDefault:
            return false
        }
        return true
    }
}
