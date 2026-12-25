import CmuxNextWakeups
import CmuxRemoteLayerWire

/// Opening a pane with the tab it is, and answering what became of a tab (PROTOCOL.md, "Tabs that last").
extension RemoteLayerHelperRuntime {
    /// How long a pane waits for its tab's id before it opens without: past any answer of a daemon that works
    /// (milliseconds), short of the person taking the pane for broken.
    static let tabTimeout: Duration = .seconds(5)

    /// Sends `surface.open` once the daemon made the pane's tab, at most ``tabTimeout`` from now.
    func openSurface(_ surface: SurfaceChannel) -> Bool {
        guard ready?.version == 2, !surface.opened else { return true }
        guard surface.identity?.place == .creating else { return sendOpen(surface) }
        let run = generation
        let open: @MainActor () -> Void = { [weak self, weak surface] in
            guard let self, let surface, generation == run, surfaces[surface.id] === surface, !surface.opened else { return }
            _ = sendOpen(surface)
        }
        surface.identity?.whenSettled(open)
        surface.tabWait.schedule(after: Self.tabTimeout) { @MainActor in open() }
        return true
    }

    private func sendOpen(_ surface: SurfaceChannel) -> Bool {
        guard let channel, var open = surface.open else { return false }
        surface.opened = true
        surface.tabWait.cancel()
        if handle?.preview != nil {
            // A build in Preview can be anyone's code at that path until the person chooses it: it is told no tab.
            open.temporary = "preview"
        } else if let owner, let tab = surface.identity?.instance, let link = owner.tabLink(tab) {
            if surface.identity?.isIncognito() != false { open.temporary = "incognito" } else {
                (open.instance, open.link) = (tab, link)
                if let helper = handle?.standing.id { owner.helperTabs.give(tab, to: helper) }
            }
        }
        guard channel.send(.surfaceOpen(open)) else { return false }
        let queued = pending.filter { $0.0 == surface.id }
        pending.removeAll { $0.0 == surface.id }
        for (id, message) in queued { _ = send(id, message) }
        return true
    }

    /// Whether the helper does not know surface `id` yet, for its tab is still being made.
    func waitsForTab(_ id: String) -> Bool {
        ready?.version == 2 && surfaces[id]?.open != nil && surfaces[id]?.opened == false
    }

    /// Answers `tabs.check`. SECURITY: a helper hears only about tabs cmux gave it, and a build in Preview of none.
    func answer(_ check: RemoteLayerMessage.TabsCheck) {
        let run = generation, helper = handle?.preview == nil ? handle?.standing.id : nil
        // task-owner: one read of the daemon, which answers or fails.
        Task { [weak self] in
            let tabs = await self?.owner?.whereabouts(of: check.links, askedBy: helper) ?? [:]
            guard let self, generation == run else { return }
            channel?.send(.tabsStatus(.init(id: check.id, tabs: tabs)))
        }
    }
}

extension RemoteLayerPanes {
    /// Where the tab behind each of `links` is, as `tabs.status` says it. `unknown` unless it is a tab `helper` was
    /// given and the daemon says otherwise: another cmux's link, another helper's tab, a daemon that does not answer.
    func whereabouts(of links: [String], askedBy helper: String?) async -> [String: String] {
        var answer = Dictionary(links.map { ($0, "unknown") }, uniquingKeysWith: { first, _ in first })
        guard let helper else { return answer }
        let asked = Set(links.prefix(RemoteLayerMessage.TabsCheck.limit))
        let known = helperTabs.given(to: helper).compactMap { tab in tabLink(tab).map { (tab: tab, link: $0) } }.filter { asked.contains($0.link) }
        guard !known.isEmpty, let found = await findTabs(known.map(\.tab)) else { return answer }
        for (tab, link) in known {
            if let status = found[tab], ["open", "reopenable", "gone"].contains(status) { answer[link] = status }
        }
        return answer
    }
}

extension RemoteLayerMessage {
    /// About the helper's process, not a pane: sent whether or not the pane is open yet.
    var isForProcess: Bool {
        if case .access = self { return true }
        return false
    }
}
