import CmuxNextDaemon

extension InternalPageTabStore {
    /// Whether the tab of `key` is incognito: by its workspace, else by its window (the tree may not list a new tab
    /// yet). A tab nothing places reads as incognito, so nothing is kept that should not be.
    func isIncognito(_ key: String, _ manager: WindowManager) -> Bool {
        let workspace = storeKeys.lazy.filter { $0.value == key }.compactMap { self.storeTabStores[$0.key]?.workspace(holdingTab: $0.key) }.first
        return workspace.map(manager.isIncognito(workspace:)) ?? windows[key].map { manager.isIncognito(window: $0.state.id) } ?? true
    }
}
