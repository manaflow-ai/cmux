import CmuxNotifications
import CmuxMobileHost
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
    private let clock: any Clock<Duration>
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
    @ObservationIgnored private var cachedAgentServiceIdentity: ObjectIdentifier?
    @ObservationIgnored private var cachedAgentServiceRevision: UInt64?
    @ObservationIgnored private var cachedAgentBindingIndex: CustomSidebarAgentBindingIndex?

    init(
        tabManager: TabManager,
        sidebarUnread: SidebarUnreadModel,
        coalescingNanoseconds: UInt64 = 40_000_000,
        clock: any Clock<Duration> = ContinuousClock()
    ) {
        self.tabManager = tabManager
        self.sidebarUnread = sidebarUnread
        self.coalescingNanoseconds = coalescingNanoseconds
        self.clock = clock
        let now = Date()
        clockReferenceDate = now
        dataContext = Self.buildContext(
            tabManager: tabManager, sidebarUnread: sidebarUnread, now: now,
            agentIndex: Self.makeAgentBindingIndex()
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

        NotificationCenter.default.publisher(for: .workspacePaneGeometryDidChange)
                .sink { [weak self] notification in
                    guard let self,
                          let workspace = notification.object as? Workspace,
                          self.workspaceIdentities.contains(ObjectIdentifier(workspace))
                    else { return }
                    if notification.userInfo?[GhosttyNotificationKey.topologyChanged] as? Bool != true {
                        return
                    }
                    self.scheduleRefresh()
                }
                .store(in: &managerSubscriptions)

        // The transcript service is replaced during app composition and in
        // tests. Rebinding is otherwise only reached by a later data event,
        // leaving the store attached to the old service in the meantime.
        NotificationCenter.default.publisher(
            for: .customSidebarAgentServiceDidChange,
            object: TerminalController.shared
        )
        .sink { [weak self] _ in self?.scheduleRefresh() }
        .store(in: &managerSubscriptions)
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
            observeWorkspaceChanges(workspace.customSidebarChanges())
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
            // A committed event can arrive while the scheduled refresh is
            // publishing. Preserve one follow-up read so that event is not lost.
            refreshRequestedWhilePending = true
            return
        }
        let delay = coalescingNanoseconds
        let clock = clock
        pendingRefresh = Task { @MainActor [weak self, clock] in
            do { try await clock.sleep(for: .nanoseconds(Int64(delay))) }
            catch {
                self?.pendingRefresh = nil
                return
            }
            guard let self, !Task.isCancelled else { return }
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
        let next = buildContext()
        guard next != dataContext else { return }
        dataContext = next
    }

    private func buildContext() -> [String: SwiftValue] {
        Self.buildContext(
            tabManager: tabManager, sidebarUnread: sidebarUnread,
            now: clockReferenceDate, agentIndex: agentBindingIndex()
        )
    }

    private static func buildContext(
        tabManager: TabManager, sidebarUnread: SidebarUnreadModel, now: Date,
        agentIndex: CustomSidebarAgentBindingIndex
    ) -> [String: SwiftValue] {
        let selectedId = tabManager.selectedTabId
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

    private static func makeAgentBindingIndex() -> CustomSidebarAgentBindingIndex {
        CustomSidebarAgentBindingIndex(
            records: TerminalController.shared.agentChatTranscriptService?
                .sessionRecords(workspaceID: nil) ?? []
        )
    }

    private func agentBindingIndex() -> CustomSidebarAgentBindingIndex {
        guard let service = TerminalController.shared.agentChatTranscriptService else {
            cachedAgentServiceIdentity = nil
            cachedAgentServiceRevision = nil
            cachedAgentBindingIndex = nil
            return CustomSidebarAgentBindingIndex(records: [])
        }
        let identity = ObjectIdentifier(service)
        let revision = service.customSidebarRecordRevision
        if cachedAgentServiceIdentity != identity || cachedAgentServiceRevision != revision {
            cachedAgentServiceIdentity = identity
            cachedAgentServiceRevision = revision
            cachedAgentBindingIndex = CustomSidebarAgentBindingIndex(
                records: service.sessionRecords(workspaceID: nil)
            )
        }
        return cachedAgentBindingIndex ?? Self.makeAgentBindingIndex()
    }
}
