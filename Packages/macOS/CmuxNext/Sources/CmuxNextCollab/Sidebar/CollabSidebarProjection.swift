public import CmuxNextDesign
public import CmuxNextSidebar
public import Foundation

/// Deterministic identifiers for project channels, threads, and linked remote workspaces inside cmux's primary sidebar.
public nonisolated struct CollabSidebarIDs {
    public nonisolated init() {}
    public static let sectionID = "collab.team"
    public static let emptyShareItemID = "collab.action.share_first"
    private static let channelPrefix = "collab.ch::"
    private static let threadPrefix = "collab.thr::"
    private static let workspacePrefix = "collab.ws::"

    /// Parsed action target encoded in a primary-sidebar item or group identifier.
    public enum Target: Equatable, Sendable {
        case channel(workspaceID: String, channelID: String)
        case thread(workspaceID: String, channelID: String, threadID: String)
        case linkedWorkspace(ownerWorkspaceID: String, channelID: String, remoteWorkspaceID: String)
        case shareFirstRemoteWorkspace
    }

    public static func channelGroupID(workspaceID: String, channelID: String) -> GroupID {
        GroupID("\(channelPrefix)\(workspaceID)::\(channelID)")
    }

    public static func threadItemID(workspaceID: String, channelID: String, threadID: String) -> LayoutItemID {
        LayoutItemID("\(threadPrefix)\(workspaceID)::\(channelID)::\(threadID)")
    }

    public static func linkedWorkspaceItemID(ownerWorkspaceID: String, channelID: String, remoteWorkspaceID: String) -> LayoutItemID {
        LayoutItemID("\(workspacePrefix)\(ownerWorkspaceID)::\(channelID)::\(remoteWorkspaceID)")
    }

    public static func parseGroup(_ id: GroupID) -> Target? {
        guard id.rawValue.hasPrefix(channelPrefix) else { return nil }
        let parts = id.rawValue.dropFirst(channelPrefix.count).components(separatedBy: "::")
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        return .channel(workspaceID: parts[0], channelID: parts[1])
    }

    public static func parseItem(_ id: LayoutItemID) -> Target? {
        let raw = id.rawValue
        if raw == emptyShareItemID { return .shareFirstRemoteWorkspace }
        if raw.hasPrefix(threadPrefix) {
            let parts = raw.dropFirst(threadPrefix.count).components(separatedBy: "::")
            guard parts.count == 3, !parts[0].isEmpty, !parts[1].isEmpty, !parts[2].isEmpty else { return nil }
            return .thread(workspaceID: parts[0], channelID: parts[1], threadID: parts[2])
        }
        if raw.hasPrefix(workspacePrefix) {
            let parts = raw.dropFirst(workspacePrefix.count).components(separatedBy: "::")
            guard parts.count == 3, !parts[0].isEmpty, !parts[1].isEmpty, !parts[2].isEmpty else { return nil }
            return .linkedWorkspace(ownerWorkspaceID: parts[0], channelID: parts[1], remoteWorkspaceID: parts[2])
        }
        return nil
    }
}

