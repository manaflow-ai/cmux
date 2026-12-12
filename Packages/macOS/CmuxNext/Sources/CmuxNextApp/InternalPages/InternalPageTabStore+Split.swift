import AppKit
import CmuxNextDaemon

extension InternalPageTabStore {
    /// One more tab of `page` in a new split right of `pane` (New Simulator Pane), even when the
    /// window shows one already. The split follows the one tool-split rule (`AppServices.toolSplit`),
    /// as Split Browser does: refused without room (`refusal` gets the reason), and from the chat dock
    /// it is a tab in the strip pane. Where the daemon makes a page tab in its own split
    /// (`conversation-tab-split-v1`) the pane and its tab show in this turn, in one commit; an older
    /// daemon makes the tab here, then moves it to the new split. Nil when nothing opened.
    @discardableResult
    func openInSplit(_ page: InternalPageID, beside pane: PaneController, focus: Bool,
                     refusal: (String) -> Void = { _ in }) -> InternalPageView? {
        guard let window = pane.view.window?.delegate as? WindowController ?? pane.services.windows.active else { return nil }
        let services = pane.services
        switch services.toolSplit(from: pane.pane, edge: .right, byPerson: focus) {
        case .split:
            break
        case .refused(let reason):
            refusal(reason)
            return nil
        case .tab(let strip):
            return openStoreTab(page, in: strip, window: window, focus: focus)
        case .besideDock:
            return openNew(page, in: window, focus: focus) // the dock's own column rule (`openStoreTab`)
        }
        let daemon = pane.daemon
        if [DaemonCapability.conversationTabSplit, .splitClientKeys].allSatisfy({ daemon.supports($0.rawValue) }) {
            return openStoreTab(page, in: pane.pane, of: daemon, services: services, controller: pane, window: window,
                                focus: focus, inNewSplit: true)
        }
        let store = daemon.store
        return openStoreTab(page, in: pane, window: window, focus: false, created: { surface in
            guard let tab = store.tab(surface: surface), case let (model, home)? = services.locateTab(model: tab) else { return }
            TabMoves.toNewSplit(model, pane: home, edge: .right, services: services, keepFocus: !focus)
        })
    }
}
