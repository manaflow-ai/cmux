import Foundation

/// Where a row dragged in the Workspaces list was dropped, named by what the list showed around
/// the gap (cmux-next-ios/docs/workspace-drag-reorder.md). The Mac's own reducer turns it into
/// its place (`cmux-mobile-workspaces-list` `row_drop`); the list only says what it showed.
public struct WorkspaceDropGap: Equatable, Sendable {
    /// A row next to the gap.
    public enum Neighbor: Equatable, Sendable {
        /// A workspace's row (its id).
        case workspace(String)
        /// A group's header; `open` when its members show under it.
        case group(String, open: Bool)
    }

    public var above: Neighbor?
    public var below: Neighbor?
    /// The finger is in the upper half of a gap that closes a group: the row joins that group.
    public var inner: Bool
    /// The finger is on the middle of this group's header: into the group, at its end.
    public var into: String?

    public init(above: Neighbor? = nil, below: Neighbor? = nil, inner: Bool = false, into: String? = nil) {
        self.above = above
        self.below = below
        self.inner = inner
        self.into = into
    }

    /// Whether the gap is the dragged row's own place: right under it or right over it.
    public func isOwnPlace(of workspaceID: String) -> Bool {
        into == nil && (above == .workspace(workspaceID) || below == .workspace(workspaceID))
    }

    /// One Mac's unpinned rows in its order once `dragged` is dropped here, each with the group it
    /// sits in: the phone's own arrangement of a drop, for a Mac without the sidebar document and
    /// mock mode. `rows` are the Mac's unpinned rows in its order (group members in their run);
    /// nil when the gap names no row of them.
    public func arranged(_ dragged: Workspace, in rows: [Workspace], groups: [MacWorkspaceGroup]) -> [Workspace]? {
        var order = rows.filter { $0.id != dragged.id }
        func group(_ id: String) -> MacWorkspaceGroup? {
            groups.first { $0.id == id } ?? rows.lazy.compactMap(\.group).first { $0.id == id }
        }
        func lastMember(_ id: String) -> Int? { order.lastIndex { $0.group?.id == id } }
        func firstMember(_ id: String) -> Int? { order.firstIndex { $0.group?.id == id } }
        func position(_ id: String) -> Int? { order.firstIndex { $0.id == id } }
        var moved = dragged
        let at: Int
        if let into, let target = group(into) {
            moved.group = target
            at = lastMember(into).map { $0 + 1 } ?? order.endIndex
        } else {
            switch (above, below) {
            case (.group(let id, open: true)?, _):
                moved.group = group(id)
                at = firstMember(id) ?? (below.flatMap { if case .workspace(let next) = $0 { position(next) } else { nil } } ?? order.endIndex)
            case (.group(let id, open: false)?, _):
                moved.group = nil
                at = lastMember(id).map { $0 + 1 } ?? order.endIndex
            case (.workspace(let id)?, let next):
                guard let row = position(id) else { return nil }
                let joins: Bool
                switch next {
                case .workspace(let nextID)?: joins = inner || order.first { $0.id == nextID }?.group?.id == order[row].group?.id
                case .group?: joins = inner || order[row].group == nil
                case nil: joins = inner || order[row].group == nil
                }
                moved.group = joins ? order[row].group : nil
                at = joins ? row + 1 : (order[row].group.flatMap { lastMember($0.id) }.map { $0 + 1 } ?? row + 1)
            case (nil, .workspace(let id)?):
                guard let row = position(id) else { return nil }
                moved.group = order[row].group
                at = row
            case (nil, .group(let id, _)?):
                moved.group = nil
                at = firstMember(id) ?? 0
            case (nil, nil):
                return nil
            }
        }
        order.insert(moved, at: min(max(at, 0), order.endIndex))
        return order
    }
}

/// A drop the Mac's list does not take, with the words the phone shows.
public struct WorkspaceDropRefusal: Error, Equatable, Sendable {
    public var code: String

    public init(code: String) { self.code = code }

    /// The refusal for `workspace`: a drag never pins or unpins, so a pinned row stays in Pinned
    /// and any other row never lands at the Pinned band's top level (over a pinned group).
    public func message(for workspace: Workspace) -> String {
        guard code == "pinned" else { return message }
        if !workspace.isPinned { return "Only pinned workspaces go in Pinned. Pin it to move it there." }
        return message
    }

    /// The reducer's refusal codes (`pinned`, `cross_machine`, ...) in the Mac's words.
    public var message: String {
        switch code {
        case "pinned": "Pinned workspaces stay in Pinned. Unpin it to move it into the list."
        case "cross_machine": "A workspace stays with its own Mac."
        case "unknown_item", "no_neighbor": "The Mac's list changed during the drag."
        default: "The Mac didn't take this move."
        }
    }
}

