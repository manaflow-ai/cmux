package import CmuxNextActions

package extension BrowserTabIntent {
    /// A row of the DevTools divider or of the Back and Forward menus: the palette's action on this tab
    /// (Developer Tools, Go Back or Forward to…), so the row and the palette run one handler. The row
    /// stands in for its page as a right-click on the page does (`implied`). Where the action does not
    /// run (the active window's focus is elsewhere, the tab is not adopted yet, the feature is off),
    /// the row acts on its page itself, as it did before. False for any other intent.
    func runMenuRow(on page: any BrowserTab, registry: ActionRegistry?, tab key: String?) -> Bool {
        let id: ActionID, implied: ActionContext, arguments: [String: ActionValue], direct: () -> Void
        switch self {
        case .devTools(let command):
            id = ActionID(rawValue: command.actionID)
            implied = [.browserFocused, .webViewFocused]
            arguments = [:]
            direct = { if let placement = command.placement { (page as? any BrowserDevToolsHosting)?.performDevTools(placement) } }
        case .goToHistoryEntry(let offset):
            id = "browser.goToHistoryEntry"
            implied = .browserFocused
            arguments = ["entry": .string(String(offset))]
            direct = { (page as? any BrowserBackForwardListing)?.goToEntry(offset: offset) }
        default:
            return false
        }
        if let registry, let key {
            var invocation = ActionInvocation(target: ActionTargetRef(kind: .tab, id: key), arguments: arguments)
            invocation.keyContext = registry.context.union(implied)
            if registry.perform(id, invocation: invocation) { return true }
        }
        direct()
        return true
    }
}
