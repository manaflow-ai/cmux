import CmuxNotifications
import CmuxSidebar
import CmuxSwiftRender
import Combine
import Foundation
import Observation

/// Owns semantic input observation. It never observes terminal frames, viewport
/// text, the workspace's broad objectWillChange, or a periodic timer.
@MainActor
@Observable
final class CustomSidebarDataContextStore {
    private(set) var dataContext: [String: SwiftValue]

    private let tabManager: TabManager
    private let sidebarUnread: SidebarUnreadModel
    // Clock is held fixed in published state. A clock-using renderer supplies
    // its own instant, without rebuilding workspace snapshots.
    private let clockReferenceDate: Date
    private let coalescingNanoseconds: UInt64
    @ObservationIgnored private var managerSubscriptions: Set<AnyCancellable> = []
    @ObservationIgnored private var workspaceSubscriptions: Set<AnyCancellable> = []
    @ObservationIgnored private var unreadObservation: SidebarUnreadObservation?
    @ObservationIgnored private var surfaceUnreadObservations: [SidebarUnreadObservation] = []
    @ObservationIgnored private var workspaceTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var workspaceIdentities: Set<ObjectIdentifier> = []
    @ObservationIgnored private var pendingRefresh: Task<Void, Never>?
    @ObservationIgnored private var refreshRequestedWhilePending = false
    @ObservationIgnored private var agentChangesTask: Task<Void, Never>?
    @ObservationIgnored private var agentServiceIdentity: ObjectIdentifier?

    init(
        tabManager: TabManager,
        sidebarUnread: SidebarUnreadModel,
        coalescingNanoseconds: UInt64 = 40_000_000
    ) {
        self.tabManager = tabManager
        self.sidebarUnread = sidebarUnread
        self.coalescingNanoseconds = coalescingNanoseconds
        let now = Date()
        clockReferenceDate = now
        dataContext = Self.buildContext(
            tabManager: tabManager, sidebarUnread: sidebarUnread, now: now
        )
        observeManager()
        rebindWorkspacesIfNeeded()
        rebindAgentServiceIfNeeded()
        unreadObservation = sidebarUnread.observeChanges(owner: self) { owner, _ in
            owner.scheduleRefresh()
        }
    }

    deinit {
        pendingRefresh?.cancel()
        agentChangesTask?.cancel()
        for task in workspaceTasks { task.cancel() }
        // AnyCancellable and SidebarUnreadObservation cancel on destruction.
    }

    private func observeManager() {
        // These bridges publish in willSet. The scheduled refresh reads their
        // committed values; rebuilding synchronously here would be one event late.
        tabManager.tabsPublisher
            .map { $0.map { ObjectIdentifier($0) } }
            .removeDuplicates()
            .sink { [weak self] _ in self?.scheduleRefresh() }
            .store(in: &managerSubscriptions)
        tabManager.selectedTabIdPublisher.removeDuplicates()
            .sink { [weak self] _ in self?.scheduleRefresh() }
            .store(in: &managerSubscriptions)
        tabManager.workspaceGroupsPublisher
            .sink { [weak self] _ in self?.scheduleRefresh() }
            .store(in: &managerSubscriptions)

        NotificationCenter.default.publisher(for: .customSidebarAgentServiceDidChange)
            .sink { [weak self] _ in self?.scheduleRefresh() }
            .store(in: &managerSubscriptions)

        for name in [
            Notification.Name.workspacePaneGeometryDidChange,
            .customSidebarWorkspaceDataDidChange
        ] {
            NotificationCenter.default.publisher(for: name)
                .sink { [weak self] notification in
                    guard let self,
                          let workspace = notification.object as? Workspace,
                          self.workspaceIdentities.contains(ObjectIdentifier(workspace))
                    else { return }
                    if name == .workspacePaneGeometryDidChange,
                       notification.userInfo?[GhosttyNotificationKey.topologyChanged] as? Bool != true {
                        return
                    }
                    self.scheduleRefresh()
                }
                .store(in: &managerSubscriptions)
        }
    }

