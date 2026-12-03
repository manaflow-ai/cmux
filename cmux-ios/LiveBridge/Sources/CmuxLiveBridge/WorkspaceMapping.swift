import CmuxDomain
import CmuxMobileModel
import Foundation

/// The old workspace and tab values (`CmuxMobileModel.Workspace`, projected from each Mac's
/// daemon tree) as the new app's.
enum WorkspaceMapping {
    /// The new app's id of a workspace. The Mac's own key repeats across Macs, so the Mac's id
    /// is part of it.
    static func id(_ workspace: OldWorkspace) -> String { "\(workspace.macID)/\(workspace.id)" }

    /// `isCreating`: the Mac has not answered the create yet (the old store's pending row).
    /// `groupCount`: how many workspaces its group holds. `actions`: what this phone may do to it now.
    static func workspace(
        _ old: OldWorkspace, macName: String, macOnline: Bool, seenAt: Date?,
        isCreating: Bool = false, groupCount: Int = 0, actions: WorkspaceActions = []
    ) -> Workspace {
        let status = isCreating ? Workspace.Status.idle : status(old, macOnline: macOnline, seenAt: seenAt)
        var waiting: Workspace.Waiting?
        if case .needsYou = status {
            switch old.tabs.first(where: { $0.agentStatus == .waiting })?.waitingFor {
            case .permission?: waiting = .permission
            case .question?: waiting = .question
            case nil: waiting = nil
            }
        }
        return Workspace(
            id: id(old),
            macID: old.macID,
            macName: macName,
            name: old.title,
            group: old.group.map(\.name).flatMap { $0.isEmpty ? nil : $0 },
            status: status,
            lastActivity: old.hasActivityTime && !isCreating ? old.lastActivityAt : nil,
            tabs: old.tabs.map(tab),
            colorHex: hex(old.colorHex),
            // One of the Mac's nine colors by name, when the stored value is one.
            colorName: WorkspaceColor(stored: old.colorHex)?.rawValue,
            isPinned: old.isPinned,
            isUnread: old.hasUnread,
            waiting: waiting,
            branch: text(old.branch),
            directory: text(old.directory),
            icon: text(old.icon),
            isCreating: isCreating,
            groupDetail: old.group.map { group($0, count: groupCount) },
            actions: actions,
            publicID: text(old.resourceID)
        )
    }

    static func group(_ old: MacWorkspaceGroup, count: Int) -> WorkspaceGroup {
        WorkspaceGroup(id: old.id, name: old.displayName, color: text(old.color), isCollapsed: old.isCollapsed, count: count)
    }

    private static func text(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    /// The old Workspaces list's rule (`WorkspaceStatus`): an offline Mac's agent state is stale
    /// and not shown; then needs you, working, and "finished" while the Mac flags something new
    /// since this phone last opened the workspace.
    static func status(_ old: OldWorkspace, macOnline: Bool, seenAt: Date?) -> Workspace.Status {
        guard macOnline else { return .idle }
        if old.needsAttention {
            let tab = old.tabs.first { $0.agentStatus == .waiting } ?? old.tabs.first(where: \.isAgent)
            let ask: String? = switch tab?.waitingFor {
            case .permission?: "Asking permission"
            case .question?: "Has a question"
            case nil: tab?.task
            }
            return .needsYou(agent: tab?.agentName ?? "Agent", ask: ask)
        }
        if old.isWorking {
            let tab = old.tabs.first { $0.agentStatus == .working } ?? old.tabs.first(where: \.isAgent)
            return .working(agent: tab?.agentName ?? "Agent", task: tab?.task)
        }
        if old.hasUnread, seenAt.map({ $0 < old.lastActivityAt }) ?? true {
            let tab = old.tabs.first(where: \.isAgent)
            return .finished(agent: tab?.agentName ?? "Agent", summary: tab?.task)
        }
        return .idle
    }

    static func tab(_ old: OldWorkspaceTab) -> WorkspaceTab {
        let kind: WorkspaceTab.Kind = switch old.kind {
        case .terminal: .terminal
        case .agent: .agentChat
        // A simulator tab is streamed to the phone as a browser tab is.
        case .browser, .simulator: .browser
        }
        let subtitle: String? = switch old.kind {
        case .terminal: old.subtitle
        case .agent: old.harness == nil ? old.subtitle : old.agentName
        case .browser, .simulator: old.url?.host() ?? old.subtitle
        }
        return WorkspaceTab(
            id: old.id,
            kind: kind,
            title: old.title,
            subtitle: subtitle.flatMap { $0.isEmpty ? nil : $0 },
            url: old.kind == .browser ? old.url : nil,
            isPinned: old.isPinned,
            group: old.group.map {
                WorkspaceTabGroup(id: $0.id, name: $0.name, color: $0.color, icon: $0.icon,
                                  isCollapsed: $0.isCollapsed, isSaved: $0.isSaved)
            },
            busyAgent: old.kind == .terminal && old.agentStatus != nil ? old.agentName : nil
        )
    }

    /// `#RRGGBB` for a workspace color: the Mac stores a palette name or a hex value. The palette
    /// names map to the system colors the old app's team palette uses for the same hues.
    static func hex(_ stored: String?) -> String? {
        guard let stored, !stored.isEmpty else { return nil }
        if stored.hasPrefix("#") { return stored }
        return switch stored.lowercased() {
        case "grey", "gray": "#8E8E93"
        case "blue": "#0A84FF"
        case "red": "#FF453A"
        case "yellow": "#FFD60A"
        case "green": "#30D158"
        case "pink": "#FF375F"
        case "purple": "#BF5AF2"
        case "cyan": "#64D2FF"
        case "orange": "#FF9F0A"
        default: nil
        }
    }

    /// Most recent activity first; a workspace with no activity seen yet after those, by the
    /// Mac's own focus order; the id last, so equal rows never trade places.
    static func newestFirst(_ a: OldWorkspace, _ b: OldWorkspace) -> Bool {
        if a.hasActivityTime != b.hasActivityTime { return a.hasActivityTime }
        if a.hasActivityTime, a.lastActivityAt != b.lastActivityAt { return a.lastActivityAt > b.lastActivityAt }
        if a.focusOrder != b.focusOrder { return a.focusOrder > b.focusOrder }
        if a.macID != b.macID { return a.macID < b.macID }
        return a.id < b.id
    }
}
