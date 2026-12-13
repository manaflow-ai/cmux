public import CmuxNextAgentActivity
import CmuxNextCompat
public import CmuxNextDaemon
import CmuxNextDesign
public import CmuxNextSidebar
import Foundation
import Observation

/// Feeds the swipe-in sidebar drawer with live, event-driven data across all modes:
/// agent threads (acpmux), unified activity (agents + terminals), terminal-friendly inbox,
/// open workspaces, and archived chats.
@MainActor
public final class SidebarDrawerFeed {
    /// One daemon store (local, Cloud VM, or SSH) inspected for terminal tabs.
    public struct MachineStore {
        public var id: String
        public var name: String?
        public var machineID: String?
        public var store: DaemonStore

        public init(id: String, name: String?, machineID: String? = nil, store: DaemonStore) {
            self.id = id
            self.name = name
            self.machineID = machineID
            self.store = store
        }
    }

    /// Host callbacks supplied by `CmuxNextApp`.
    public struct Hooks {
        public var localStore: @MainActor () -> DaemonStore?
        public var openAgent: @MainActor (AgentActivityLane) -> Void
        public var openAgentSession: @MainActor (String) -> Void
        public var openTerminal: @MainActor (_ tabID: String, _ machineID: String?) -> Void
        public var markTerminalRead: @MainActor (_ tabID: String, _ machineID: String?) -> Void
        public var selectWorkspace: @MainActor (CmuxNextSidebar.WorkspaceID) -> Void

        public init(localStore: @escaping @MainActor () -> DaemonStore?,
                    openAgent: @escaping @MainActor (AgentActivityLane) -> Void,
                    openAgentSession: @escaping @MainActor (String) -> Void,
                    openTerminal: @escaping @MainActor (_ tabID: String, _ machineID: String?) -> Void,
                    markTerminalRead: @escaping @MainActor (_ tabID: String, _ machineID: String?) -> Void,
                    selectWorkspace: @escaping @MainActor (CmuxNextSidebar.WorkspaceID) -> Void) {
            self.localStore = localStore
            self.openAgent = openAgent
            self.openAgentSession = openAgentSession
            self.openTerminal = openTerminal
            self.markTerminalRead = markTerminalRead
            self.selectWorkspace = selectWorkspace
        }
    }

    @Observable @MainActor
    final class PatchRevision {
        var count: UInt64 = 0
    }

    private let hooks: Hooks
    private let chats: AgentPriorityChats
    private weak var model: SidebarModel?
    private var approvals: SidebarApprovals?
    private let patchRevision = PatchRevision()

    public init(hooks: Hooks, chats: AgentPriorityChats = .app) {
        self.hooks = hooks
        self.chats = chats
    }

    /// Starts observing live agent lanes, terminal tabs, workspaces, and archived sessions until cancelled.
    public func start(model: SidebarModel, approvals: SidebarApprovals? = nil) -> Task<Void, Never> {
        self.model = model
        self.approvals = approvals
        model.drawer.onAction = { [weak self] action in self?.perform(action) }
        approvals?.extraEnabled = { [weak model] in model?.drawer.isOpen == true }
        let prevPatch = model.onRowsPatched
        let revision = patchRevision
        model.onRowsPatched = { rows in
            prevPatch?(rows)
            revision.count &+= 1
        }
        // task-owner: SidebarBridge (cancelled on window teardown); event-driven via ObservationStream.
        return Task { [self, weak model] in
            for await content in ObservationStream({ [weak model] () -> SidebarDrawerContent in
                guard let model else { return SidebarDrawerContent() }
                return self.buildContent(model: model)
            }) {
                if let model, model.drawer.content != content {
                    model.drawer.content = content
                }
            }
        }
    }

