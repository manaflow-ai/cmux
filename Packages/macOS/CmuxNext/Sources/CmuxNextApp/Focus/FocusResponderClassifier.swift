import AppKit
import CmuxNextBrowser
import CmuxNextFocus

/// Maps an AppKit first responder of a cmux window to what the focus state
/// machine understands (`FocusEvent.Responder`). The field editor of a text
/// field is a subview of that field while editing, so it classifies with it.
enum FocusResponderClassifier {
    static func classify(_ responder: NSResponder?, in controller: WindowController) -> FocusEvent.Responder {
        guard let view = responder as? NSView else { return .windowOrNone }
        if view.isDescendant(of: controller.sidebar.container) {
            return isText(view) ? .sidebarField : .sidebar
        }
        if let content = controller.content {
            for pane in content.panes.values where view.isDescendant(of: pane.view) {
                // In tree a docked DevTools' view is in the pane's own view tree: its first responder is the tools'.
                if case .browser(let entry)? = pane.currentContent, let devTools = entry.tab as? any BrowserDevToolsHosting,
                   devTools.devToolsContains(view: view) {
                    return .devTools(pane: pane.paneKey)
                }
                if case .browser(let entry)? = pane.currentContent, let region = entry.chrome?.region(of: view) {
                    switch region {
                    case .addressBar: return .addressBar(pane: pane.paneKey)
                    case .findBar: return .findBar(pane: pane.paneKey)
                    case .page: return .content(pane: pane.paneKey)
                    case .chrome: return isText(view) ? .textField : .content(pane: pane.paneKey)
                    }
                }
                // The New Tab page's omnibar row (NewTabOmnibarRow) or Markdown omnibar (MarkdownOmnibarBar):
                // its field is a text input over the page, so typing there stays there.
                if case .agent(let page)? = pane.currentContent, isText(view), let bar = page.topBar.view, view.isDescendant(of: bar) { return .textField }
                if case .page(let page)? = pane.currentContent, isText(view), let bar = page.topBar, view.isDescendant(of: bar) { return .textField }
                // The terminal's find bar field: a text input over the terminal.
                if case .terminal(let entry)? = pane.currentContent, isText(view), view.isDescendant(of: entry.session.view) {
                    return .textField
                }
                return isText(view) && pane.view.rowField.shownOwnRow.map(view.isDescendant(of:)) == true ? .textField : .content(pane: pane.paneKey) // the pane's own address field (compact layout): a text input over the pane
            }
        }
        return isText(view) ? .textField : .windowOrNone
    }

    static func isText(_ view: NSView) -> Bool { view is NSText || view is NSTextField }
}
