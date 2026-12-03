import CmuxDomain
import CmuxMobileLive
import CmuxMobileModel
import Foundation

/// The Mac's workspace menu and workspace group menu, over the old per-Mac backend
/// (`MultiMacWorkspaceBackend`: `WorkspaceArrangementBackend` and `WorkspaceGroupBackend`) and the
/// old rules for what a row moves among (`WorkspaceCreator.container(of:)`, `WorkspaceEdge`,
/// `WorkspaceSortKey`, `WorkspaceBulkClose`).
///
/// A change of one row's own values (pin, color, icon, read mark) shows at once and is undone if
/// the Mac refuses. A change of place or group shows when the Mac lists it. What the old layer
/// has no call for (Merge, Duplicate Group) throws and is never offered in `Workspace.actions`.
extension LiveWorkspaces {
    func apply(_ edit: WorkspaceEdit, to id: Workspace.ID) async throws(UserFacingError) {
        guard let backend, let creator, let old = find(id) else { throw UserFacingError.macNotConnected }
        guard creator.canManage(old) else { throw UserFacingError.macNotConnected }
        let name = old.title
        switch edit {
        case let .setPinned(pinned):
            guard old.isPinned != pinned else { return }
            let pinIndex = (store.workspaces.compactMap(\.pinIndex).max() ?? -1) + 1
            try await change(old, pinned ? "Couldn't pin \(name)" : "Couldn't unpin \(name)") {
                $0.isPinned = pinned
                $0.pinIndex = pinned ? pinIndex : nil
            } send: {
                try await backend.setPinned(old, pinned)
            }

        case let .setColor(colorName):
            var color: WorkspaceColor?
            if let colorName {
                guard let known = WorkspaceColor(rawValue: colorName.lowercased()) else {
                    throw UserFacingError(title: "That color can't be used", isRetryable: false)
                }
                color = known
            }
            try await setColor(old, color, backend)

        case let .setIcon(icon):
            try await change(old, "Couldn't change the icon of \(name)") { $0.icon = icon } send: {
                try await backend.setIcon(old, icon)
            }

        case .clearAllColors:
            try await clearColors(on: old.macID)

        case let .setUnread(unread):
            if !unread { store.markSeen(old.id) }
            try await change(old, unread ? "Couldn't mark \(name) as unread" : "Couldn't mark \(name) as read") {
                $0.hasUnread = unread
            } send: {
                try await backend.setUnread(old, unread)
            }

        case .clearName:
            guard old.hasCustomTitle else { return }
            try await change(old, "Couldn't clear the name of \(name)") { $0.hasCustomTitle = false } send: {
                try await backend.clearName(old)
            }

        case let .moveToGroup(groupID):
            var group: MacWorkspaceGroup?
            if let groupID {
                guard let found = backend.groups(on: old.macID).first(where: { $0.id == groupID }) else {
                    throw UserFacingError(title: "That group is gone", isRetryable: false)
                }
                group = found
            }
            guard old.group?.id != group?.id else { return }
            let title = group.map { "Couldn't move \(name) to \($0.displayName)" } ?? "Couldn't remove \(name) from its group"
            try await attempt(title) { try await backend.place(old, in: group) }

        case let .moveToNewGroup(groupName):
            try await attempt("Couldn't make a group for \(name)") {
                try await backend.moveToNewGroup(old, name: Self.groupName(groupName), color: Self.nextGroupColor(backend, on: old.macID))
            }

        case let .move(move):
            try await self.move(old, move, backend, creator)

        case let .sort(sort):
            let key: WorkspaceSortKey = switch sort {
            case .name: .name
            case .lastUsed: .lastUsed
            case .directory: .directory
            }
            // Every container of the Mac's sidebar sorted in place, one row at a time, as the
            // Mac's own sort moves them.
            let plans = creator.containers(on: old.macID).map { ($0, key.sorted($0)) }.filter { $0.0.map(\.id) != $0.1.map(\.id) }
            try await attempt("Couldn't sort the workspaces") {
                for (order, sorted) in plans {
                    for step in WorkspaceSortKey.steps(from: order, to: sorted) {
                        try await backend.place(step.workspace, next: step.anchor, after: step.after)
                    }
                }
            }

        case .merge:
            throw UserFacingError.notAvailableYet("Merging workspaces")

        case let .duplicate(withBrowserTabs):
            guard creator.canDuplicate(old) else { throw UserFacingError.notAvailableYet("Duplicating this workspace") }
            try await attempt("Couldn't duplicate \(name)") { _ = try await backend.duplicate(old, browsers: withBrowserTabs) }

        case let .close(many):
            let kind: WorkspaceBulkClose = switch many {
            case .others: .others
            case .othersInGroup: .othersInGroup
            case .below: .below
            case .above: .above
            case .all: .all
            }
            // The Mac's rows in its sidebar order; the old rule picks which close (never Home).
            for target in kind.targets(of: old, in: sidebarOrder(on: old.macID)) {
                try await close(WorkspaceMapping.id(target))
            }
        }
    }