    private func buildContent(model: SidebarModel) -> SidebarDrawerContent {
        _ = patchRevision.count
        let now = Date()
        let snapshot = chats.snapshot()
        let lanesByID = Dictionary(snapshot.lanes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let entries = chats.entries(snapshot, now: now)
        let answerable = approvals?.answerable ?? [:]

        let agentItems = entries.map { entry -> SidebarDrawerItem in
            let lane = lanesByID[entry.id]
            let state = Self.drawerState(entry.state)
            let subtitle = [entry.project, entry.machine].compactMap(\.self).joined(separator: " · ")
            let sectionKey: String = switch state {
            case .needsYou, .failed, .ciFailing: "needsYou"
            case .working: "working"
            case .unread: "unread"
            case .idle, .archived: "recent"
            }
            let preview = entry.preview ?? lane?.preview
            let timestamp = lane?.updatedAt ?? lane?.since ?? lane?.createdAt
            let request = entry.state == .needsYou ? answerable[entry.id] : nil
            return SidebarDrawerItem(
                id: "agent:\(entry.id)", kind: .agent, title: entry.title,
                subtitle: subtitle.isEmpty ? nil : subtitle, preview: preview,
                state: state, unread: entry.unread, timestamp: timestamp,
                brand: entry.brand, agentColor: entry.agentColor, sectionKey: sectionKey,
                answerRequest: request, canMarkRead: entry.canMarkRead, targetID: entry.id
            )
        }

        let terminals = collectTerminalItems()

        // Threads: all live & recent acpmux agent conversations.
        let threads = agentItems

        // Activity: actionable/working/unread agents + terminals with notifications, attention, or running agents.
        let activeAgents = agentItems.filter { $0.needsAttention || $0.unread || Self.isWorking($0.state) }
        let activeTerminals = terminals.filter { $0.needsAttention || $0.unread || Self.isWorking($0.state) }
        let activity = Self.sortByUrgency(activeAgents + activeTerminals)

        // Inbox: needs-attention agents & terminals first, then all open terminals for easy triage, then unread agents.
        let urgentAgents = agentItems.filter { $0.needsAttention }
        let unreadAgents = agentItems.filter { !$0.needsAttention && $0.unread }
        let urgentTerminals = terminals.filter { $0.needsAttention }
        let otherTerminals = terminals.filter { !$0.needsAttention }.map { item -> SidebarDrawerItem in
            var copy = item
            copy.sectionKey = "terminals"
            return copy
        }
        let inbox = urgentAgents + urgentTerminals + otherTerminals + unreadAgents

        // Spaces: open workspaces across all sections.
        let spaces = collectWorkspaceItems(model: model)

        // Archived: archived agent chats with restore support.
        let archived = chats.archivedEntries(limit: 40).map { entry in
            SidebarDrawerItem(
                id: "archived:\(entry.id)", kind: .archivedChat, title: entry.title,
                subtitle: entry.project, preview: nil, state: .archived, unread: false,
                timestamp: entry.archivedAt, brand: nil, agentColor: nil,
                sectionKey: "archived", answerRequest: nil, canMarkRead: false, targetID: entry.id
            )
        }

        return SidebarDrawerContent(threads: threads, activity: activity, inbox: inbox, spaces: spaces, archived: archived)
    }

    private func collectTerminalItems() -> [SidebarDrawerItem] {
        var stores: [MachineStore] = []
        if let local = hooks.localStore() {
            stores.append(MachineStore(id: "local", name: nil, machineID: nil, store: local))
        }
        for remote in chats.machines.remote() {
            let uniqueID = remote.machineID ?? "remote-\(ObjectIdentifier(remote.store).hashValue)"
            stores.append(MachineStore(id: uniqueID, name: remote.name, machineID: remote.machineID, store: remote.store))
        }
        var result: [SidebarDrawerItem] = []
        for machine in stores {
            let store = machine.store
            for workspace in store.workspaces {
                for screen in workspace.screens {
                    for pane in screen.panes {
                        for tab in pane.tabs where tab.kind == .pty && !tab.dead {
                            result.append(makeTerminalItem(tab: tab, workspace: workspace, machine: machine))
                        }
                    }
                }
            }
        }
        return Self.sortByUrgency(result)
    }

    private func makeTerminalItem(tab: TabModel, workspace: WorkspaceModel, machine: MachineStore) -> SidebarDrawerItem {
        let hasAttention = tab.attention != nil
        let notice = tab.hasUnread ? tab.notification : nil
        let noticeText = notice == nil ? nil : machine.store.notificationText(for: tab)
        let agentState = tab.agent?.state
        let state: SidebarDrawerItem.State = if hasAttention || notice?.level == .warning || agentState == .blocked {
            .needsYou
        } else if notice?.level == .error {
            .failed
        } else if tab.hasUnread || tab.markedUnread {
            .unread
        } else if agentState == .working || tab.titleActivity != nil {
            .working(since: nil)
        } else {
            .idle
        }

        let sectionKey: String = switch state {
        case .needsYou, .failed, .ciFailing: "needsYou"
        case .unread: "unread"
        case .working: "working"
        case .idle, .archived: "terminals"
        }

        let rawTitle = tab.name?.isEmpty == false ? tab.name! : (tab.titleText.isEmpty ? workspace.displayName : tab.titleText)
        let folder = tab.cwd.map { ($0 as NSString).lastPathComponent }.flatMap { $0.isEmpty ? nil : $0 }
        let subtitle = [workspace.displayName, tab.gitBranch, folder, machine.name]
            .compactMap(\.self)
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        let preview = tab.attention?.reason ?? noticeText ?? tab.agent?.agent
        let rawMs = tab.attention?.atMs ?? tab.notification?.createdAtMs ?? tab.agent?.updatedAtMs
        let timestamp = rawMs.flatMap { $0 > 0 ? Date(timeIntervalSince1970: Double($0) / 1000) : nil }
        let unread = tab.hasUnread || tab.markedUnread || hasAttention
        return SidebarDrawerItem(
            id: "terminal:\(machine.id):\(tab.id)", kind: .terminal, title: rawTitle,
            subtitle: subtitle.isEmpty ? nil : subtitle, preview: preview,
            state: state, unread: unread, timestamp: timestamp,
            brand: tab.agent.flatMap { SidebarItemInfo.agentBrand(forHarness: $0.agent) },
            agentColor: nil, sectionKey: sectionKey, answerRequest: nil,
            canMarkRead: unread && !hasAttention, targetID: tab.id, machineID: machine.machineID
        )
    }

    private func collectWorkspaceItems(model: SidebarModel) -> [SidebarDrawerItem] {
        model.selectableWorkspaces.map { ws in
            let state: SidebarDrawerItem.State = if let chip = ws.agentChip {
                Self.drawerState(chip)
            } else if ws.agentWorking {
                .working(since: nil)
            } else if ws.unread.isUnread {
                .unread
            } else {
                .idle
            }
            let subtitle = [ws.branch, ws.directory].compactMap(\.self).joined(separator: " · ")
            return SidebarDrawerItem(
                id: "workspace:\(ws.id.rawValue)", kind: .workspace, title: ws.title,
                subtitle: subtitle.isEmpty ? nil : subtitle, preview: ws.agentStep ?? ws.status,
                state: state, unread: ws.unread.isUnread, timestamp: ws.lastActivity,
                brand: nil, agentColor: nil, sectionKey: "workspaces",
                answerRequest: nil, canMarkRead: false, targetID: ws.id.rawValue, machineID: ws.machineID.rawValue
            )
        }
    }

    private func perform(_ action: SidebarDrawerAction) {
        switch action {
        case .open(let item):
            switch item.kind {
            case .agent:
                if let lane = chats.lane(item.targetID) { hooks.openAgent(lane) } else { hooks.openAgentSession(item.targetID) }
            case .terminal:
                hooks.openTerminal(item.targetID, item.machineID)
            case .workspace:
                hooks.selectWorkspace(CmuxNextSidebar.WorkspaceID(item.targetID))
            case .archivedChat:
                if let lane = chats.lane(item.targetID) { hooks.openAgent(lane) } else { hooks.openAgentSession(item.targetID) }
            }
        case .markRead(let item):
            switch item.kind {
            case .agent:
                _ = chats.markRead(item.targetID)
            case .terminal:
                hooks.markTerminalRead(item.targetID, item.machineID)
            case .workspace, .archivedChat:
                break
            }
        case .markAllRead(let mode):
            guard let content = model?.drawer.content else { return }
            for item in content.items(for: mode) where item.canMarkRead {
                perform(.markRead(item))
            }
        case let .answer(sessionID, requestID, allow):
            approvals?.answer(session: sessionID, request: requestID, allow: allow)
        case .restoreArchived(let sessionID):
            _ = chats.restore(sessionID)
        }
    }

    private static func drawerState(_ state: SidebarPriorityEntry.State) -> SidebarDrawerItem.State {
        switch state {
        case .needsYou: .needsYou
        case .done: .unread
        case .failed, .lost: .failed
        case .ciFailing: .ciFailing
        case .working(let since): .working(since: since)
        case .idle: .idle
        }
    }

    private static func isWorking(_ state: SidebarDrawerItem.State) -> Bool {
        if case .working = state { true } else { false }
    }

    private static func urgency(_ state: SidebarDrawerItem.State) -> Int {
        switch state {
        case .needsYou: 0
        case .failed, .ciFailing: 1
        case .unread: 2
        case .working: 3
        case .idle: 4
        case .archived: 5
        }
    }

    private static func sortByUrgency(_ items: [SidebarDrawerItem]) -> [SidebarDrawerItem] {
        items.sorted { a, b in
            let ua = urgency(a.state), ub = urgency(b.state)
            if ua != ub { return ua < ub }
            let ta = a.timestamp ?? .distantPast, tb = b.timestamp ?? .distantPast
            if ta != tb { return ta > tb }
            return a.id < b.id
        }
    }
}
