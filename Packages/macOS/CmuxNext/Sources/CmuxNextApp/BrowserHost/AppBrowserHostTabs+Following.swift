import CmuxNextBrowserHost
import CmuxNextCompat
import CmuxNextDaemon

/// The provider's tabs while a host is linked: one observation per listed tab (its record, its live page, the
/// page installs of that tab, its extension access), one ``ObservedItems`` per workspace. Before, one tracking read
/// every local browser tab's page state, record, access and the store-wide page-install revision, so any page's
/// load progress, title or URL (many a second while pages load) re-read and compared every tab of the session
/// (2,957 in one person's session of 1,451 workspaces), also with no host linked.
final class AppBrowserHostTabFollowing {
    /// Where each change goes (the provider's `applyTabs`).
    let report: @MainActor (ProviderTabDelta) -> Void
    /// Each workspace's tab observations, by workspace id.
    var workspaces: [String: ObservedItems<TabModel, ProviderListedTab>] = [:]

    init(report: @escaping @MainActor (ProviderTabDelta) -> Void) {
        self.report = report
    }

    func cancelAll() {
        for observed in workspaces.values { observed.cancelAll() }
        workspaces = [:]
    }
}

extension AppBrowserHostTabs {
    /// Starts each listed tab's observation and returns every listed tab now, in list order.
    func followTabs(_ changed: @escaping @MainActor (ProviderTabDelta) -> Void) -> [ProviderListedTab] {
        stopFollowingTabs()
        let following = AppBrowserHostTabFollowing(report: changed)
        self.following = following
        return (listed?.observedItems ?? []).flatMap { follow($0, in: following) }
    }

    /// The link dropped: no tab is observed for the provider any more.
    func stopFollowingTabs() {
        following?.cancelAll()
        following = nil
    }

    /// A change of the list (``ObservedItemsFeed/Update``): one workspace's tabs (one item), or every workspace's
    /// after a change of the workspaces. Only the workspaces whose tabs differ from the ones kept are read: the table
    /// by id is updated for them, and while followed their new tabs are read and observed, and the provider hears
    /// the tabs that came and left. A new tab in one workspace reads that workspace's tabs, whatever the session holds.
    func listChanged(_ update: ObservedItemsFeed<WorkspaceModel, WorkspaceTabs>.Update) {
        var changed: [(old: WorkspaceTabs?, new: WorkspaceTabs?)] = []
        switch update {
        case .item(let change):
            if listedByWorkspace[change.new.workspace] != change.new { changed.append((listedByWorkspace[change.new.workspace], change.new)) }
        case .items(let all):
            var seen = Set<String>()
            for entry in all {
                seen.insert(entry.workspace)
                if listedByWorkspace[entry.workspace] != entry { changed.append((listedByWorkspace[entry.workspace], entry)) }
            }
            for (workspace, old) in listedByWorkspace where !seen.contains(workspace) { changed.append((old, nil)) }
        }
        guard !changed.isEmpty else { return }
        // The table by id: a tab that left its workspace goes unless another workspace holds it now. That is a
        // workspace of this change (set below), or one whose own change comes after this one: a tab moved to another
        // workspace is two changes, one per workspace, in either order. The store's index names the tab's new place
        // now, and that workspace's change reports it there. So a moved tab is never told gone (the host would end
        // its relay and its lease), as the one pass over the whole list never told it.
        for (old, new) in changed {
            if let new { listedByWorkspace[new.workspace] = new } else if let old { listedByWorkspace[old.workspace] = nil }
            guard let old else { continue }
            let stays = Set((new?.tabs ?? []).map { ObjectIdentifier($0) })
            for tab in old.tabs where announced[tab.id]?.model === tab && announced[tab.id]?.workspace == old.workspace {
                let moved = stays.contains(ObjectIdentifier(tab)) ? nil : announceable(tab.id)
                announced[tab.id] = moved.flatMap { $0.workspace == old.workspace ? nil : $0 }
            }
        }
        for case let (_, new?) in changed {
            for tab in new.tabs { announced[tab.id] = (tab, new.workspace) }
        }
        guard let following else { return }
        var delta = ProviderTabDelta(changed: [])
        for (old, new) in changed {
            let before = Set((old?.tabs ?? []).map { ObjectIdentifier($0) })
            if let new {
                let items = follow(new, in: following)
                guard items.count == new.tabs.count else {
                    // A tab with no item (the services are gone): nothing to tell.
                    continue
                }
                for (tab, item) in zip(new.tabs, items) where !before.contains(ObjectIdentifier(tab)) { delta.changed.append(item) }
            } else if let old {
                following.workspaces.removeValue(forKey: old.workspace)?.cancelAll()
            }
            for tab in old?.tabs ?? [] where announced[tab.id] == nil { delta.gone.append(tab.id) }
        }
        guard !delta.changed.isEmpty || !delta.gone.isEmpty else { return }
        following.report(delta)
    }

    /// The items of one workspace's tabs, each observed on its own: only tabs new to the workspace are read.
    private func follow(_ entry: WorkspaceTabs, in following: AppBrowserHostTabFollowing) -> [ProviderListedTab] {
        let observed = following.workspaces[entry.workspace] ?? {
            let observed = ObservedItems<TabModel, ProviderListedTab>(
                item: { [weak self] model in self?.listedTab(model) },
                // Every wake goes to the provider, which compares with what the host knows: a pushed refresh
                // (`refreshTabs(_:)`) moves what the host knows, not the item kept here.
                same: { _, _ in false },
                changedItem: { [weak self, weak following] change in
                    guard let following, self?.following === following else { return }
                    following.report(ProviderTabDelta(changed: [change.new]))
                })
            following.workspaces[entry.workspace] = observed
            return observed
        }()
        return observed.items(for: entry.tabs, id: { $0.id })
    }

    /// One listed tab as the provider announces it, with its extension access when it is a CEF tab. Reads that tab
    /// only: its record, its live page, the installs of a page in it (never the store-wide revision).
    private func listedTab(_ model: TabModel) -> ProviderListedTab? {
        guard let services, let entry = announced[model.id], entry.model === model else { return nil }
        _ = services.cache.pageInstalls.generation(of: model.id)
        let tab = Self.providerTab(entry, services)
        return ProviderListedTab(tab: tab, access: tab.engine == .cef ? access(model.id, model: model) : nil)
    }
}
