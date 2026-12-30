import CmuxNextPages

extension InternalPageTabStore {
    /// Every provider key that currently holds a live `InternalPageView`.
    var residentViewKeys: [String] { Array(views.keys) }

    /// The live view for provider key `key`, if resident.
    func residentView(forProviderKey key: String) -> InternalPageView? { views[key] }

    /// Resolves an app-only key or daemon tab id to its resident provider key, if any.
    func providerKey(forTabKey key: String) -> String? {
        if views[key] != nil { return key }
        return storeKeys[key].flatMap { views[$0] != nil ? $0 : nil }
    }

    /// Every tab id (store tab id(s), else the app-only key itself) mapped to provider key `key`.
    func tabKeys(forProviderKey key: String) -> [String] {
        let mapped = storeKeys.compactMap { $0.value == key ? $0.key : nil }
        return mapped.isEmpty ? [key] : mapped
    }

    /// True when provider key `key` holds a hidden view whose provider opted into hibernation.
    func canHibernate(providerKey key: String) -> Bool {
        guard let view = views[key], let page = LocalPageTab.page(of: key), let provider = providers[page] else { return false }
        guard !(view.window != nil && !view.isHiddenOrHasHiddenAncestor) else { return false }
        return provider.canHibernateView(for: key)
    }

    /// Releases the hidden view for provider key `key` while keeping its tab strip entry, store
    /// mapping, window association, route, and hover picture intact so the next show rebuilds it.
    @discardableResult
    func hibernateView(forProviderKey key: String, displace: (String) -> Void = { _ in }) -> Bool {
        guard canHibernate(providerKey: key), let view = views[key], let page = LocalPageTab.page(of: key),
              let provider = providers[page] else { return false }
        for tabKey in tabKeys(forProviderKey: key) { displace(tabKey) }
        guard views[key] === view, !(view.window != nil && !view.isHiddenOrHasHiddenAncestor) else { return false }
        views[key] = nil
        view.removeFromSuperviewDetachingSubviews()
        provider.releaseViewForHibernation(key)
        (view.content as? PageWebView)?.close()
        return true
    }
}
