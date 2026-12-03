import CmuxDomain
import CmuxMobileLive
import CmuxMobileModel
import Foundation
import Observation

/// `WorkspaceTabs` over the old store's tabs of one workspace (`AppStore.workspaces[…].tabs`,
/// from the Mac's tree) and the old per-Mac backend for changes (`MultiMacWorkspaceBackend`).
///
/// It carries the data rules of the old tab screen's source (`WorkspaceTabsSource` and its
/// `+StickySelection` and `+Reconnect` parts): a tab on screen stays on screen through a relink,
/// the last known tabs stay while the link is down, and a change shows here before the Mac
/// answers and is put back if the Mac refuses. A tab's id is the old layer's tab id, unchanged.
///
/// This file follows the store; the changes are in `LiveWorkspaceTabs+Changes.swift`.
@MainActor
@Observable
final class LiveWorkspaceTabs: WorkspaceTabs {
    private(set) var tabs: [WorkspaceTab] = []
    private(set) var selectedTabID: WorkspaceTab.ID?
    private(set) var capabilities: WorkspaceTabCapabilities = .none

    /// The workspace, by the new app's id (`<Mac id>/<old workspace id>`).
    @ObservationIgnored let workspaceID: Workspace.ID
    @ObservationIgnored let macID: String
    @ObservationIgnored let macName: String
    /// The workspace's id in the old store.
    @ObservationIgnored private let oldWorkspaceID: String
    @ObservationIgnored let store: AppStore
    @ObservationIgnored let backend: MultiMacWorkspaceBackend?
    /// Tells the repository which tab was opened last, so a later visit opens on it.
    @ObservationIgnored private let remember: @MainActor (WorkspaceTab.ID) -> Void

    /// A Mac may leave a known tab out of its list for this long after a relink, and the tab on
    /// screen out at any time, before the tab counts as closed (the old source's two graces).
    static let grace: Duration = .seconds(10)

    @ObservationIgnored private var tracking: Tracking?
    @ObservationIgnored private let clock = ContinuousClock()
    /// The tab the person opened last here.
    @ObservationIgnored var chosen: WorkspaceTab.ID?
    /// The old tabs on screen now, the held ones too.
    @ObservationIgnored private(set) var shown: [OldWorkspaceTab] = []
    /// When each known tab the Mac's list leaves out went missing.
    @ObservationIgnored private var missingSince: [String: ContinuousClock.Instant] = [:]
    /// When the link came back, or the workspace was listed again.
    @ObservationIgnored private var relinkedAt: ContinuousClock.Instant?
    @ObservationIgnored private var wasAway = false
    @ObservationIgnored private var wake: Task<Void, Never>?
    /// Tabs this screen closed: never held, and left out while the Mac still lists them.
    @ObservationIgnored var closedHere: Set<String> = []
    /// What the tabs' terminals ran when last asked, for a few seconds (see `runningPrograms`).
    @ObservationIgnored var programs: [String: (names: [String], at: ContinuousClock.Instant)] = [:]

    init(workspace: Workspace, store: AppStore, backend: MultiMacWorkspaceBackend?, chosen: WorkspaceTab.ID?,
         remember: @escaping @MainActor (WorkspaceTab.ID) -> Void) {
        workspaceID = workspace.id
        macID = workspace.macID
        macName = workspace.macName.isEmpty ? "your Mac" : workspace.macName
        oldWorkspaceID = String(workspace.id.dropFirst(workspace.macID.count + 1))
        self.store = store
        self.backend = backend
        self.chosen = chosen
        self.remember = remember
        tracking = Tracking { [weak self] in self?.refresh() }
    }

    /// The workspace as the old store holds it now.
    var old: OldWorkspace? {
        store.workspaces.first { $0.id == oldWorkspaceID && $0.macID == macID }
    }

    /// The workspace's Mac has a link up (or the app tracks no links, as with the review demo).
    private var isLinked: Bool {
        store.macConnection[macID].map { $0 == .connected } ?? true
    }

    // MARK: Following the store