/// Drag to reorder on a Mac: the backend plans the drop on the Mac's own order and sends it
/// (`LiveWorkspaceArrangement`). One that `showsDrops` shows the Mac's order with the drop at once
/// and puts it back on a refusal; for any other the phone arranges the drop itself first.
@MainActor
public protocol WorkspaceDropBackend: AnyObject {
    /// Whether rows of `macID` can be dragged now (linked, and its order is known).
    func canDrop(on macID: String) -> Bool
    /// Whether the backend draws the drop itself (the Mac's sidebar document).
    func showsDrops(on macID: String) -> Bool
    /// Drops `workspace` at `gap`. `arranged`: the Mac's unpinned rows as the phone arranged them
    /// (nil when the backend shows drops). False when nothing was sent (already in place).
    func drop(_ workspace: Workspace, at gap: WorkspaceDropGap, arranged: [Workspace]?) async throws -> Bool
    /// The Mac's refusal code for `workspace` dropped at `gap`, planned as `drop` plans it, or nil
    /// when it would be taken (or the backend cannot tell before sending).
    func refusal(_ workspace: Workspace, at gap: WorkspaceDropGap) -> String?
}

public extension WorkspaceDropBackend {
    func refusal(_ workspace: Workspace, at gap: WorkspaceDropGap) -> String? { nil }
}

extension WorkspaceCreator {
    var dropper: (any WorkspaceDropBackend)? { backend as? any WorkspaceDropBackend }

    /// Whether `workspace`'s row lifts into a drag (its Mac takes moves now; Home and rows still
    /// being made never do).
    public func canDrag(_ workspace: Workspace) -> Bool {
        guard !workspace.isHome, canArrange(workspace), let dropper else { return false }
        return dropper.canDrop(on: workspace.macID)
    }

    /// Whether the Mac would refuse `workspace` dropped at `gap` (its `pinned`, `cross_machine`
    /// and archived-group rules): the list shows no line there and the drop does nothing, as on
    /// the Mac, instead of a refusal after the drop.
    public func refusesDrop(_ workspace: Workspace, at gap: WorkspaceDropGap) -> Bool {
        guard let dropper, !gap.isOwnPlace(of: workspace.id) else { return false }
        return dropper.refusal(workspace, at: gap) != nil
    }

    /// One Mac's unpinned rows in its order (group members in their run), as the list draws them.
    func unpinnedRows(on macID: String) -> [Workspace] {
        store.workspaces.filter { $0.macID == macID && !$0.isPinned && !$0.isHome }
            .enumerated().sorted { ($0.element.sidebarIndex ?? .max, $0.offset) < ($1.element.sidebarIndex ?? .max, $1.offset) }
            .map(\.element)
    }

    /// Drag to reorder: `workspace` dropped at `gap`. The list already shows it there; the Mac's
    /// order with it shows at once and the Mac's answer settles it. A refusal puts it back and
    /// says why.
    /// `answered`: true once the Mac took it, false when it was refused, could not be sent or
    /// moved nothing (the row is back where it was).
    public func drop(_ workspace: Workspace, at gap: WorkspaceDropGap, answered: (@MainActor (Bool) -> Void)? = nil) {
        guard canDrag(workspace), !gap.isOwnPlace(of: workspace.id), let dropper else {
            answered?(false)
            return
        }
        var old: [Workspace] = []
        var arranged: [Workspace]?
        if !dropper.showsDrops(on: workspace.macID), !workspace.isPinned {
            let rows = unpinnedRows(on: workspace.macID)
            guard let order = gap.arranged(workspace, in: rows, groups: []) else {
                answered?(false)
                return
            }
            arranged = order
            // The places the rows had, given in the new order; the dropped row takes its group.
            let places = rows.enumerated().map { $1.sidebarIndex ?? $0 }.sorted()
            for (row, place) in zip(order, places) {
                let was = store.updateWorkspace(row.id) {
                    $0.sidebarIndex = place
                    if row.id == workspace.id { $0.group = row.group }
                }
                if let was { old.append(was) }
            }
        }
        track(workspace.id) { [weak self] in
            do {
                // False: nothing to move (the Mac's order already has it there); the row goes back.
                let moved = try await dropper.drop(workspace, at: gap, arranged: arranged)
                if !moved {
                    for row in old { self?.store.updateWorkspace(row.id) { ($0.sidebarIndex, $0.group) = (row.sidebarIndex, row.group) } }
                }
                answered?(moved)
            } catch {
                for row in old { self?.store.updateWorkspace(row.id) { ($0.sidebarIndex, $0.group) = (row.sidebarIndex, row.group) } }
                let message = (error as? WorkspaceDropRefusal)?.message(for: workspace) ?? Self.message(error)
                self?.onManageFailure?(workspace, "Couldn't move \(workspace.title)", message)
                answered?(false)
            }
        }
    }
}

#if DEBUG
/// Mock mode: the phone arranges the drop, accepted after the mock latency; a workspace whose
/// title starts with "Refuse" is refused, so a UI test sees the row go back.
extension MockWorkspaceCreationBackend: WorkspaceDropBackend {
    public func canDrop(on macID: String) -> Bool { true }
    public func showsDrops(on macID: String) -> Bool { false }

    public func drop(_ workspace: Workspace, at gap: WorkspaceDropGap, arranged: [Workspace]?) async throws -> Bool {
        try await rename(workspace, to: workspace.title)
        if workspace.title.hasPrefix("Refuse") { throw WorkspaceDropRefusal(code: "refused") }
        return true
    }
}
#endif
