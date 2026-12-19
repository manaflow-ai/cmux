public import AppKit
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextWakeups
import Foundation

/// A menu of the page with no room above or below its anchor in the pane shows past the window's
/// edge (cx-6k6cg, ``WebPopupHost``): `popup.show`, `popup.update` and `popup.hide` from the page;
/// the host's `pick`, `highlight` and `dismiss` go back as the window event `cmux-popup`.
extension AgentPaneView {
    func popup(_ method: String, params: [String: Any]) -> [String: Any] {
        switch method {
        case "popup.show", "popup.update":
            guard let model = WebPopupHost.Model(params) else { return AgentPaneReply.failure(code: "invalid_params", message: "Bad popup") }
            let host = popupHostStorage ?? WebPopupHost(
                webView: webView, zoom: { [weak self] in self?.webView.pageZoom ?? 1 },
                send: { [weak self] event in
                    // A pick in the popup panel is the person's click, as a right-click menu's is (``contextMenu``):
                    // the pane never saw it, so without this the row's action (Cloud options' Open Settings, a
                    // `cmux://settings` link) found no gesture and opened nothing. Script cannot make this AppKit event.
                    if let self, event["type"] as? String == "pick" {
                        AgentPanePersonInput.record(self.model.transport.gestures, sources: self.eventSources)
                    }
                    self?.sendPopupEvent(event)
                })
            popupHostStorage = host
            if method == "popup.update" {
                host.update(model)
                return ["ok": true, "value": [:] as [String: Any]]
            }
            return ["ok": true, "value": host.show(model)]
        case "popup.hide":
            popupHostStorage?.hideRequest(params)
            return ["ok": true, "value": [:] as [String: Any]]
        default:
            return AgentPaneReply.failure(code: "unknown_method", message: "Unknown popup method")
        }
    }

    /// The page's right-click menu (`ui/ContextMenu.tsx`) as a standard macOS menu at the pointer
    /// (``WebContextMenu``): `reply` gets `{picked}` once it closes, null when dismissed.
    static let contextMenuMethod = "contextMenu.show"

    func contextMenu(params: [String: Any], reply: @escaping @MainActor ([String: Any]) -> Void) {
        guard let menu = WebContextMenu(params) else { return reply(["ok": true, "value": ["picked": NSNull()]]) }
        menu.present(in: webView, zoom: webView.pageZoom) { [weak self] picked in
            // A legacy bridge has no PageCallContext. The menu choice itself is the person's
            // gesture, so renew the one-use credit before a page action such as a user-only setting
            // write runs after this reply; a script cannot synthesize this AppKit event.
            if let picked, let self,
               let event = NSApp.currentEvent,
               AgentPanePersonInput.isPerson(event, sources: self.eventSources) {
                if picked.hasPrefix("dictation-source-") {
                    self.model.dictationHandoff.focusForSystemDictation = { [weak self] in self?.focusChat() }
                    self.model.dictationHandoff.recordMenuPick(in: self.model.transport.gestures)
                } else {
                    self.model.transport.gestures.record(click: false)
                }
            }
            reply(["ok": true, "value": ["picked": picked.map { $0 as Any } ?? NSNull()]])
        }
    }

    /// Pops the menu bar's Customizations menu (CustomizationsMenu.swift, found by its identifier,
    /// since this package does not link the settings window) with its top center at `point`, CSS px
    /// in the page's viewport, on the main queue's next turn so the page call returns first; false
    /// when the menu bar has no such menu.
    func popCustomizationsMenu(at point: CGPoint) -> Bool {
        guard let shown = Self.menuBarSubmenu(NSUserInterfaceItemIdentifier("cmux.menu.customizations"),
                                              in: NSApp.mainMenu) else { return false }
        let anchorView: NSView = page?.focusView ?? webView
        let zoom: CGFloat = page.map { CGFloat($0.pageZoom) } ?? webView.pageZoom
        let local = CGPoint(x: point.x * zoom, y: point.y * zoom)
        MainDelivery().later { [weak anchorView] in
            // A view in no window cannot anchor a menu (AppKit raises).
            guard let anchorView, anchorView.window != nil else { return }
            let at = anchorView.isFlipped ? local : CGPoint(x: local.x, y: anchorView.bounds.height - local.y)
            shown.popUpAtPointer(at, in: anchorView)
        }
        return true
    }

