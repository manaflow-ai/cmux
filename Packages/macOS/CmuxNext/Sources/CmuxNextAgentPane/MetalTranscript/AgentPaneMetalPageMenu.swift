import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextPages
#if DEBUG || CMUX_BENCH_HOOKS

/// A right click on the page's rows (metalRows/rightClick.ts): the page says what the pointer is on, as it does for its own row,
/// and the pane's menu for that opens where the click was (``AgentPaneView/editContextMenu(_:)``).
extension AgentPaneMetalPageRows {
    /// What the page is asked: the row, the card in it, the press of what is under the pointer, and what is selected there.
    nonisolated struct AskedMenu: Encodable, Equatable {
        var id: String, at: String?, press: String?, selected: String?

        init(_ pointed: TranscriptPointed) {
            (id, selected) = (pointed.item, pointed.selected)
            let parts = (pointed.action ?? "").split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            switch parts[0] {
            case "press": press = String((pointed.action ?? "").dropFirst("press:".count))
            case "picture", "sender": press = pointed.action
            // A file a search found, or the one read, is a block of its row.
            case "block" where parts.count > 1: at = parts[1]
            default: press = pointed.link.map { "link:" + $0 }
            }
            at = at ?? pointed.place
            // The page knows what of a row it laid out itself that is.
            if let spot = pointed.spot { press = "spot:\(spot)" }
        }
    }

    static func asks(for menu: AskedMenu) -> String { says(["menu": menu]) }

    /// Opens the menu of a right click at `point` of the Metal view. `pointed` nil, on no row: the chat's own.
    func menu(_ pointed: TranscriptPointed?, at point: NSPoint, pane: AgentPaneView) {
        guard let pointed else {
            pane.receiveContextMenuReport(nil)
            return open(at: point, pane: pane)
        }
        pane.evaluateScript(Self.asks(for: AskedMenu(pointed)))
        // task-owner: one menu per right click; the page's report ends the wait, or its limit
        menuWait = Task { [weak self, weak pane] in
            await pane?.menuReports.untilReported()
            guard let self, let pane else { return }
            self.open(at: point, pane: pane)
        }
    }

    private func open(at point: NSPoint, pane: AgentPaneView) {
        let show = showMenu
        // From a run-loop callout, never inside a main-queue job, which would hold the queue until the menu closes.
        MainRunLoopBlock.perform { [weak pane, weak view = side?.view] in
            guard let pane, let view, view.window != nil || show != nil else { return }
            let menu = NSMenu()
            Self.fill(menu, view, at: point, asWebKit: pane.page?.chromiumPage == nil)
            pane.editContextMenu(menu)
            guard menu.items.contains(where: { !$0.isSeparatorItem }) else { return }
            if let show { show(menu) } else { menu.popUpAtPointer(point, in: view) }
        }
    }

    /// The items an engine has for the selection, by the names the pane's menu knows them by: WebKit's Look Up, and Copy.
    private static func fill(_ menu: NSMenu, _ view: MetalTranscriptNSView, at point: NSPoint, asWebKit: Bool) {
        guard view.surface.selectedText != nil else { return }
        let copy = PageWebView.menuItem(PageWebView.copyTitle) { [weak view] in view?.copy(nil) }
        copy.identifier = NSUserInterfaceItemIdentifier("WKMenuItemIdentifierCopy")
        menu.addItem(copy)
        guard asWebKit, let lookUp = view.lookUpItem(at: point) else { return }
        lookUp.identifier = NSUserInterfaceItemIdentifier(AgentPaneContextMenu.lookUpItem)
        menu.addItem(lookUp)
    }
}
#endif