/// Pure projection turning `CollabState` into native `CmuxNextSidebar` tree nodes, item infos, and selection state.
///
/// Produces zero sections and zero items whenever `state.isEnabled == false`, guaranteeing zero visual or behavioral
/// changes when `labs.teamsCollab` is off.
public nonisolated struct CollabSidebarProjection {
    public nonisolated init() {}
    public struct Output: Equatable, Sendable {
        public var sections: [SidebarSection]
        public var itemInfos: [LayoutItemID: SidebarItemInfo]
        public var selectedItem: SidebarItem?

        public static let empty = Output(sections: [], itemInfos: [:], selectedItem: nil)
    }

    /// Projects `state` into a compact primary-sidebar tree of project channels expanding to threads and linked remote workspaces.
    public static func project(state: CollabState, isShowingCollabPage: Bool = false) -> Output {
        let variant = state.sidebarVariant
        guard state.isEnabled, variant.isEnabled else { return .empty }
        var nodes: [SidebarNode] = []
        var infos: [LayoutItemID: SidebarItemInfo] = [:]

        let flat = state.flatTeamChannels
        if flat.isEmpty {
            let emptyID = LayoutItemID(CollabSidebarIDs.emptyShareItemID)
            let item = SidebarListItem(
                id: emptyID.rawValue,
                ref: LayoutItemRef(kind: "collab-action", value: emptyID.rawValue),
                title: CollabStrings.shareRemoteWorkspace
            )
            var info = SidebarItemInfo(title: CollabStrings.shareRemoteWorkspace, symbol: "square.and.arrow.up")
            info.showsSymbol = true
            infos[emptyID] = info
            nodes.append(.item(item))
        } else {
            for entry in flat {
                let channel = entry.channel
                let key = CollabChannelKey(workspaceID: entry.workspace.id, channelID: channel.id)
                let groupID = CollabSidebarIDs.channelGroupID(workspaceID: entry.workspace.id, channelID: channel.id)
                let channelPresence = state.presence(for: key).map { member in
                    SidebarPresence(id: member.id, name: member.displayName, activity: member.state == .online ? .editing : .reading)
                }
                var groupItems: [SidebarGroupItem] = []

                // 1. Threads nested under this project channel.
                for thread in channel.threads {
                    let threadID = CollabSidebarIDs.threadItemID(workspaceID: entry.workspace.id, channelID: channel.id, threadID: thread.id)
                    let listItem = SidebarListItem(
                        id: threadID.rawValue,
                        ref: LayoutItemRef(kind: "collab-thread", value: threadID.rawValue),
                        title: thread.title
                    )
                    var info = SidebarItemInfo(
                        title: thread.title,
                        symbol: "arrow.turn.down.right",
                        badge: variant.showsSidebarUnreadBadges && thread.unreadCount > 0 ? thread.unreadCount : nil
                    )
                    info.showsSymbol = true
                    info.presence = variant.showsSidebarPresenceDots
                        ? state.presence(for: key)
                            .filter { $0.threadID == thread.id }
                            .map { SidebarPresence(id: $0.id, name: $0.displayName, activity: .editing) }
                        : []
                    info.accessibilityTitle = "\(channel.displayName), \(thread.title)"
                    infos[threadID] = info
                    groupItems.append(SidebarGroupItem(item: listItem))
                }

                // 2. Multiple explicitly linked shared remote workspaces under this project channel.
                let linkedWorkspaces = state.linkedWorkspaces(for: channel)
                for ws in linkedWorkspaces {
                    let wsItemID = CollabSidebarIDs.linkedWorkspaceItemID(
                        ownerWorkspaceID: entry.workspace.id,
                        channelID: channel.id,
                        remoteWorkspaceID: ws.id
                    )
                    let listItem = SidebarListItem(
                        id: wsItemID.rawValue,
                        ref: LayoutItemRef(kind: "collab-workspace", value: ws.remoteWorkspaceID),
                        title: ws.displayName
                    )
                    var info = SidebarItemInfo(title: ws.displayName, symbol: "cloud")
                    info.showsSymbol = true
                    info.activity = ws.isRevoked ? .error : .idle
                    info.presence = variant.showsSidebarPresenceDots
                        ? state.presence(for: key)
                            .filter { $0.workspaceID == ws.id || ($0.workspaceID == nil && ws.id == entry.workspace.id && $0.threadID == nil) }
                            .prefix(2)
                            .map { SidebarPresence(id: $0.id, name: $0.displayName, activity: $0.state == .online ? .running : .reading) }
                        : []
                    info.accessibilityTitle = "\(ws.displayName), \(CollabStrings.roleLabel(ws.role))"
                    infos[wsItemID] = info
                    groupItems.append(SidebarGroupItem(item: listItem))
                }

                var group = SidebarGroup(
                    id: groupID,
                    name: channel.sidebarName,
                    color: .grey,
                    custom: GroupTint.none.wire,
                    isCollapsed: !state.expandedChannelKeys.contains(key),
                    isPinned: false,
                    icon: .symbol("number"),
                    workspaces: []
                )
                group.items = groupItems
                group.isSelectableRow = true
                group.presence = variant.showsSidebarPresenceDots ? Array(channelPresence.prefix(3)) : []
                let unread = channel.totalUnreadCount
                group.explicitUnreadCount = variant.showsSidebarUnreadBadges && unread > 0 ? unread : nil
                nodes.append(.group(group))
            }
        }

        let section = SidebarSection(
            kind: .custom(SidebarCustomSection(id: CollabSidebarIDs.sectionID, title: nil, showsTitle: false, region: .middle)),
            isCollapsed: false,
            nodes: nodes
        )
        let selected: SidebarItem? = resolveSelectedItem(state: state, isShowingCollabPage: isShowingCollabPage)
        return Output(sections: [section], itemInfos: infos, selectedItem: selected)
    }

    private static func resolveSelectedItem(state: CollabState, isShowingCollabPage: Bool) -> SidebarItem? {
        guard isShowingCollabPage, let wsID = state.selectedWorkspaceID, let chID = state.selectedChannelID else {
            return nil
        }
        switch state.activeSurface {
        case .channelChat:
            return .group(CollabSidebarIDs.channelGroupID(workspaceID: wsID, channelID: chID))
        case let .thread(threadID):
            return .topItem(CollabSidebarIDs.threadItemID(workspaceID: wsID, channelID: chID, threadID: threadID))
        case .workspacePanes:
            return nil
        }
    }
}