    /// Anchors a native New Tab omnibar menu (Extensions, Browser Profile, More) to the clicked
    /// button's CSS rect in viewport pixels on the next main turn so the bridge call returns first.
    func presentNewTabToolbarMenu(_ button: AgentPaneNewTabToolbarButton, rect: CGRect) -> Bool {
        guard window != nil, model.onNewTabToolbarMenu != nil else { return false }
        let zoom = uiPointerPageZoom
        let scaled = CGRect(
            x: rect.minX * zoom,
            y: rect.minY * zoom,
            width: max(1, rect.width * zoom),
            height: max(1, rect.height * zoom)
        )
        let frame = isFlipped
            ? scaled
            : CGRect(x: scaled.minX, y: bounds.height - scaled.maxY, width: scaled.width, height: scaled.height)
        let anchor = toolbarMenuAnchor ?? ToolbarMenuAnchorView()
        toolbarMenuAnchor = anchor
        if anchor.superview !== self { addSubview(anchor) }
        anchor.frame = frame
        MainDelivery().later { [weak self, weak anchor] in
            guard let self, let anchor, self.window != nil, anchor.window != nil,
                  let context = self.model.onNewTabToolbarMenu?() else { return }
            _ = self.toolbarMenuPresenter.present(button, context: context, anchor: anchor)
        }
        return true
    }

    /// Opens a New Tab bar menu (Extensions, Browser Profile, More) under `anchor`, a button of the native bar
    /// over the page (``AgentPaneTopBar``). False when the page has no menu context (not a New Tab page).
    @discardableResult
    public func presentNewTabToolbarMenu(_ button: AgentPaneNewTabToolbarButton, anchor: NSView) -> Bool {
        guard anchor.window != nil, model.onNewTabToolbarMenu != nil else { return false }
        if toolbarMenuPresenter.closeIfOpen(button) { return true }
        MainRunLoopBlock.perform { [weak self, weak anchor] in
            guard let self, let anchor, anchor.window != nil,
                  !anchor.isHiddenOrHasHiddenAncestor, AgentPageDrawnParking.holding(self) == nil,
                  let context = self.model.onNewTabToolbarMenu?() else { return }
            _ = self.toolbarMenuPresenter.present(button, context: context, anchor: anchor)
        }
        return true
    }

    private static func menuBarSubmenu(_ id: NSUserInterfaceItemIdentifier, in menu: NSMenu?) -> NSMenu? {
        for item in menu?.items ?? [] {
            if item.identifier == id, let submenu = item.submenu { return submenu }
            if let found = menuBarSubmenu(id, in: item.submenu) { return found }
        }
        return nil
    }

    private func sendPopupEvent(_ event: [String: Any]) {
        // A row picked in the host's panel is the person's click, but it lands in that panel, never in this web view, so
        // the pane's gesture monitor never saw it. The page replays it as the row's own click, and a row that opens a
        // link (Change default size…, `cmux://settings/…`) then had no gesture to spend (AgentPaneNavigation.openOutside)
        // and nothing happened. Renew the credit as a context menu choice does; a posted click grants nothing.
        if event["type"] as? String == "pick" { Self.recordPick(model.transport.gestures, sources: eventSources) }
        guard JSONSerialization.isValidJSONObject(event),
              let data = try? JSONSerialization.data(withJSONObject: event) else { return }
        evaluateScript("window.dispatchEvent(new CustomEvent('cmux-popup', {detail: \(String(decoding: data, as: UTF8.self))}))")
    }
}

extension AgentPaneView {
    /// A pick in the popup panel records the person's gesture while AppKit dispatches its event (``AgentPanePersonInput``).
    @MainActor static func recordPick(_ gestures: AgentPaneUserGestures, sources: EventSourceProcesses,
                                      event: NSEvent? = NSApp.currentEvent) {
        AgentPanePersonInput.record(gestures, sources: sources, event: event)
    }
}

private final class ToolbarMenuAnchorView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
