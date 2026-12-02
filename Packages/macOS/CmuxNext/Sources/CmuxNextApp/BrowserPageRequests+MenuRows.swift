import CmuxNextActions
import CmuxNextBrowser

extension BrowserPageRequests {
    /// A row of the DevTools divider or of the Back and Forward menus: the palette's action on this tab
    /// (Developer Tools, Go Back or Forward to…), so the row and the palette run one handler. The row
    /// stands in for its page as a right-click on the page does (`implied`). Where the action does not
    /// run (the active window's focus is elsewhere, the tab is not adopted yet, the feature is off),
    /// the row acts on its page itself, as it did before. False for any other intent.
    func runMenuRow(_ intent: BrowserTabIntent, of page: any BrowserTab) -> Bool {
        let id: ActionID, implied: ActionContext, arguments: [String: ActionValue], direct: () -> Void
        switch intent {
        case .devTools(let command):
            id = ActionID(rawValue: command.actionID); implied = [.browserFocused, .webViewFocused]; arguments = [:]
            direct = {
                if let placement = command.placement { (page as? any BrowserDevToolsHosting)?.performDevTools(placement) }
                // The Reload menu's Empty Cache and Hard Reload where the action does not run: at least the hard reload.
                if command == .emptyCacheAndHardReload { (page as? any BrowserCacheBypassingReload)?.reloadBypassingCache() }
            }
        case .goToHistoryEntry(let offset):
            id = "browser.goToHistoryEntry"; implied = .browserFocused; arguments = ["entry": .string(String(offset))]
            direct = { (page as? any BrowserBackForwardListing)?.goToEntry(offset: offset) }
        case .showHistory:
            // The Back or Forward menu's Show full history. A page the palette cannot name has no history page to show.
            id = "browserShowHistory"; implied = .browserFocused; arguments = [:]
            direct = {}
        default:
            return false
        }
        if let services, let key = services.cache.key(of: page) {
            var invocation = ActionInvocation(target: ActionTargetRef(kind: .tab, id: key), arguments: arguments)
            invocation.keyContext = services.registry.context.union(implied)
            if services.registry.perform(id, invocation: invocation) { return true }
        }
        direct()
        return true
    }
}
