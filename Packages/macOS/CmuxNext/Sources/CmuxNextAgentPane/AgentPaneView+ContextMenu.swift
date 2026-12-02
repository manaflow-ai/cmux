import AppKit
import CmuxNextActions
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextPages
public import Foundation
import WebKit

public extension Notification.Name {
    /// Posted by an app-owned web page's context menu for Inspect Element (the page is the object).
    static let cmuxNextInspectUIElement = Notification.Name("cmux.next.inspect-ui-element")
}

/// The agent pane's web view: WebKit's context menu goes through the pane
/// (``AgentPaneView/editContextMenu(_:)``).
// webview-allow: the agent pane's engine page always shows in WebKit
final class AgentPaneWKWebView: WKWebView {
    var contextMenuEditor: (@MainActor (NSMenu) -> Void)?
    /// Files the person dropped on the page, with their URLs: a real gesture page script can't make
    /// (``AgentPaneUpload``, ``AgentPaneDroppedPaths``).
    var onFilesDropped: (@MainActor ([URL]) -> Void)?
    /// A paste is about to reach the page (``AgentPaneDroppedPaths``).
    var onPaste: (@MainActor () -> Void)?

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if let onFilesDropped {
            let urls = AgentPaneDroppedPaths.fileURLs(on: sender.draggingPasteboard)
            if !urls.isEmpty { onFilesDropped(urls) }
        }
        return super.performDragOperation(sender)
    }

    @objc func paste(_ sender: Any?) {
        onPaste?()
        webKitPaste(sender)
    }

    /// Keeps macOS's AutoFill out of this view's context menu (``PageMenuAutoFill``).
    private let menuAutoFill = PageMenuAutoFill()

    override var inputContext: NSTextInputContext? {
        menuAutoFill.hidesInputContext() ? nil : super.inputContext
    }

    /// No caret accessory over the composer, as on the page host (``PageWKWebView``): the
    /// system's input source / Caps Lock bubble beside the caret of an empty prompt covered the
    /// + button (Leo, 2026-10-21).
    @objc var preferredTextAccessoryPlacement: NSTextCursorAccessoryPlacement { .invisible }

    /// The key's edit renders now, not at the next display refresh (``NSView/renderKeyEditNow()``).
    override func keyDown(with event: NSEvent) {
        super.keyDown(with: event)
        renderKeyEditNow()
    }

    override func mouseDown(with event: NSEvent) {
        menuAutoFill.noteContextClick(event)
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        menuAutoFill.noteContextClick(event)
        super.rightMouseDown(with: event)
    }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        menuAutoFill.menuWillOpen()
        contextMenuEditor?(menu)
        // The chat's rows are cmux's: no "Ask Siri" field, Services or Writing Tools from AppKit.
        menu.withoutSystemItems()
        menu.confineTracking(at: event, in: self)
        super.willOpenMenu(menu, with: event)
    }

    override func didCloseMenu(_ menu: NSMenu, with event: NSEvent?) {
        menuAutoFill.menuDidClose()
        super.didCloseMenu(menu, with: event)
        menu.restoreTrackingDelegate()
    }
}

/// Receives the page's report of the message under the pointer (`cmuxAgentContextMenu`), sent on
/// `contextmenu` before WebKit asks the host for the menu. Holds the view weakly (the user content
/// controller retains its handlers).
final class AgentPaneContextMenuReporter: NSObject, WKScriptMessageHandler {
    weak var view: AgentPaneView?

    init(view: AgentPaneView) {
        self.view = view
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let view, message.webView === view.webView, message.frameInfo.isMainFrame else { return }
        view.receiveContextMenuReport(message.body)
        #if DEBUG || CMUX_BENCH_HOOKS
        view.menuReports.reported() // `debug.agent_pane {action: "context_menu"}` waits for it
        #endif
    }
}

/// The target of a context-menu item that runs a closure; the item keeps it alive
/// (`representedObject`, since `target` is weak).
final class AgentPaneMenuAction: NSObject {
    private let handler: () -> Void

    init(handler: @escaping () -> Void) {
        self.handler = handler
    }

    @objc func run() { handler() }

