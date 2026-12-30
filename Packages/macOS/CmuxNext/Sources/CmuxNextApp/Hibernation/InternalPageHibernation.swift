import AppKit
import CmuxNextCompat
import CmuxNextHibernation
import CmuxNextSettings
import CmuxNextWakeups
import os

/// Reaps hidden idle internal page tabs (`InternalPageTabStore`) on an event-driven clock and
/// memory-pressure signal, releasing their `WKWebView`/`CEF` renderers while keeping their tab
/// identity, route, and hover picture intact for seamless rebuild on next show.
@MainActor
final class InternalPageHibernation: HiddenInternalPagesHost {
    private weak var store: InternalPageTabStore?
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.hibernation")
    private let deadline: any WorkspaceHibernationDeadline

    var now: () -> ContinuousClock.Instant = { .now }
    var isRendering: (String) -> Bool = { _ in false }
    var isPinned: (String) -> Bool = { _ in false }
    var includesPinnedTabs: () -> Bool = { false }
    var displace: (String) -> Void = { _ in }

    lazy var pages: HiddenInternalPages<InternalPageHibernation> = HiddenInternalPages(
        host: self,
        deadline: deadline,
        warmCapacity: 3
    )

    init(store: InternalPageTabStore, deadline: any WorkspaceHibernationDeadline = DemandTimer(owner: "internal-page-hibernation")) {
        self.store = store
        self.deadline = deadline
        store.hibernation = self
    }

    convenience init(services: AppServices) {
        self.init(store: services.pages)
        isPinned = { [weak services] key in services?.locateTabOnAnyMachine(key)?.0.pinned ?? false }
        includesPinnedTabs = { [weak services] in services?.cache.hibernation?.setting.includesPinnedTabs ?? false }
        displace = { [weak services] key in services?.cache.presenter(of: key)?.surfaceWasDisplaced(key) }
        let cache = services.cache
        isRendering = { [weak cache] key in cache?.isRendering(key) ?? true }
        cache.presentationChanges.subscribe("internal-page-hibernation") { [weak self, weak cache] in
            guard let self, let cache else { return }
            self.sync(changedTabKeys: cache.presentationChanges.changedKeys)
        }
    }

    var hasDeadline: Bool { pages.hasDeadline }
    var releasedCount: Int { pages.releasedCount }

    func update(pressure: MemoryPressureLevel, includesPinnedTabs: Bool? = nil) {
        pages.update(pressure: pressure, includesPinnedTabs: includesPinnedTabs ?? self.includesPinnedTabs())
    }

    func stop() {
        pages.stop()
    }

    func sync(changedTabKeys: Set<String>? = nil) {
        guard let store else { return }
        guard let changedTabKeys else {
            pages.sync(nil)
            return
        }
        var providerKeys: Set<String> = []
        for tabKey in changedTabKeys {
            if let providerKey = store.providerKey(forTabKey: tabKey) {
                providerKeys.insert(providerKey)
            }
        }
        if !providerKeys.isEmpty { pages.sync(providerKeys) }
    }

    func releaseForWorkspace(_ tabKeys: [String]) {
        guard let store else { return }
        let providerKeys = tabKeys.compactMap { store.providerKey(forTabKey: $0) }
        if !providerKeys.isEmpty { pages.releaseForWorkspace(providerKeys) }
    }

    func releaseForWorkspace(_ tabKey: String) {
        releaseForWorkspace([tabKey])
    }

    /// Reaps idle/pressured internal pages, hidden top pages, and kept closed Settings pages on pressure change.
    static func pressureDidChange(_ level: MemoryPressureLevel, services: AppServices) {
        services.pages.hibernation?.update(pressure: level)
        services.windows.controllers.forEach { $0.topPages.pressureDidChange(level) }
        if level != .normal { (services.pages.provider(.settings) as? SettingsWindowService)?.kept.dropKept() }
    }

    // MARK: HiddenInternalPagesHost

    func hiddenInternalPageKeys() -> [String] {
        store?.residentViewKeys ?? []
    }

    func internalPageIsVisible(_ key: String) -> Bool {
        guard let store else { return false }
        if let view = store.residentView(forProviderKey: key), view.window != nil, !view.isHiddenOrHasHiddenAncestor {
            return true
        }
        return store.tabKeys(forProviderKey: key).contains { isRendering($0) }
    }

    func internalPageMayHibernate(_ key: String) -> Bool {
        store?.canHibernate(providerKey: key) ?? false
    }

    func internalPagePinned(_ key: String) -> Bool {
        guard let store else { return false }
        return store.tabKeys(forProviderKey: key).contains { isPinned($0) }
    }

    func internalPageClock() -> ContinuousClock.Instant { now() }

    func releaseInternalPage(_ key: String, cause: String) {
        guard let store else { return }
        if store.hibernateView(forProviderKey: key, displace: displace) {
            logger.notice("hibernated internal page \(key, privacy: .public) cause=\(cause, privacy: .public); it is built again when shown")
        }
    }
}
