import AppKit
import CmuxNextDesign
import WebKit

/// `WKWebView` with cmux context menu wording. The host routes app shortcuts
/// app-wide before any view; the keys a page may own (Find and its
/// neighbors) go to the page first, and the host runs its action when WebKit
/// sends the key back unhandled (`KeyRouter+PageFirstKeys`).
// webview-allow: the WebKit browser engine; BrowserEngineResolver picks it
final class WebKitWebView: WKWebView {
    weak var owner: WebKitTab?
    /// WebKit's `WebPageProxy::m_isSuspended`, kept where cmux sends `_suspendPage:` and `_resumePage:` the
    /// way WebKit keeps it (`WebKitTab+Freeze`): set on a suspend, cleared on a resume, each only while the
    /// page's process runs. True after that process ended: WebKit then never resumes the page.
    var pageSuspended = false
    /// The last mouse-down or key-down the user gave this view: a page may
    /// enter pane fullscreen only shortly after one (transient activation).
    private(set) var lastUserInput: ContinuousClock.Instant?

    /// Shown again in its window (a tab switch back): WebKit has noted it; the page hears it in this turn
    /// (`WebKitTab+ShownInTurn`).
    override func viewDidUnhide() {
        super.viewDidUnhide()
        owner?.pageViewDidUnhide()
    }

    override func mouseDown(with event: NSEvent) {
        // A Control-click opens a menu too: only automation's own press suppresses it.
        suppressesNextMenu = false
        lastUserInput = .now
        owner?.automaticDownloads.userGesture()
        if let owner { owner.engine?.scheduleClickFixCheck(on: owner) }
        super.mouseDown(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        if let owner { owner.engine?.scheduleClickFixCheck(on: owner) }
        super.mouseUp(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        lastUserInput = .now
        owner?.automaticDownloads.userGesture()
        // Only the press automation marked (`agentRightMouseDown`) loses its
        // menu, which would take the person's mouse and keyboard; any other
        // press, the person's, keeps it.
        suppressesNextMenu = event === agentMenuEvent
        agentMenuEvent = nil
        super.rightMouseDown(with: event)
    }

    /// Whether the next context menu comes from an automation right-click
    /// (`willOpenMenu` empties it, so AppKit shows nothing).
    private var suppressesNextMenu = false
    /// The right-button press automation is delivering now.
    var agentMenuEvent: NSEvent?

    override func otherMouseDown(with event: NSEvent) {
        lastUserInput = .now
        owner?.automaticDownloads.userGesture()
        super.otherMouseDown(with: event)
    }

    /// Escape always leaves pane fullscreen, whatever the page does with
    /// the key (a page can swallow it before the shim sees it).
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, let owner, owner.state.isContentFullscreen {
            owner.leaveContentFullscreen()
            return
        }
        lastUserInput = .now
        owner?.automaticDownloads.userGesture()
        if let owner { owner.engine?.scheduleClickFixCheck(on: owner) }
        super.keyDown(with: event)
    }

    /// Whether the user gave input within `window` (default: Chromium's
    /// 5-second transient activation).
    func hadRecentUserInput(within window: Duration = .seconds(5)) -> Bool {
        lastUserInput.map { ContinuousClock.now - $0 <= window } ?? false
    }

    /// The host's link, image and selection rows replace WebKit's
    /// (`adjustContextMenu`); WebKit's other "Open … in New Window" items
    /// open cmux tabs (the request arrives at `createWebViewWith`), so they
    /// are renamed to match.
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        if suppressesNextMenu {
            suppressesNextMenu = false
            menu.removeAllItems()
            return
        }
        super.willOpenMenu(menu, with: event)
        adjustContextMenu(menu)
        menu.confineTracking(at: event, in: self)
    }

    override func didCloseMenu(_ menu: NSMenu, with event: NSEvent?) {
        super.didCloseMenu(menu, with: event)
        menu.restoreTrackingDelegate()
    }

    /// The host rows for the last right-click's hit (none when the hit
    /// script did not report, such as on a PDF: WebKit's rows stay) and
    /// the renames.
    func adjustContextMenu(_ menu: NSMenu) {
        if let owner, owner.hasDelegate, let hit = owner.takeContextHit() {
            WebKitContextHit.removeEngineRows(from: menu, for: hit)
            owner.emit(.contextMenu(BrowserContextMenuRequest(
                items: [], target: hit, location: .zero,
                insertLeading: { [weak menu] rows in if let menu { WebKitContextHit.insert(rows, into: menu) } },
                completion: nil
            )))
        }
        for item in menu.items {
            switch item.identifier?.rawValue {
            case "WKMenuItemIdentifierOpenImageInNewWindow":
                item.title = Strings.openImageInNewTab
            case "WKMenuItemIdentifierOpenMediaInNewWindow":
                item.title = Strings.openVideoInNewTab
            case "WKMenuItemIdentifierOpenFrameInNewWindow":
                item.isHidden = true
            default:
                break
            }
        }
    }

    var hasKeyboardFocus: Bool {
        guard let responder = window?.firstResponder as? NSView else { return false }
        return responder === self || responder.isDescendant(of: self)
    }
}

/// Breaks the retain cycle between `WKUserContentController` (which retains
/// its handlers) and the tab.
final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: (any WKScriptMessageHandler)?

    init(_ target: any WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}
