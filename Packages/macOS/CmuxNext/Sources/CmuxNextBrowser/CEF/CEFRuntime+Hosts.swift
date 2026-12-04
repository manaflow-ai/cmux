import Foundation

extension CEFRuntime {
    func host(for key: CEFPaneKey, lifecycleTrace: BrowserLifecycleTrace = .shared, contextMenus: BrowserContextMenuBuilder = .shared) -> CEFPaneHost {
        if let host = hosts[key] ?? spareWindowServing(key)?.take(for: key, runtime: self) { return host }
        usedProfiles.insert(key.profile)
        let host = CEFPaneHost(key: key, runtime: self, lifecycleTrace: lifecycleTrace, contextMenus: contextMenus)
        hosts[key] = host
        // Its page's store directory, made off the main thread before the page's browser (made after a frame) needs it.
        if !key.offTheRecord { contextDirectories.prepare(contextKey(for: key)) }
        return host
    }

    /// The spare window of `key`'s store, if it has one: the web tabs' or the cmux pages'.
    func spareWindowServing(_ key: CEFPaneKey) -> CEFSpareWindow? {
        if spareWindow.serves(key) { return spareWindow }
        return pageSpareWindow.flatMap { $0.serves(key) ? $0 : nil }
    }

    /// The spare window whose untaken window `host` is, if any.
    func spareWindowHolding(_ host: CEFPaneHost) -> CEFSpareWindow? {
        if spareWindow.isSpare(host) { return spareWindow }
        return pageSpareWindow.flatMap { $0.isSpare(host) ? $0 : nil }
    }
}
