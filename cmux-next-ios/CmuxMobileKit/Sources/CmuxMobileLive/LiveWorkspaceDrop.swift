import CmuxMobileModel
import Foundation

/// Drag to reorder on the linked Mac (cmux-next-ios/docs/workspace-drag-reorder.md;
/// cmux-next-ios/SECURITY.md "Workspace pins, order and Clear All Notifications": the same
/// commands the Mac's own sidebar drag sends).
///
/// With the Mac's sidebar document: the drop is planned by the Mac's own reducer on the document
/// held, with the phone's drops still waiting replayed first (`RowDrops`); the document as it will
/// be is drawn at once; the ops go as one `sidebar.apply`, the Mac's drag's change. Its answer is
/// settled by the document read after it; a refusal or a lost link redraws the Mac's own document
/// with the other waiting drops, and the row slides back.
///
/// Without the document (an older Mac): the phone arranged the drop (`arranged`); a row that
/// changes group goes with `workspace.place`, then next to its new neighbour with `place`, as
/// Move to Group and Move Workspace Above / Below do.
extension LiveWorkspaceCreationBackend: WorkspaceDropBackend {
    public func canDrop(on macID: String) -> Bool {
        canArrange(on: macID) && macID == sync.macID && sync.arrangement != nil
    }

    public func showsDrops(on macID: String) -> Bool {
        macID == sync.macID && sync.arrangement?.documentItems != nil && sync.rowDrops.macDocument != nil
    }

    public func drop(_ workspace: Workspace, at gap: WorkspaceDropGap, arranged: [Workspace]?) async throws -> Bool {
        let client = try daemonClient(workspace.macID)
        guard showsDrops(on: workspace.macID) else { return try await placeArranged(workspace, gap: gap, arranged: arranged) }
        guard let request = dropRequest(workspace, gap) else { throw WorkspaceDropRefusal(code: "unknown_item") }
        let key = "cmux-next-ios-drop-\(UUID().uuidString.lowercased())"
        // Planned here, on the main actor, so a second drop made before this one's answer plans on
        // the list that shows this one.
        switch sync.rowDrops.plan(request, key: key) {
        case .unchanged:
            return false
        case .refused(let code):
            throw WorkspaceDropRefusal(code: code)
        case .move(let opsData, let document):
            guard let ops = try? JSONSerialization.jsonObject(with: opsData) as? [Any] else {
                throw WorkspaceDropRefusal(code: "unreadable")
            }
            sync.rowDrops.add(RowDrops.Drop(key: key, ops: opsData))
            await sync.showRowDrops(document)
            do {
                try await resource(client, "sidebar.apply", ["ops": ops], key: key)
            } catch {
                // Refused, or the link went: the Mac's own document again, with the other drops.
                sync.rowDrops.forget([key])
                await sync.showRowDrops()
                throw error
            }
            sync.rowDrops.answer(key)
            sync.invalidateArrangement()
            _ = try? await sync.listNow()
            return true
        }
    }

    public func refusal(_ workspace: Workspace, at gap: WorkspaceDropGap) -> String? {
        guard showsDrops(on: workspace.macID), let request = dropRequest(workspace, gap) else { return nil }
        if case .refused(let code) = sync.rowDrops.plan(request, key: "cmux-next-ios-drop-check") { return code }
        return nil
    }

    /// The gap as `row_drop::DropRequest` JSON: the document items of the dragged row and of the
    /// rows around the gap. Nil when the dragged row has no item.
    func dropRequest(_ workspace: Workspace, _ gap: WorkspaceDropGap) -> Data? {
        guard let item = documentItem(of: workspace) else { return nil }
        func neighbor(_ neighbor: WorkspaceDropGap.Neighbor?) -> [String: Any]? {
            switch neighbor {
            case .workspace(let id)?:
                guard let row = sync.tree?.workspaces.first(where: { $0.id == id }), let item = documentItem(of: row) else {
                    // A row the Mac no longer lists: the plan places by the other neighbour.
                    return ["id": "gone:\(id)"]
                }
                return ["id": item]
            case .group(let id, let open)?:
                return ["id": id, "header": true, "open": open]
            case nil:
                return nil
            }
        }
        var request: [String: Any] = ["item": item, "inner": gap.inner]
        if let above = neighbor(gap.above) { request["above"] = above }
        if let below = neighbor(gap.below) { request["below"] = below }
        if let into = gap.into { request["into"] = into }
        return try? JSONSerialization.data(withJSONObject: request)
    }

    /// An older Mac: the row into its new group first (when it changed), then next to its new
    /// neighbour in that container.
    private func placeArranged(_ workspace: Workspace, gap: WorkspaceDropGap, arranged: [Workspace]?) async throws -> Bool {
        if workspace.isPinned {
            // Pinned: next to the row above, else before the row below.
            let pinned = sync.tree?.workspaces ?? []
            if case .workspace(let id)? = gap.above, let anchor = pinned.first(where: { $0.id == id }) {
                try await place(workspace, next: anchor, after: true)
            } else if case .workspace(let id)? = gap.below, let anchor = pinned.first(where: { $0.id == id }) {
                try await place(workspace, next: anchor, after: false)
            } else {
                throw WorkspaceDropRefusal(code: "no_neighbor")
            }
            return true
        }
        guard let arranged, let at = arranged.firstIndex(where: { $0.id == workspace.id }) else {
            throw WorkspaceDropRefusal(code: "no_neighbor")
        }
        let moved = arranged[at]
        if moved.group?.id != workspace.group?.id { try await place(workspace, in: moved.group) }
        let container = arranged.filter { $0.group?.id == moved.group?.id }
        guard let inside = container.firstIndex(where: { $0.id == workspace.id }) else { return false }
        if inside > 0 {
            try await place(moved, next: container[inside - 1], after: true)
        } else if container.count > 1 {
            try await place(moved, next: container[1], after: false)
        }
        return true
    }
}

#if os(iOS)
extension MultiMacWorkspaceBackend: WorkspaceDropBackend {
    public func canDrop(on macID: String) -> Bool { linked(macID)?.canDrop(on: macID) ?? false }
    public func showsDrops(on macID: String) -> Bool { linked(macID)?.showsDrops(on: macID) ?? false }
    public func refusal(_ workspace: Workspace, at gap: WorkspaceDropGap) -> String? {
        linked(workspace.macID)?.refusal(workspace, at: gap)
    }
    public func drop(_ workspace: Workspace, at gap: WorkspaceDropGap, arranged: [Workspace]?) async throws -> Bool {
        guard let backend = linked(workspace.macID) else { throw WorkspaceCreationError("Not connected") }
        return try await backend.drop(workspace, at: gap, arranged: arranged)
    }
}
#endif
