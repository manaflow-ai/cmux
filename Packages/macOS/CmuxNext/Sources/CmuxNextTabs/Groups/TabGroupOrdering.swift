import CmuxNextDesign
public import CoreGraphics

/// Pure rules for groups, shared by every strip that groups items (pane
/// tab strips and the screen bar): pinned items first and never grouped,
/// group members contiguous, one chip before each group's members, the
/// selection leaving a collapsing group, and the color a new group gets.
public struct TabGroupOrdering {
    public init() {}
    /// Pinned tabs first (group cleared), then unpinned tabs in order with
    /// each group's members moved up to its first member. Tabs that name a
    /// group not in `groups` become ungrouped.
    public static func normalized(_ tabs: [TabItem], groups: Set<TabGroupID>) -> [TabItem] {
        guard !tabs.isEmpty else { return tabs }
        // Fast path: check whether `tabs` is already normalized to return with zero allocations.
        var alreadyNormalized = true
        var sawUnpinned = false
        var currentGroup: TabGroupID?
        var closedGroups: Set<TabGroupID>?
        for tab in tabs {
            if tab.isPinned {
                if sawUnpinned || tab.groupID != nil {
                    alreadyNormalized = false
                    break
                }
            } else {
                sawUnpinned = true
                if let g = tab.groupID {
                    if !groups.contains(g) {
                        alreadyNormalized = false
                        break
                    }
                    if g != currentGroup {
                        if let prev = currentGroup {
                            if closedGroups == nil { closedGroups = [prev] } else { closedGroups?.insert(prev) }
                        }
                        if closedGroups?.contains(g) == true {
                            alreadyNormalized = false
                            break
                        }
                        currentGroup = g
                    }
                } else if let prev = currentGroup {
                    if closedGroups == nil { closedGroups = [prev] } else { closedGroups?.insert(prev) }
                    currentGroup = nil
                }
            }
        }
        if alreadyNormalized { return tabs }

        var result: [TabItem] = []
        result.reserveCapacity(tabs.count)

        if groups.isEmpty {
            for var tab in tabs where tab.isPinned {
                tab.groupID = nil
                result.append(tab)
            }
            for var tab in tabs where !tab.isPinned {
                tab.groupID = nil
                result.append(tab)
            }
            return result
        }

        var groupCounts: [TabGroupID: Int] = [:]
        for tab in tabs where !tab.isPinned {
            if let g = tab.groupID, groups.contains(g) {
                groupCounts[g, default: 0] += 1
            }
        }

        for var tab in tabs where tab.isPinned {
            tab.groupID = nil
            result.append(tab)
        }

        if groupCounts.isEmpty {
            for var tab in tabs where !tab.isPinned {
                tab.groupID = nil
                result.append(tab)
            }
            return result
        }

        var multiGroupMembers: [TabGroupID: [TabItem]] = [:]
        for tab in tabs where !tab.isPinned {
            if let g = tab.groupID, let count = groupCounts[g], count > 1 {
                if multiGroupMembers[g] == nil {
                    var members: [TabItem] = []
                    members.reserveCapacity(count)
                    members.append(tab)
                    multiGroupMembers[g] = members
                } else {
                    multiGroupMembers[g]?.append(tab)
                }
            }
        }

        for var tab in tabs where !tab.isPinned {
            if let g = tab.groupID, let count = groupCounts[g] {
                if count == 1 {
                    result.append(tab)
                } else if let members = multiGroupMembers.removeValue(forKey: g) {
                    result.append(contentsOf: members)
                }
            } else {
                tab.groupID = nil
                result.append(tab)
            }
        }
        return result
    }

    /// Layout items for tabs in display order, with a chip before each
    /// group's first member. Members of collapsed groups are marked
    /// collapsed; `chipWidths` supplies each chip's measured width.
    public static func layoutItems(
        _ tabs: [TabItem],
        groups: [TabGroupID: TabGroupItem],
        selectedID: TabID?,
        chipWidths: [TabGroupID: CGFloat]
    ) -> [TabLayoutItem] {
        var items: [TabLayoutItem] = []
        if groups.isEmpty {
            items.reserveCapacity(tabs.count)
            for tab in tabs {
                items.append(TabLayoutItem(
                    id: tab.id,
                    isPinned: tab.isPinned,
                    isSelected: tab.id == selectedID,
                    groupID: nil,
                    isCollapsed: false
                ))
            }
            return items
        }
        items.reserveCapacity(tabs.count + groups.count)
        var previousGroup: TabGroupID?
        var seen: Set<TabGroupID> = []
        seen.reserveCapacity(groups.count)
        for tab in tabs {
            let group = tab.isPinned ? nil : tab.groupID.flatMap { groups[$0] }
            if let group, group.id != previousGroup, seen.insert(group.id).inserted {
                items.append(TabLayoutItem(
                    id: .groupChip(group.id),
                    groupID: group.id,
                    fixedWidth: chipWidths[group.id] ?? 0,
                    isGroupChip: true
                ))
            }
            items.append(TabLayoutItem(
                id: tab.id,
                isPinned: tab.isPinned,
                isSelected: tab.id == selectedID,
                groupID: group?.id,
                isCollapsed: group?.isCollapsed ?? false
            ))
            previousGroup = group?.id
        }
        return items
    }

    /// The item to select before `group` collapses over `selected`, for
    /// callers that cannot open a new item: the nearest visible item
    /// (`selectionAfterCollapsing`), else the first item outside the group
    /// (selecting it expands its own collapsed group, so the selection stays
    /// visible). Nil when nothing needs to change or every item is in `group`.
    public static func selectionBeforeCollapsing(
        _ group: TabGroupID,
        in ordered: [TabItem],
        collapsed: Set<TabGroupID>,
        selected: TabID?
    ) -> TabID? {
        guard let selected, ordered.first(where: { $0.id == selected })?.groupID == group else { return nil }
        return selectionAfterCollapsing(group, in: ordered, collapsed: collapsed, selected: selected)
            ?? ordered.first { $0.groupID != group }?.id
    }

    /// When a group collapses over the selection: select the
    /// nearest tab to the right outside the group, else to the left. Nil
    /// when every visible tab is in the group (the caller opens a new tab).
    public static func selectionAfterCollapsing(
        _ group: TabGroupID,
        in ordered: [TabItem],
        collapsed: Set<TabGroupID>,
        selected: TabID?
    ) -> TabID? {
        guard let selected, let index = ordered.firstIndex(where: { $0.id == selected }) else { return selected }
        guard ordered[index].groupID == group else { return selected }
        func visible(_ tab: TabItem) -> Bool {
            guard let other = tab.groupID else { return true }
            return other != group && !collapsed.contains(other)
        }
        if let right = ordered[(index + 1)...].first(where: visible) { return right.id }
        if let left = ordered[..<index].last(where: visible) { return left.id }
        return nil
    }
}