    /// An item titled `title` with an optional SF Symbol, running `handler` when selected.
    static func item(_ title: String, symbol: String?, handler: @escaping () -> Void) -> NSMenuItem {
        let action = AgentPaneMenuAction(handler: handler)
        let item = NSMenuItem(title: title, action: #selector(run), keyEquivalent: "")
        item.target = action
        item.representedObject = action
        item.image = symbol.flatMap(AgentPaneContextMenu.icon)
        return item
    }
}

extension AgentPaneView {
    /// The page's message handler for ``AgentPaneContextMenuReporter``.
    static let contextMenuHandler = "cmuxAgentContextMenu"

    /// Routes WebKit's context menu through the pane and listens for the page's reports. Also takes
    /// a native file drop on the page as the person's gesture (an upload's, ``AgentPaneUpload``), and
    /// records where the files of the person's drop or paste are, for the page's
    /// `chat.attach.dropped` (``AgentPaneDroppedPaths``), and what the person's drop, paste or pick
    /// in the file input says about where they came from, for `chat.attach.source`.
    func installContextMenu() {
        let dropped: @MainActor ([URL]) -> Void = { [weak self] urls in
            guard let self else { return }
            model.hostTouch.mark("drop") // a posted drop too: the page has the files
            // Record every native drop before checking gesture credit. Finder invokes
            // `performDragOperation` without posting a person input event, but the page still
            // needs these paths to link a recording in place instead of uploading its bytes.
            model.droppedPaths.stash(urls, kind: .drop, madeAt: page?.droppedEnteredAt?.timeIntervalSince1970)
            let drag = NSPasteboard(name: .drag)
            // A Chromium drop is dated by its drag's entry, before the page took it (the ask's rule).
            model.droppedPaths.stashSource(
                urls, items: drag.pasteboardItems?.count ?? 0, claimed: AttachmentSource.claimed(on: drag), kind: .drop,
                madeAt: page?.droppedEnteredAt?.timeIntervalSince1970)
            // Finder may invoke this callback without a current person-input event. A local chat
            // still needs the path payload to arrive with the drop so it can link the file in place.
            if model.dropsGoAsLocalPaths { pushDroppedPaths() }
            // WebKit: the drop's event is in dispatch. Chromium: the page host keeps the event from
            // the native drop (`droppedEvent`). A page-window drop has no event and earns no gesture,
            // while its paths remain linkable from the record above.
            guard page?.droppedOnPageWindow != true else { return }
            let event = page?.chromiumPage != nil ? page?.droppedEvent : NSApp.currentEvent
            guard let event, AgentPanePersonInput.isPerson(event, sources: eventSources) else { return }
            model.gestures.record(click: false)
            // Push a remote drop with the gesture. Its one-shot tokens let the host put each file
            // from this Mac without exposing its bytes to the page.
            if model.remoteChat { pushDroppedPaths() }
        }
        // Read as the paste goes to WebKit: the pasteboard WebKit hands the page. As for a drop, only
        // the person's paste (a posted Cmd-V records nothing).
        let pasted: @MainActor () -> Void = { [weak self] in
            self?.model.hostTouch.mark("paste") // a posted paste too: the page has the text
            guard let self, AgentPanePersonInput.currentIsPerson(sources: eventSources) else { return }
            let urls = AgentPaneDroppedPaths.fileURLs(on: .general)
            model.droppedPaths.stash(urls, kind: .paste)
            model.droppedPaths.stashSource(
                urls, items: NSPasteboard.general.pasteboardItems?.count ?? 0,
                claimed: AttachmentSource.claimed(on: .general), kind: .paste)
        }
        // The files the person picked in the file input's open panel (+ > Attach files): only their
        // own metadata can say where they came from, so the record holds their URLs and no claim.
        // WebKit opens the panel only for a user-activated file input, and the person picks the
        // files, so page script can't fill it either. Where they are is kept as for a drop (a chat
        // on this Mac links them in place), and the pick is the person's gesture, as a drop is: the
        // click that opened the panel may be long past its lifetime once they choose, which refused
        // the upload of every picked file (Retry on each tile).
        let chosen: @MainActor ([URL]) -> Void = { [weak self] urls in
            guard let self else { return }
            AgentPanePersonInput.record(model.gestures, sources: eventSources)
            model.droppedPaths.stash(urls, kind: .choose)
            model.droppedPaths.stashSource(urls, items: urls.count, claimed: nil, kind: .choose)
        }
        let edit: @MainActor (NSMenu) -> Void = { [weak self] menu in self?.editContextMenu(menu) }
        if let page {
            (page.onFilesDropped, page.onPaste, page.onFilesChosen) = (dropped, pasted, chosen)
            // Both engines: the page host relays the report (a Chromium page's menu waits for it).
            page.addMessageHandler(Self.contextMenuHandler) { [weak self] body in
                self?.receiveContextMenuReport(body)
                // A More press opens its own menu: no right-click menu waits for it.
                if AgentPaneContextMenu.popUpAnchor(report: body) == nil { self?.menuReports.reported() }
            }
            page.chromiumMenuWait = { [weak self] in await self?.menuReports.untilReported() }
            page.contextMenuEditor = edit
            return
        }
        if let view = webView as? AgentPaneWKWebView { (view.onFilesDropped, view.onPaste) = (dropped, pasted) }
        fileChooser?.onChosen = chosen
        // Never add the handler twice (WebKit throws).
        webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.contextMenuHandler, contentWorld: .page)
        webView.configuration.userContentController.add(AgentPaneContextMenuReporter(view: self), contentWorld: .page,
                                                        name: Self.contextMenuHandler)
        (webView as? AgentPaneWKWebView)?.contextMenuEditor = edit
    }

