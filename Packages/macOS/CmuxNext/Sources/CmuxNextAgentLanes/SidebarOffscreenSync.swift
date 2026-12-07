import CmuxNextAgentActivity
import CmuxNextCompat
public import CmuxNextDaemon
import CmuxNextDesign
public import CmuxNextSidebar

/// Holds push-up delta subscriptions so off-screen sidebar rows (disarmed from Swift `@Observable`
/// tracking by `SidebarRowFeed.setViewport`) still propagate daemon mutations (renames, cwd, status,
/// unread) and agent-lane changes (Needs You, failed, Group-by-Status) in O(changed) with zero
/// per-row observation tasks.
@MainActor
public final class SidebarOffscreenSync {
    private var daemonTokens: [ObjectIdentifier: DaemonBusToken] = [:]
    private var laneToken: AgentLaneStore.SessionListenerToken?
    private var marksTask: Task<Void, Never>?
    private weak var feed: SidebarRowFeed?
    private var storesProvider: (@MainActor () -> [DaemonStore])?

    public init() {}

    public func start(feed: SidebarRowFeed, stores: @escaping @MainActor () -> [DaemonStore]) {
        stop()
        self.feed = feed
        self.storesProvider = stores
        syncDaemons()
        laneToken = AgentLaneStore.shared.onSessionChanged { [weak self] sessions in
            self?.handleSessionsChanged(sessions)
        }
        var previousRead = AgentPriorityMarks.shared.state.read
        var previousArchived = AgentPriorityMarks.shared.state.archived
        var previousSnoozed = AgentPriorityMarks.shared.state.snoozed
        marksTask = Task { [weak self] in
            for await state in ObservationStream({ AgentPriorityMarks.shared.state }) {
                guard let self else { return }
                var changed = Set<String>()
                for (k, v) in state.read where previousRead[k] != v { changed.insert(k) }
                for k in previousRead.keys where state.read[k] == nil { changed.insert(k) }
                for k in state.archived.symmetricDifference(previousArchived) { changed.insert(k) }
                for (k, v) in state.snoozed where previousSnoozed[k] != v { changed.insert(k) }
                for k in previousSnoozed.keys where state.snoozed[k] == nil { changed.insert(k) }
                previousRead = state.read
                previousArchived = state.archived
                previousSnoozed = state.snoozed
                if !changed.isEmpty { self.handleSessionsChanged(changed) }
            }
        }
    }

    public func syncDaemons() {
        guard let stores = storesProvider?() else { return }
        let liveIDs = Set(stores.map { ObjectIdentifier($0) })
        for (id, token) in daemonTokens where !liveIDs.contains(id) {
            token.cancel()
            daemonTokens.removeValue(forKey: id)
        }
        for store in stores {
            let key = ObjectIdentifier(store)
            guard daemonTokens[key] == nil else { continue }
            daemonTokens[key] = store.bus.onDeltas { [weak self, weak store] batch in
                guard let self, let store, let feed = self.feed else { return }
                if batch.fullReset {
                    let all = store.indexedWorkspaceIDs.map(WorkspaceID.init)
                    if !all.isEmpty { feed.markOffscreenChanged(all) }
                    return
                }
                var touched = Set<WorkspaceID>()
                for wsID in batch.workspacesChanged { touched.insert(WorkspaceID(wsID)) }
                for wsID in batch.workspacesAdded { touched.insert(WorkspaceID(wsID)) }
                for paneID in batch.panesChanged {
                    if let wsID = store.workspaceID(containingPane: paneID) { touched.insert(WorkspaceID(wsID)) }
                }
                for tabID in batch.tabsChanged {
                    if let wsID = store.workspaceID(containingTab: tabID) { touched.insert(WorkspaceID(wsID)) }
                }
                if !touched.isEmpty { feed.markOffscreenChanged(touched) }
            }
        }
    }

    private func handleSessionsChanged(_ sessions: Set<String>) {
        guard let stores = storesProvider?(), let feed else { return }
        var touched = Set<WorkspaceID>()
        for store in stores {
            for session in sessions {
                for wsID in store.workspaceIDs(forAgentSession: session) {
                    touched.insert(WorkspaceID(wsID))
                }
            }
        }
        if !touched.isEmpty { feed.markOffscreenChanged(touched) }
    }

    public func stop() {
        for token in daemonTokens.values { token.cancel() }
        daemonTokens.removeAll()
        laneToken?.cancel()
        laneToken = nil
        marksTask?.cancel()
        marksTask = nil
        feed = nil
        storesProvider = nil
    }
}