    func apply(_ edit: WorkspaceGroupEdit, on macID: Mac.ID) async throws(UserFacingError) {
        guard let backend, backend.canArrange(on: macID) else { throw UserFacingError.macNotConnected }
        let groups = backend.groups(on: macID)
        func group(_ id: WorkspaceGroup.ID) throws(UserFacingError) -> MacWorkspaceGroup {
            guard let found = groups.first(where: { $0.id == id }) else {
                throw UserFacingError(title: "That group is gone", isRetryable: false)
            }
            return found
        }
        func fold(_ changes: [(MacWorkspaceGroup, Bool)]) async throws(UserFacingError) {
            for (group, collapsed) in changes where group.isCollapsed != collapsed {
                try await attempt(collapsed ? "Couldn't collapse \(group.displayName)" : "Couldn't expand \(group.displayName)") {
                    try await backend.updateGroup(group, on: macID, name: nil, color: nil, collapsed: collapsed)
                }
            }
        }
        switch edit {
        case let .create(name):
            try await attempt("Couldn't make the group") {
                _ = try await backend.createGroup(named: Self.groupName(name), color: Self.nextGroupColor(backend, on: macID), on: macID)
            }

        case let .rename(id, to: name):
            let group = try group(id)
            let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, title != group.name else { return }
            try await attempt("Couldn't rename \(group.displayName)") {
                try await backend.updateGroup(group, on: macID, name: title, color: nil, collapsed: nil)
            }

        case let .setColor(id, colorName):
            let group = try group(id)
            guard let color = WorkspaceColor(rawValue: colorName.lowercased()) else {
                throw UserFacingError(title: "That color can't be used", isRetryable: false)
            }
            guard group.color != color.rawValue else { return }
            try await attempt("Couldn't change the color of \(group.displayName)") {
                try await backend.updateGroup(group, on: macID, name: nil, color: color, collapsed: nil)
            }

        case let .setCollapsed(id, collapsed):
            try await fold([(try group(id), collapsed)])

        case let .collapseOthers(id):
            // Every other group folds and this one opens.
            let kept = try group(id)
            try await fold(groups.map { ($0, $0.id != kept.id) })

        case .collapseAll:
            try await fold(groups.map { ($0, true) })

        case .expandAll:
            try await fold(groups.map { ($0, false) })

        case .clearAllColors:
            // The workspaces' colors: a phone may set a group only to one of the Mac's nine
            // colors, never to none.
            try await clearColors(on: macID)

        case .duplicate:
            throw UserFacingError.notAvailableYet("Duplicating a group")

        case let .ungroup(id), let .delete(id):
            // The group goes; its workspaces stay open, ungrouped.
            let group = try group(id)
            try await attempt("Couldn't delete \(group.displayName)") { try await backend.deleteGroup(group, on: macID) }

        case let .closeAll(in: id):
            try await closeGroups([try group(id)], on: macID, backend)

        case let .closeOthers(id):
            let kept = try group(id)
            try await closeGroups(groups.filter { $0.id != kept.id }, on: macID, backend)
        }
    }

    // MARK: Parts

    /// One row's own value: shown at once, put back if the Mac refuses.
    private func change(
        _ old: OldWorkspace, _ title: String, _ optimistic: (inout OldWorkspace) -> Void,
        send: @MainActor () async throws -> Void
    ) async throws(UserFacingError) {
        let previous = store.updateWorkspace(old.id, optimistic)
        do {
            try await send()
        } catch {
            if let previous { store.updateWorkspace(previous.id) { $0 = previous } }
            throw UserFacingError(title: title, message: Self.words(error))
        }
    }