    /// Undoes ``installContextMenu()`` when the pane closes.
    func removeContextMenu() {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.contextMenuHandler, contentWorld: .page)
        page?.removeMessageHandler(Self.contextMenuHandler)
        page?.chromiumMenuWait = nil
        page?.contextMenuEditor = nil
        page?.onFilesDropped = nil
        page?.onPaste = nil
        page?.onFilesChosen = nil
        fileChooser?.onChosen = nil
        (webView as? AgentPaneWKWebView)?.contextMenuEditor = nil
        (webView as? AgentPaneWKWebView)?.onFilesDropped = nil
        (webView as? AgentPaneWKWebView)?.onPaste = nil
    }

    /// The page's report for the menu about to open (nil: the pointer is not on a message). A
    /// report from a message's More button (`popUp`) opens that message's menu under the button now.
    func receiveContextMenuReport(_ body: Any?) {
        if let anchor = AgentPaneContextMenu.popUpAnchor(report: body) {
            let popupID = (body as? [String: Any])?["popupId"] as? String
            // After the page's message returns, from a run-loop callout, never a main-actor Task: a
            // menu that tracks inside a main-queue job holds the main queue until it closes, and the
            // click that closes it then waits for everything queued meanwhile (Leo, 2026-10-29).
            if let seq = (body as? [String: Any])?["forkDestinations"] as? Int {
                MainRunLoopBlock.perform { [weak self] in self?.popUpForkMenu(through: seq, anchor: anchor, popupID: popupID) }
                return
            }
            let target = AgentPaneMessageTarget(report: body)
            MainRunLoopBlock.perform { [weak self] in self?.popUpMessageMenu(target: target, anchor: anchor, popupID: popupID) }
            return
        }
        messageMenuTarget = AgentPaneMessageTarget(report: body)
        menuSelection = AgentPaneContextMenu.selection(report: body)
    }

    #if DEBUG || CMUX_BENCH_HOOKS
    /// `debug.agent_pane {action: "context_menu", selector}`: a right-click's page report on the first element
    /// matching `selector` (a `contextmenu` event at its center), then the titles of the menu the pane builds
    /// from it, which is never shown. Nil when no element matches.
    /// `run`: the title of a row to choose, as a person's click on it does.
    public func debugContextMenu(selector: String, run: String? = nil) async -> [String]? {
        let found = try? await callPageScript("""
            const el = document.querySelector(selector);
            if (!el) return false;
            const box = el.getBoundingClientRect();
            el.dispatchEvent(new MouseEvent('contextmenu', {bubbles: true, cancelable: true, button: 2,
              clientX: box.left + box.width / 2, clientY: box.top + box.height / 2}));
            return true;
            """, arguments: ["selector": selector])
        guard (found as? Bool) == true else { return nil }
        await menuReports.untilReported()
        let menu = NSMenu()
        editContextMenu(menu)
        if let run, let item = menu.items.first(where: { $0.title == run }), let action = item.action {
            model.gestures.record(click: true)
            NSApp.sendAction(action, to: item.target, from: item)
        }
        return menu.items.map { $0.isSeparatorItem ? "-" : $0.title }
    }
    #endif

    /// Builds the pane's menu from WebKit's for the last report, which it uses up.
    func editContextMenu(_ menu: NSMenu) {
        let target = messageMenuTarget, selection = menuSelection
        messageMenuTarget = nil
        menuSelection = nil
        fillContextMenu(menu, target: target, selection: selection)
    }

    /// More (…) on a message's action row: the menu a right-click on that message opens, with the
    /// same items, under the button (`anchor`, CSS px in the page's viewport), or above it with no
    /// room below.
    private func popUpMessageMenu(target: AgentPaneMessageTarget?, anchor: CGRect, popupID: String?) {
        // NSMenu.popUp returns on selection or cancellation. Early refusals also release the opener.
        defer { reportMessageMenuClosed(popupID) }
        let view: NSView = page?.focusView ?? webView
        guard let target, view.window != nil else { return }
        let menu = NSMenu()
        fillContextMenu(menu, target: target, selection: nil)
        guard !menu.items.isEmpty else { return }
        popUp(menu, from: anchor, in: view)
    }

    /// Opens `menu` from the page's button at `anchor` (CSS px in the page's viewport) in `view`:
    /// under it, or above it when the window has no room below (`AgentPaneContextMenu.popUpOrigin`).
    private func popUp(_ menu: NSMenu, from anchor: CGRect, in view: NSView) {
        guard let window = view.window else { return }
        // View points per CSS px, as the page host (`uiScale` times its zoom) or the pane's WebKit view shows it.
        let zoom: CGFloat = page.map { CGFloat(Double(DesignSettings.shared.uiScale) * $0.additionalZoom) }
            ?? webView.pageZoom * webView.magnification
        // The page's viewport runs down from the view's top.
        let top = anchor.minY * zoom, height = anchor.height * zoom
        let local = CGRect(x: anchor.minX * zoom, y: view.isFlipped ? top : view.bounds.height - top - height,
                           width: anchor.width * zoom, height: height)
        let button = window.convertToScreen(view.convert(local, to: nil))
        // The display holding the button, not the window's main one: a window across two displays
        // would clamp the menu onto the other display, away from its button.
        let origin = AgentPaneContextMenu.popUpOrigin(
            button: button, size: menu.drawnSize, visible: PopupPlacement.screen(for: button, fallback: window)?.visibleFrame,
            window: window.convertToScreen(window.contentLayoutRect))
        menu.popUp(positioning: nil, at: view.convert(window.convertPoint(fromScreen: origin), from: nil), in: view)
    }

    /// The page lit the opener of the menu `popupID` names (`messageMenu.ts`); it goes dark now.
    private func reportMessageMenuClosed(_ popupID: String?) {
        guard let popupID, let data = try? JSONEncoder().encode(popupID) else { return }
        let id = String(decoding: data, as: UTF8.self)
        evaluateScript("window.dispatchEvent(new CustomEvent('cmux-message-menu-closed', {detail: \(id)}))")
    }

    func popUpForkMenu(through seq: Int? = nil, anchor: CGRect? = nil, popupID: String? = nil) {
        // NSMenu.popUp returns on selection or cancellation. Early refusals also release the opener.
        defer { reportMessageMenuClosed(popupID) }
        let view: NSView = page?.focusView ?? webView
        guard let window = view.window else { return }
        let menu = AgentForkMenu.menu { [weak self] destination in
            var params = ["placement": destination.rawValue]
            if let seq { params["throughSeq"] = String(seq) }
            self?.runMessageAction(seq == nil ? "chat.forkTo" : "chat.fork", params)
        }
        menu.themeRows(in: themeScope.fullStrength)
        guard let anchor else {
            menu.popUpAtPointer(view.convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil), in: view)
            return
        }
        popUp(menu, from: anchor, in: view)
    }

    /// The pane's menu for `target` and `selection` in `menu`, which holds WebKit's items (none for More).
    private func fillContextMenu(_ menu: NSMenu, target: AgentPaneMessageTarget?, selection: String?) {
        lastContextMenu = (NSEvent.mouseLocation, ProcessInfo.processInfo.systemUptime)
        let chatMenu = target == nil && selection == nil ? model.chatMenuItems?() ?? [] : []
        let developerTools = PageDeveloperTools()
        AgentPaneContextMenu.rebuild(menu, target: target, selection: selection, devTools: developerTools.isEnabled(), chatMenu: chatMenu,
                                     scope: themeScope.fullStrength, actions: .init(
            copy: { [weak self] text in
                guard let self else { return }
                AgentPanePersonInput.record(self.model.gestures, sources: self.eventSources)
                guard self.model.gestures.consume() else { return }
                self.copyText(text)
            },
            fork: { [weak self] seq in self?.fork(through: seq) },
            retry: { [weak self] row in self?.runMessageAction("chat.retryPrompt", ["rowId": row]) },
            edit: { [weak self] text in self?.runMessageAction("chat.editPrompt", ["text": text]) },
            quoteReply: { [weak self] markdown in self?.runMessageAction("chat.quoteReply", ["markdown": markdown]) },
            attachSelection: { [weak self] text in self?.runMessageAction("chat.attachSelection", ["text": text]) },
            open: { [weak self] url in self?.openLink(url) },
            linkItems: { [weak self] url in
                // A pull request link's row opens the GitHub page or github.com beside this chat.
                var menu = LinkMenu()
                menu.offersGitHubPage = true
                menu.source = self.flatMap { LinkRouter.shared.sourceTab($0) }
                return menu.linkItems(for: url)
            },
            pathItems: { [weak self] path in self?.pathMenuItems(path) },
            openSession: { [weak self] session, sender in
                guard let self else { return }
                AgentPanePersonInput.record(self.model.gestures, sources: self.eventSources)
                AgentPaneOfferOpen.open(session, sender: sender, in: self.model)
            },
            goToSession: { [weak self] session, sender in
                guard let self, let goTo = AgentPaneOfferOpen.goTo(session, sender: sender, in: self.model) else { return nil }
                return { [weak self] in
                    guard let self else { return }
                    AgentPanePersonInput.record(self.model.gestures, sources: self.eventSources)
                    goTo()
                }
            },
            sessionItems: { [weak self] session in self?.model.sessionMenuItems?(session) ?? [] },
            search: { [weak self] text in self?.model.onSearchWeb?(text) },
            pinChapter: { [weak self] rowId, sessionId in
                self?.runMessageAction("chat.pinChapter", ["rowId": rowId, "sessionId": sessionId])
            },
            page: { [weak self] name, params in self?.runMessageAction(name, params) },
            pasteTarget: webView,
            inspectElement: AgentPaneTunables.pointerInspector.value ? {
                NotificationCenter.default.post(name: .cmuxNextInspectUIElement, object: self)
            } : nil,
            inspectWithDevTools: { [weak self] in
                guard let self else { return }
                developerTools.inspect(self.page ?? self.webView)
            }))
    }

    /// Retry, Edit and Resend, Open Image and a path's Open: the page's own actions, with the menu choice as the gesture.
    private func runMessageAction(_ name: String, _ params: [String: String]) {
        guard let data = try? JSONSerialization.data(withJSONObject: params) else { return }
        AgentPanePersonInput.record(model.gestures, sources: eventSources)
        evaluateScript("window.cmuxAgentActions?.['\(name)']?.(\(String(decoding: data, as: UTF8.self)));")
    }

    /// Open Link: outside the pane, on the rule a click on the link follows.
    private func openLink(_ url: URL) {
        AgentPanePersonInput.record(model.gestures, sources: eventSources)
        _ = AgentPaneNavigation.openOutside(url, gestures: model.gestures) { self.openURL($0, []) }
    }

    /// Fork from Here: the turn footer's fork, through the page's own action. The menu choice is
    /// the user's gesture, as a native permission shortcut is.
    private func fork(through seq: Int) {
        AgentPanePersonInput.record(model.gestures, sources: eventSources)
        if NSEvent.modifierFlags.contains(.option) {
            popUpForkMenu(through: seq)
        } else {
            runMessageAction("chat.fork", ["throughSeq": String(seq)])
        }
    }
}

extension AgentPaneView {
    /// Gives a native drop's paths to the page immediately. Local chats link them in place; remote
    /// chats receive one-use put tokens so their host can put each file from this Mac.
    func pushDroppedPaths() {
        let local = model.dropsGoAsLocalPaths
        guard model.remoteChat || local,
              let payload = model.droppedPaths.pushed(local: local),
              let script = AgentPaneDroppedPaths.pushScript(payload) else { return }
        evaluateScript(script)
    }
}
