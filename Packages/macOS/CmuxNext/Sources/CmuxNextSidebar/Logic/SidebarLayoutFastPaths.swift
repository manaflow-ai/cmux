import Foundation

/// Pure allocation-minimized implementations for hot `SidebarLayout` passes.
/// Extracted into a dedicated helper type so `SidebarLayout` stays within its per-type line budget.
nonisolated enum SidebarLayoutFastPaths {
    static func hasAnyArchived(_ section: SidebarSection) -> Bool {
        for n in section.nodes.indices {
            switch section.nodes[n] {
            case let .workspace(ws):
                if ws.isArchived { return true }
            case let .item(item):
                if item.isArchived { return true }
            case let .group(group):
                if group.isArchived { return true }
                for w in group.workspaces.indices where group.workspaces[w].isArchived { return true }
                for i in group.items.indices where group.items[i].item.isArchived { return true }
            }
        }
        return false
    }

    static func withoutArchived(_ sections: [SidebarSection], keeping active: WorkspaceID?) -> [SidebarSection] {
        var firstAffected: Int?
        for s in sections.indices {
            let id = sections[s].id
            guard id != .pinned, id != .custom(SidebarDocStore.pinnedSection) else { continue }
            if hasAnyArchived(sections[s]) {
                firstAffected = s
                break
            }
        }
        guard let firstAffected else { return sections }
        var result = sections
        for s in firstAffected..<result.count {
            let section = result[s]
            guard section.id != .pinned, section.id != .custom(SidebarDocStore.pinnedSection),
                  hasAnyArchived(section) else { continue }
            var holdsActive: Set<GroupID> = [], holdsLive: Set<GroupID> = [], holdsRows: Set<GroupID> = []
            for node in section.nodes.reversed() {
                guard case let .group(group) = node else { continue }
                let id = group.id
                if let active, group.workspaces.contains(where: { $0.id == active }) { holdsActive.insert(id) }
                if !group.workspaces.isEmpty || !group.items.isEmpty { holdsRows.insert(id) }
                let ownLive = group.workspaces.contains { !$0.isArchived } || group.items.contains { !$0.item.isArchived }
                if ownLive { holdsLive.insert(id) }
                if group.isArchived { holdsLive.remove(id) }
                guard let parent = group.parent else { continue }
                if holdsActive.contains(id) { holdsActive.insert(parent) }
                if holdsRows.contains(id) { holdsRows.insert(parent) }
                if holdsLive.contains(id) { holdsLive.insert(parent) }
            }
            var kept: Set<GroupID> = []
            var liveNodes: [SidebarNode] = []
            liveNodes.reserveCapacity(section.nodes.count)
            for node in section.nodes {
                switch node {
                case let .workspace(ws):
                    if !ws.isArchived || ws.id == active { liveNodes.append(node) }
                case let .item(item):
                    if !item.isArchived { liveNodes.append(node) }
                case var .group(group):
                    let parentKept = group.parent.map(kept.contains) ?? true
                    let stays = holdsActive.contains(group.id)
                        || (parentKept && !group.isArchived && (holdsLive.contains(group.id) || !holdsRows.contains(group.id)))
                    guard stays else { continue }
                    kept.insert(group.id)
                    if group.workspaces.contains(where: { $0.isArchived && $0.id != active }) {
                        group.workspaces.removeAll { $0.isArchived && $0.id != active }
                    }
                    if group.items.contains(where: { $0.item.isArchived }) {
                        group.items.removeAll { $0.item.isArchived }
                    }
                    liveNodes.append(.group(group))
                }
            }
            result[s].nodes = liveNodes
        }
        return result
    }

    static func listingEachWorkspaceOnce(_ sections: [SidebarSection]) -> [SidebarSection] {
        var totalWorkspaces = 0
        for s in sections.indices {
            for n in sections[s].nodes.indices {
                switch sections[s].nodes[n] {
                case .workspace: totalWorkspaces += 1
                case let .group(group): totalWorkspaces += group.workspaces.count
                case .item: break
                }
            }
        }
        guard totalWorkspaces > 1 else { return sections }
        var seen = Set<WorkspaceID>(minimumCapacity: totalWorkspaces)
        var duplicateIDs = Set<WorkspaceID>()
        for s in sections.indices {
            for n in sections[s].nodes.indices {
                switch sections[s].nodes[n] {
                case let .workspace(ws):
                    if !seen.insert(ws.id).inserted { duplicateIDs.insert(ws.id) }
                case let .group(group):
                    for w in group.workspaces.indices {
                        let id = group.workspaces[w].id
                        if !seen.insert(id).inserted { duplicateIDs.insert(id) }
                    }
                case .item: break
                }
            }
        }
        guard !duplicateIDs.isEmpty else { return sections }
        var duplicates: [WorkspaceID: SectionID] = [:]
        duplicates.reserveCapacity(duplicateIDs.count)
        for s in sections.indices where duplicates.count < duplicateIDs.count {
            let sectionID = sections[s].id
            for n in sections[s].nodes.indices where duplicates.count < duplicateIDs.count {
                switch sections[s].nodes[n] {
                case let .workspace(ws):
                    if duplicateIDs.contains(ws.id), duplicates[ws.id] == nil { duplicates[ws.id] = sectionID }
                case let .group(group):
                    for w in group.workspaces.indices {
                        let id = group.workspaces[w].id
                        if duplicateIDs.contains(id), duplicates[id] == nil { duplicates[id] = sectionID }
                    }
                case .item: break
                }
            }
        }
        var result = sections
        for s in result.indices {
            let sectionID = result[s].id
            var kept = Set<WorkspaceID>()
            var sectionChanged = false
            for n in result[s].nodes.indices {
                switch result[s].nodes[n] {
                case let .workspace(ws):
                    if let owner = duplicates[ws.id], owner != sectionID || !kept.insert(ws.id).inserted {
                        sectionChanged = true
                    }
                case let .group(group):
                    for w in group.workspaces.indices {
                        let id = group.workspaces[w].id
                        if let owner = duplicates[id], owner != sectionID || !kept.insert(id).inserted {
                            sectionChanged = true
                        }
                    }
                case .item: break
                }
                if sectionChanged { break }
            }
            guard sectionChanged else { continue }
            kept.removeAll(keepingCapacity: true)
            func keeps(_ ws: SidebarWorkspace) -> Bool {
                guard let stays = duplicates[ws.id] else { return true }
                return stays == sectionID && kept.insert(ws.id).inserted
            }
            var filtered: [SidebarNode] = []
            filtered.reserveCapacity(result[s].nodes.count)
            for node in result[s].nodes {
                switch node {
                case let .workspace(ws):
                    if keeps(ws) { filtered.append(node) }
                case var .group(group):
                    group.setMembers(group.members.filter { member in
                        if case let .workspace(ws) = member { keeps(ws) } else { true }
                    })
                    filtered.append(.group(group))
                case .item:
                    filtered.append(node)
                }
            }
            result[s].nodes = filtered
        }
        return result
    }

    static func treeChildren(_ ids: [WorkspaceID?], parents: [WorkspaceID: WorkspaceID]) -> [WorkspaceID: [Int]] {
        var present = Set<WorkspaceID>(minimumCapacity: ids.count)
        for id in ids {
            if let id { present.insert(id) }
        }
        guard !present.isEmpty else { return [:] }
        var rooted: [WorkspaceID: Bool] = [:]
        rooted.reserveCapacity(present.count)
        var path: [WorkspaceID] = []
        var onPath = Set<WorkspaceID>()
        var children: [WorkspaceID: [Int]] = [:]
        for (index, id) in ids.enumerated() {
            guard let id, let parent = parents[id], present.contains(parent) else { continue }
            let isRooted: Bool
            if let known = rooted[id] {
                isRooted = known
            } else if let parentKnown = rooted[parent] {
                rooted[id] = parentKnown
                isRooted = parentKnown
            } else if let grandParent = parents[parent], present.contains(grandParent) {
                path.removeAll(keepingCapacity: true)
                onPath.removeAll(keepingCapacity: true)
                var next: WorkspaceID? = id
                var answer = true
                while let current = next {
                    if let known = rooted[current] { answer = known; break }
                    guard onPath.insert(current).inserted else { answer = false; break } // a cycle
                    path.append(current)
                    next = parents[current].flatMap { present.contains($0) ? $0 : nil } // nil: a root
                }
                for node in path { rooted[node] = answer }
                isRooted = answer
            } else {
                // Common case: parent is a root in this list (depth 1) and not a self-cycle.
                let ok = parent != id
                rooted[parent] = true
                rooted[id] = ok
                isRooted = ok
            }
            guard isRooted else { continue }
            children[parent, default: []].append(index)
        }
        return children
    }

    static func treeOrder(_ ids: [WorkspaceID?], parents: [WorkspaceID: WorkspaceID]?,
                          collapsed: Set<WorkspaceID>, folded: ((WorkspaceID, Int) -> Bool)?,
                          children known: [WorkspaceID: [Int]]?, skipped: Set<Int>) -> [(index: Int, depth: Int)] {
        guard let parents, !parents.isEmpty else { return ids.indices.map { ($0, 0) } }
        let children = known ?? treeChildren(ids, parents: parents)
        let count = ids.count
        var isNested = [Bool](repeating: false, count: count)
        for indices in children.values {
            for idx in indices where idx >= 0 && idx < count { isNested[idx] = true }
        }
        for idx in skipped where idx >= 0 && idx < count { isNested[idx] = true }
        let folds = folded ?? { id, _ in collapsed.contains(id) }
        var order: [(index: Int, depth: Int)] = []
        order.reserveCapacity(count)
        func visit(_ index: Int, _ depth: Int) {
            order.append((index, depth))
            guard let id = ids[index], !folds(id, depth) else { return }
            if let kids = children[id] {
                for child in kids { visit(child, depth + 1) }
            }
        }
        for index in 0..<count where !isNested[index] { visit(index, 0) }
        return order
    }
}