    /// Reads the store's tabs into `tabs`, holding what a relink leaves out. Called on every
    /// change of the store and, by the changes, right after their own edit of it.
    func refresh() {
        let published = old
        let linked = isLinked
        refreshCapabilities(linked: linked, listed: published != nil)
        guard let published, linked || shown.isEmpty else {
            // The link is down or the Mac's list is being replaced: the last known tabs stay.
            wasAway = true
            return
        }
        let now = clock.now
        if wasAway {
            wasAway = false
            relinkedAt = now
        }
        var listed = published.tabs.filter { !closedHere.contains($0.id) }
        let listedIDs = Set(published.tabs.map(\.id))
        closedHere.formIntersection(listedIDs)
        var nextWake: ContinuousClock.Instant?
        var stillMissing: [String: ContinuousClock.Instant] = [:]
        for (index, tab) in shown.enumerated() where !listedIDs.contains(tab.id) && !closedHere.contains(tab.id) {
            let since = missingSince[tab.id] ?? now
            // After a relink the Mac may list a workspace with tabs missing for a few seconds;
            // the tab on screen is held at any time, so a lagging list never swaps it for another.
            var deadline: ContinuousClock.Instant?
            if let relinkedAt { deadline = relinkedAt + Self.grace }
            if tab.id == selectedTabID { deadline = max(deadline ?? since, since + Self.grace) }
            guard let deadline, now < deadline else { continue }
            stillMissing[tab.id] = since
            listed.insert(tab, at: min(index, listed.count))
            nextWake = min(nextWake ?? deadline, deadline)
        }
        missingSince = stillMissing
        if let relinkedAt, now >= relinkedAt + Self.grace { self.relinkedAt = nil }
        scheduleWake(at: nextWake)

        // A selected tab that is gone hands the selection to its neighbour, as a closed tab's.
        let selectedIndex = shown.firstIndex { $0.id == selectedTabID }
        shown = listed
        let mapped = listed.map(WorkspaceMapping.tab)
        if mapped != tabs { tabs = mapped }
        var selection = chosen.flatMap { id in listed.contains { $0.id == id } ? id : nil }
        if selection == nil, let selectedIndex, !listed.isEmpty, chosen != nil {
            selection = listed[min(selectedIndex, listed.count - 1)].id
            chosen = selection
        }
        // Nothing opened here yet: the Mac's own choice.
        if selection == nil { selection = published.activeTabID.flatMap { id in listed.contains { $0.id == id } ? id : nil } }
        if selection == nil { selection = listed.first?.id }
        if selection != selectedTabID { selectedTabID = selection }
    }

    private func scheduleWake(at deadline: ContinuousClock.Instant?) {
        wake?.cancel()
        wake = nil
        guard let deadline else { return }
        wake = Task { [weak self, clock] in
            do { try await clock.sleep(until: deadline) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.wake = nil
            self.refresh()
        }
    }

    private func refreshCapabilities(linked: Bool, listed: Bool) {
        var next = WorkspaceTabCapabilities.none
        if linked, listed, let backend {
            var creatable: [WorkspaceTab.Kind] = []
            for kind in backend.tabKinds(on: macID).map(Self.kind) where !creatable.contains(kind) { creatable.append(kind) }
            var unavailable: [WorkspaceTabCapabilities.Unavailable] = []
            for (kind, reason) in backend.unavailableTabKinds(on: macID) {
                let kind = Self.kind(kind)
                // The old layer's reason is written for the person.
                if !creatable.contains(kind), !unavailable.contains(where: { $0.kind == kind }) {
                    unavailable.append(WorkspaceTabCapabilities.Unavailable(kind: kind, reason: reason))
                }
            }
            next = WorkspaceTabCapabilities(creatable: creatable, unavailable: unavailable, canEdit: backend.canEditTabs(on: macID))
        }
        if next != capabilities { capabilities = next }
    }

    static func kind(_ old: NewTabKind) -> WorkspaceTab.Kind {
        switch old {
        case .terminal: .terminal
        case .agent: .agentChat
        case .browser: .browser
        }
    }

    // MARK: Selection

    func select(_ id: WorkspaceTab.ID) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        chosen = id
        remember(id)
        if selectedTabID != id { selectedTabID = id }
    }

    /// The selection after a change of this screen's own: the chosen tab, else the neighbour of
    /// where the chosen one was.
    func choose(_ id: WorkspaceTab.ID?) {
        chosen = id
        if let id { remember(id) }
    }
}