    /// A change the Mac's next list shows: nothing is drawn ahead of it.
    private func attempt(_ title: String, _ send: @MainActor () async throws -> Void) async throws(UserFacingError) {
        do {
            try await send()
        } catch {
            throw UserFacingError(title: title, message: Self.words(error))
        }
    }

    private func setColor(_ old: OldWorkspace, _ color: WorkspaceColor?, _ backend: MultiMacWorkspaceBackend) async throws(UserFacingError) {
        try await change(old, "Couldn't change the color of \(old.title)") { $0.colorHex = color?.rawValue } send: {
            try await backend.setColor(old, color)
        }
    }

    /// Remove All Workspace Colors: every colored workspace of the Mac, each as its own reset.
    private func clearColors(on macID: String) async throws(UserFacingError) {
        guard let backend, let creator else { throw UserFacingError.macNotConnected }
        for workspace in store.workspaces where workspace.macID == macID && workspace.colorHex != nil && creator.canArrange(workspace) {
            try await setColor(workspace, nil, backend)
        }
    }

    private func move(
        _ old: OldWorkspace, _ move: WorkspaceEdit.Move, _ backend: MultiMacWorkspaceBackend, _ creator: WorkspaceCreator
    ) async throws(UserFacingError) {
        let title = "Couldn't move \(old.title)"
        // The rows the workspace moves among: its group's, else the Mac's loose rows, in the
        // Mac's order. Empty for a pinned row (the Mac orders its pinned tiles itself).
        let order = creator.container(of: old)
        switch move {
        case .up, .down:
            let offset = move == .up ? -1 : 1
            guard let place = order.firstIndex(where: { $0.id == old.id }), order.indices.contains(place + offset) else { return }
            try await attempt(title) { try await backend.move(old, by: offset, among: order) }
        case .top, .bottom:
            let edge: WorkspaceEdge = move == .top ? .top : .bottom
            guard let target = edge.anchor(of: old, in: order) else { return }
            try await attempt(title) { try await backend.place(old, next: target.anchor, after: target.after) }
        case let .above(id), let .below(id):
            guard let other = find(id), other.macID == old.macID, other.id != old.id else {
                throw UserFacingError(title: title, message: "That workspace is gone.", isRetryable: false)
            }
            var after = false
            if case .below = move { after = true }
            try await attempt(title) { try await backend.place(old, next: other, after: after) }
        }
    }

    /// Close Workspaces in Group / Close Other Groups, as the Mac does it: a pinned group stays,
    /// empty; any other group goes; then each of its workspaces closes.
    private func closeGroups(_ groups: [MacWorkspaceGroup], on macID: String, _ backend: MultiMacWorkspaceBackend) async throws(UserFacingError) {
        let ids = Set(groups.map(\.id))
        let members = store.workspaces.filter { $0.macID == macID && !$0.isHome && ($0.group.map { ids.contains($0.id) } ?? false) }
        for group in groups where group.isPinned != true {
            try await attempt("Couldn't close \(group.displayName)") { try await backend.deleteGroup(group, on: macID) }
        }
        for member in members { try await close(WorkspaceMapping.id(member)) }
    }

    /// One Mac's workspaces in its sidebar order (the most recent first where it gives none).
    private func sidebarOrder(on macID: String) -> [OldWorkspace] {
        store.workspaces.filter { $0.macID == macID }.sorted { a, b in
            if a.sidebarIndex != b.sidebarIndex { return (a.sidebarIndex ?? .max) < (b.sidebarIndex ?? .max) }
            return WorkspaceMapping.newestFirst(a, b)
        }
    }

    /// The name a new group gets: what was typed, else the Mac's "New Group".
    private static func groupName(_ typed: String) -> String {
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "New Group" : name
    }

    /// The first of the Mac's nine colors no group of the Mac uses yet.
    private static func nextGroupColor(_ backend: MultiMacWorkspaceBackend, on macID: String) -> WorkspaceColor {
        let used = Set(backend.groups(on: macID).compactMap(\.color))
        return WorkspaceColor.allCases.first { !used.contains($0.rawValue) } ?? .grey
    }
}