    private func rebindWorkspacesIfNeeded() {
        let identities = Set(tabManager.tabs.map { ObjectIdentifier($0) })
        guard identities != workspaceIdentities else { return }
        workspaceIdentities = identities
        workspaceSubscriptions.removeAll()
        for token in surfaceUnreadObservations { token.cancel() }
        surfaceUnreadObservations.removeAll()
        for task in workspaceTasks { task.cancel() }
        workspaceTasks.removeAll()

        for workspace in tabManager.tabs {
            let changes: [AnyPublisher<Void, Never>] = [
                workspace.sidebarImmediateObservationPublisher,
                workspace.sidebarObservationPublisher,
                workspace.$groupId.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
                workspace.$panelTitles.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
                workspace.$panelCustomTitles.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
                workspace.$pinnedPanelIds.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
                workspace.$surfaceListeningPorts.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
                workspace.paneLayoutVersionPublisher.removeDuplicates().map { _ in () }.eraseToAnyPublisher()
            ]
            Publishers.MergeMany(changes)
                .sink { [weak self] _ in self?.scheduleRefresh() }
                .store(in: &workspaceSubscriptions)

            // Owner-only surface unread changes may not change the global
            // snapshot or unread total, but they change tabs[i].unread.
            surfaceUnreadObservations.append(
                sidebarUnread.observeSurfaceChanges(
                    forOwnerId: workspace.id, owner: self
                ) { owner, _ in owner.scheduleRefresh() }
            )

            observeWorkspaceChanges(workspace.cloudBindingState.changes())
            observeWorkspaceChanges(workspace.sidebarProcessTitleObservation.changes())
            observeWorkspaceChanges(workspace.sidebarAgentRuntimeObservation.changes())
        }
    }

    private func observeWorkspaceChanges<Event: Sendable>(_ changes: AsyncStream<Event>) {
        workspaceTasks.append(Task { @MainActor [weak self] in
            for await _ in changes {
                guard !Task.isCancelled else { return }
                self?.scheduleRefresh()
            }
        })
    }

    private func rebindAgentServiceIfNeeded() {
        let service = TerminalController.shared.agentChatTranscriptService
        let identity = service.map { ObjectIdentifier($0) }
        guard identity != agentServiceIdentity else { return }
        agentServiceIdentity = identity
        agentChangesTask?.cancel()
        agentChangesTask = nil
        guard let service else { return }
        // The dedicated full-record stream preserves lastActivityAt, which
        // sidebarChanges() deliberately excludes. See companion service patch.
        let changes = service.customSidebarChanges()
        agentChangesTask = Task { @MainActor [weak self] in
            for await _ in changes {
                guard !Task.isCancelled else { return }
                self?.scheduleRefresh()
            }
        }
    }

    private func scheduleRefresh() {
        // Fixed-window coalescing: a continuous burst cannot postpone publication
        // indefinitely as it would with a trailing debounce.
        guard pendingRefresh == nil else {
            // Publisher delivery can lag the task's fixed window. Preserve one
            // follow-up read so a trailing title event cannot be lost behind the
            // refresh that was already scheduled.
            refreshRequestedWhilePending = true
            return
        }
        let delay = coalescingNanoseconds
        pendingRefresh = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: delay) }
            catch { return }
            guard let self else { return }
            self.pendingRefresh = nil
            self.refresh()
            if self.refreshRequestedWhilePending {
                self.refreshRequestedWhilePending = false
                self.scheduleRefresh()
            }
        }
    }

    func refresh() {
        rebindWorkspacesIfNeeded()
        rebindAgentServiceIfNeeded()
        let next = Self.buildContext(
            tabManager: tabManager, sidebarUnread: sidebarUnread,
            now: clockReferenceDate
        )
        guard next != dataContext else { return }
        dataContext = next
    }

    private static func buildContext(
        tabManager: TabManager, sidebarUnread: SidebarUnreadModel, now: Date
    ) -> [String: SwiftValue] {
        let selectedId = tabManager.selectedTabId
        let agentIndex = CustomSidebarAgentBindingIndex(
            records: TerminalController.shared.agentChatTranscriptService?.sessionRecords(workspaceID: nil) ?? []
        )
        let workspaces = tabManager.tabs.enumerated().map { index, workspace in
            workspace.customSidebarWorkspaceSnapshot(
                index: index, selectedId: selectedId,
                unreadCount: sidebarUnread.unreadCount(forWorkspaceId: workspace.id),
                agentIndex: agentIndex
            )
        }
        let selected = tabManager.tabs.first { $0.id == selectedId }
        return ContentView.customSidebarDataContext(
            workspaces: workspaces, workspaceGroups: tabManager.workspaceGroups,
            selectedWorkspaceId: selectedId,
            selectedWorkspaceTitle: selected?.customTitle ?? selected?.title ?? "",
            totalUnreadCount: sidebarUnread.totalUnreadCount, now: now
        )
    }
}
