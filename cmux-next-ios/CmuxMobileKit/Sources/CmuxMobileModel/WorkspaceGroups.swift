import Foundation

/// One of the Mac's workspace groups: a personal sidebar group of the person
/// (`list-personal.groups`, cmux-next `WorkspaceGroupSnapshot`).
public struct MacWorkspaceGroup: Identifiable, Hashable, Sendable, Codable {
    public var id: String
    public var name: String
    /// A palette name (`WorkspaceColor`), `#RRGGBB` or `none` (`noColor`); nil for none.
    public var color: String?
    public var isCollapsed: Bool
    /// The group's place among the groups.
    public var index: Int
    /// The personal row the group shows right before (`top_index`); nil after every loose workspace.
    public var topIndex: Int?
    /// The room the group belongs to (`profile`).
    public var room: String?
    /// A pinned (saved) group stays, folded, when its workspaces close (`pinned`); nil from an
    /// older Mac or an older cache.
    public var isPinned: Bool?
    /// Archived in the Mac's sidebar document (the group's own mark or a parent's): the Mac draws
    /// its header dimmed. Nil from a Mac without the document or an older cache.
    public var isArchived: Bool?

    public init(id: String, name: String, color: String? = nil, isCollapsed: Bool = false, index: Int = 0,
                topIndex: Int? = nil, room: String? = nil, isPinned: Bool? = nil, isArchived: Bool? = nil) {
        self.id = id
        self.name = name
        self.color = color
        self.isCollapsed = isCollapsed
        self.index = index
        self.topIndex = topIndex
        self.room = room
        self.isPinned = isPinned
        self.isArchived = isArchived
    }

    /// The name, else "Unnamed Group" (the Mac's `unnamedGroup`).
    public var displayName: String {
        name.trimmingCharacters(in: .whitespaces).isEmpty ? "Unnamed Group" : name
    }

    /// The Mac's name for a group made without one (`SidebarGroup.named`).
    public static let newGroupName = "New Group"

    /// The Mac's wire form of a group with no color (`GroupTint.none`, its No Color swatch).
    public static let noColor = "none"

    /// Whether the group shows a color (a palette name or `#RRGGBB`).
    public var hasColor: Bool { color.map { !$0.isEmpty && $0 != Self.noColor } ?? false }

    /// The Mac's next group color (`GroupColor.automatic`): the first of its
    /// automatic order no group uses, never blue or grey; grey when all are used.
    public static func nextColor(used: Set<String>) -> WorkspaceColor {
        let order: [WorkspaceColor] = [.red, .green, .yellow, .purple, .cyan, .orange, .pink]
        return order.first { !used.contains($0.rawValue) } ?? .grey
    }
}

extension SidebarArrangement {
    /// A room (`list-personal.profiles[]`): its order and the sessions it follows.
    public struct Room: Equatable, Sendable {
        public var id: String
        public var index: Int
        public var follows: [String]

        public init(id: String, index: Int, follows: [String] = []) {
            self.id = id
            self.index = index
            self.follows = follows
        }
    }

    /// A workspace pinned to one room (`list-personal.pins[]`).
    public struct RoomPin: Equatable, Sendable {
        public var session: String
        public var key: String
        public var room: String

        public init(session: String, key: String, room: String) {
            self.session = session
            self.key = key
            self.room = room
        }
    }

    /// The room every Mac has (`DEFAULT_PROFILE_ID`).
    public static let defaultRoom = "default"

    private static func personalData(_ reply: [String: Any]) -> [String: Any] {
        reply["data"] as? [String: Any] ?? reply
    }

    /// Parses `list-personal.groups`.
    public static func groups(personal reply: [String: Any]) -> [MacWorkspaceGroup] {
        (personalData(reply)["groups"] as? [[String: Any]] ?? []).compactMap { group in
            guard let id = group["id"] as? String else { return nil }
            return MacWorkspaceGroup(id: id, name: group["name"] as? String ?? "", color: group["color"] as? String,
                                     isCollapsed: group["collapsed"] as? Bool ?? false, index: group["index"] as? Int ?? 0,
                                     topIndex: group["top_index"] as? Int, room: group["profile"] as? String,
                                     isPinned: group["pinned"] as? Bool)
        }
    }

    /// Parses `list-personal.profiles`.
    public static func rooms(personal reply: [String: Any]) -> [Room] {
        (personalData(reply)["profiles"] as? [[String: Any]] ?? []).compactMap { room in
            guard let id = room["id"] as? String else { return nil }
            return Room(id: id, index: room["index"] as? Int ?? 0, follows: room["follows"] as? [String] ?? [])
        }
    }

    /// Parses `list-personal.pins`.
    public static func roomPins(personal reply: [String: Any]) -> [RoomPin] {
        (personalData(reply)["pins"] as? [[String: Any]] ?? []).compactMap { pin in
            guard let session = pin["session_id"] as? String, let key = pin["workspace_key"] as? String,
                  let room = pin["profile"] as? String else { return nil }
            return RoomPin(session: session, key: key, room: room)
        }
    }

    /// The groups whose workspaces are all of session `registryID` (or that are
    /// empty), in the Mac's group order: the groups a phone may change and move
    /// this Mac's workspaces into (a Mac group holds one machine's workspaces).
    public func ownGroups(registryID: String) -> [MacWorkspaceGroup] {
        let others = Set((rows ?? []).filter { $0.session != registryID }.compactMap(\.group))
        return groups.filter { !others.contains($0.id) }.sorted { $0.index < $1.index }
    }

    /// The room a new group for workspace `key` goes to, as the Mac's window
    /// that shows it: the room it is pinned to, else the first room (in room
    /// order) that follows this session, else the default room.
    public func room(forWorkspace key: String, registryID: String) -> String {
        if let pin = roomPins.first(where: { $0.session == registryID && $0.key == key }) { return pin.room }
        return rooms.sorted { $0.index < $1.index }.first { $0.follows.contains(registryID) }?.id ?? Self.defaultRoom
    }

    /// The Mac's mixed sidebar order with groups (cmux-next
    /// `PersonalSidebar.mixedSections`): walk every personal row by place;
    /// before row i come the groups whose `top_index` is i (members in personal
    /// order), then row i when it is loose. Workspaces without a row follow,
    /// then the groups placed after every row. Each workspace gets its place
    /// in that order and its group.
    func applyGroups(to workspaces: inout [Workspace], registryID: String) {
        let ordered = (rows ?? []).sorted { $0.index < $1.index }
        let byID = Dictionary(groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let mine = ordered.filter { $0.session == registryID }
        let groupOf: [String: String] = Dictionary(
            mine.compactMap { row in row.group.flatMap { byID[$0] != nil ? (row.key, $0) : nil } }, uniquingKeysWith: { first, _ in first })
        let sortedGroups = groups.sorted { $0.index < $1.index }
        var sequence: [String] = []
        func emit(_ group: MacWorkspaceGroup) {
            sequence += mine.filter { groupOf[$0.key] == group.id }.map(\.key)
        }
        for (index, row) in ordered.enumerated() {
            for group in sortedGroups where group.topIndex == index { emit(group) }
            if row.session == registryID, groupOf[row.key] == nil { sequence.append(row.key) }
        }
        let rowed = Set(mine.map(\.key))
        sequence += workspaces.map(\.id).filter { !rowed.contains($0) }
        for group in sortedGroups where group.topIndex.map({ $0 >= ordered.count }) ?? true { emit(group) }
        let position = Dictionary(sequence.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        for i in workspaces.indices {
            let id = workspaces[i].id
            workspaces[i].sidebarIndex = position[id] ?? sequence.count + i
            workspaces[i].group = groupOf[id].flatMap { byID[$0] }
        }
    }
}

/// Group edits this phone made that the Mac's list has not shown back yet. A group's fold is
/// not one: it is this phone's own and never goes to the Mac (`WorkspaceGroupFolds`).
///
/// The phone shows a group change at once and sends it to the Mac. Until the
/// Mac's list carries it, a tree refresh (a terminal title, an agent event, a
/// notification) can publish the group as it was: the list's arrangement is
/// cached and only re-read after the Mac answers. Without this a collapsed
/// group opened again by itself, and a second tap seemed to be needed
/// ("disclosure groups not being properly closable"). An edit holds its
/// members' group over refreshes while it is in flight, and after the Mac's
/// yes until a refresh shows it or `confirmWindow` passes; then the Mac's
/// state wins again (another device may change it). Only the latest edit of
/// a workspace counts: a refused earlier tap does not undo a later one, and a
/// refused latest tap goes back to what the Mac holds, not to an earlier tap
/// the Mac never took.
struct PendingGroupEdits: Sendable {
    /// How long an answered edit outlasts refreshes that do not show it.
    static let confirmWindow: TimeInterval = 10
    /// An edit the Mac never answered gives way after this long.
    static let unansweredWindow: TimeInterval = 30

    private struct Edit: Sendable {
        var group: MacWorkspaceGroup?
        var generation: Int
        /// When its request left for the Mac (nil: queued behind earlier ones).
        var sentAt: Date?
        var answeredAt: Date?
        /// False: the edit only marks the latest one (a new group, which
        /// the Mac names with its own id); refreshes show the Mac's group.
        var holds: Bool
        /// The group the Mac holds for the workspace as far as this phone knows: an earlier edit's
        /// group the Mac accepted, or the group shown before an earlier edit it refused. A refusal
        /// of this edit puts it back. None: no earlier edit of this run has been answered yet, so
        /// the group shown before this edit is the Mac's (the rows `refused` is given).
        var mac: MacWorkspaceGroup?? = .none
    }

    /// An edit not answered yet: its group and whether it holds. The Mac's yes to an earlier edit
    /// tells a later edit of the same workspace what the Mac holds now.
    private struct Unanswered: Sendable {
        var group: MacWorkspaceGroup?
        var holds: Bool
    }

    private var edits: [String: Edit] = [:]
    private var unanswered: [Int: Unanswered] = [:]
    private var generation = 0

    var isEmpty: Bool { edits.isEmpty }

    /// The workspaces now show `group` (nil: no group); returns the edit's
    /// generation. It replaces any earlier edit of those workspaces.
    mutating func begin(_ workspaceIDs: [String], group: MacWorkspaceGroup?, holds: Bool = true) -> Int {
        generation += 1
        unanswered[generation] = Unanswered(group: group, holds: holds)
        for id in workspaceIDs {
            // What the Mac holds carries over from the edit this one replaces: its group once the
            // Mac accepted it, else what that edit knew.
            var mac: MacWorkspaceGroup?? = .none
            if let earlier = edits[id] { mac = earlier.answeredAt != nil ? .some(earlier.group) : earlier.mac }
            edits[id] = Edit(group: group, generation: generation, holds: holds, mac: mac)
        }
        return generation
    }

    /// The edit's request left for the Mac (after the Mac's earlier group
    /// requests): the unanswered window counts from here.
    mutating func sent(_ workspaceIDs: [String], generation: Int, at date: Date) {
        for id in workspaceIDs where edits[id]?.generation == generation { edits[id]?.sentAt = date }
    }

    /// The Mac accepted the edit: refreshes keep it until one shows it (a
    /// non-holding edit is done).
    mutating func answered(_ workspaceIDs: [String], generation: Int, at date: Date) {
        let accepted = unanswered.removeValue(forKey: generation)
        for id in workspaceIDs {
            guard var edit = edits[id] else { continue }
            if edit.generation > generation {
                // An earlier tap's yes: the Mac holds its group now, whatever the later tap's
                // answer. A new group the Mac named itself is not known by its group here.
                if let accepted {
                    edit.mac = accepted.holds ? .some(accepted.group) : .none
                    edits[id] = edit
                }
                continue
            }
            guard edit.generation == generation else { continue }
            if edit.holds { edits[id]?.answeredAt = date } else { edits[id] = nil }
        }
    }

    /// Forgets every edit (sign-in); generations keep counting, so a request
    /// from before never matches a later edit.
    mutating func removeAll() {
        edits.removeAll()
        unanswered.removeAll()
    }

    /// The Mac refused the edit. `old` are its workspaces as they showed just before it; returns
    /// those it was still the latest edit of (to roll back), each with the group the Mac holds:
    /// an earlier edit's group it accepted, or the group from before this run of quick taps,
    /// never an earlier tap it refused too (eight quick folder taps, all refused when their
    /// channel closed, left the folder as the seventh tap had it, closed, while the Mac had it
    /// open; 2026-11-28).
    mutating func refused(_ old: [Workspace], generation: Int) -> [String: MacWorkspaceGroup?] {
        unanswered[generation] = nil
        var back: [String: MacWorkspaceGroup?] = [:]
        for row in old {
            guard var edit = edits[row.id] else { continue }
            if edit.generation > generation {
                // An earlier tap refused: the Mac still holds what showed before it, unless an
                // answer before it already said what the Mac holds.
                if case .none = edit.mac {
                    edit.mac = .some(row.group)
                    edits[row.id] = edit
                }
                continue
            }
            guard edit.generation == generation else { continue }
            edits[row.id] = nil
            // `updateValue`, not a subscript write: a nil group (no group) is a value to go back to.
            back.updateValue(edit.mac ?? row.group, forKey: row.id)
        }
        return back
    }

    /// One Mac's refreshed rows, with the edits they do not show yet.
    mutating func apply(to rows: inout [Workspace], now: Date) {
        guard !edits.isEmpty else { return }
        for index in rows.indices {
            let id = rows[index].id
            guard let edit = edits[id] else { continue }
            let incoming = rows[index].group
            guard edit.holds else { continue }
            let expired = edit.answeredAt.map { now.timeIntervalSince($0) > Self.confirmWindow }
                ?? edit.sentAt.map { now.timeIntervalSince($0) > Self.unansweredWindow } ?? false
            if expired || (edit.answeredAt != nil && Self.shows(incoming, edit.group)) {
                edits[id] = nil
                continue
            }
            rows[index].group = Self.merged(incoming, edit.group)
        }
    }

    /// The Mac's group carries the edit (its place among groups may differ).
    static func shows(_ incoming: MacWorkspaceGroup?, _ expected: MacWorkspaceGroup?) -> Bool {
        guard let incoming, let expected else { return incoming == nil && expected == nil }
        // Not the fold: it is this phone's own (`WorkspaceGroupFolds`), never an edit sent to the Mac.
        return incoming.id == expected.id && incoming.name == expected.name && incoming.color == expected.color
    }

    /// The edit over the Mac's group: the Mac's place, the edit's fields.
    static func merged(_ incoming: MacWorkspaceGroup?, _ expected: MacWorkspaceGroup?) -> MacWorkspaceGroup? {
        guard var expected else { return nil }
        guard var incoming, incoming.id == expected.id else {
            expected.index = incoming?.index ?? expected.index
            return expected
        }
        incoming.name = expected.name
        incoming.color = expected.color
        return incoming
    }
}

/// The Mac's workspace group actions, for a backend that can send them
/// (cmux-next-ios/SECURITY.md "Workspace groups").
@MainActor
public protocol WorkspaceGroupBackend: AnyObject {
    /// The Mac's groups this phone may use there (all of that Mac's workspaces, or empty), in its order.
    func groups(on macID: String) -> [MacWorkspaceGroup]
    /// Move Workspace to Group… (a group) / Remove Workspace from Group (nil).
    func place(_ workspace: Workspace, in group: MacWorkspaceGroup?) async throws
    /// Move Workspace to New Group: a new group with `name` and `color`, holding the workspace.
    func moveToNewGroup(_ workspace: Workspace, name: String, color: WorkspaceColor) async throws
    /// New Workspace Group: an empty group with `name` and `color` on `macID`, returned once the
    /// Mac made it (Duplicate Workspace Group then places each copy in it).
    func createGroup(named name: String, color: WorkspaceColor, on macID: String) async throws -> MacWorkspaceGroup
    /// Rename Group…, the group's color, Collapse / Expand Workspace Group.
    func updateGroup(_ group: MacWorkspaceGroup, on macID: String, name: String?, color: WorkspaceColor?, collapsed: Bool?) async throws
    /// The group takes no color (`MacWorkspaceGroup.noColor`), as the Mac's No Color swatch.
    func clearGroupColor(_ group: MacWorkspaceGroup, on macID: String) async throws
    /// Ungroup Workspaces / Delete Group: the group goes, its workspaces stay.
    func deleteGroup(_ group: MacWorkspaceGroup, on macID: String) async throws
}

extension WorkspaceCreator {
    var grouper: (any WorkspaceGroupBackend)? { backend as? any WorkspaceGroupBackend }

    /// The Mac's groups the workspace can move into (not its own group).
    public func groupChoices(for workspace: Workspace) -> [MacWorkspaceGroup] {
        guard canArrange(workspace), let grouper else { return [] }
        return grouper.groups(on: workspace.macID).filter { $0.id != workspace.group?.id }
    }

    /// Whether the workspace's group can change from here now.
    public func canGroup(_ workspace: Workspace) -> Bool {
        canArrange(workspace) && grouper != nil
    }

    /// Move Workspace to Group… / Remove Workspace from Group (nil): at once,
    /// undone if the Mac refuses.
    public func place(_ workspace: Workspace, in group: MacWorkspaceGroup?) {
        guard canGroup(workspace), workspace.group?.id != group?.id, let grouper else { return }
        let old = store.updateWorkspace(workspace.id) { $0.group = group }
        let generation = store.groupEdits.begin([workspace.id], group: group)
        let failure = group == nil ? "Couldn't remove \(workspace.title) from its group" : "Couldn't move \(workspace.title) to \(group?.displayName ?? "")"
        regroup([old].compactMap { $0 }, generation: generation, workspace: workspace, failure: failure) {
            try await grouper.place(workspace, in: group)
        }
    }

    /// Move Workspace to New Group: a new group (the Mac's next color; "New
    /// Group" when no name is given) shows at once with the workspace in it.
    public func moveToNewGroup(_ workspace: Workspace, name: String) {
        guard canGroup(workspace), let grouper else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.isEmpty ? MacWorkspaceGroup.newGroupName : trimmed
        let used = Set(grouper.groups(on: workspace.macID).compactMap(\.color))
        let color = MacWorkspaceGroup.nextColor(used: used)
        let pending = MacWorkspaceGroup(id: "pending-\(UUID().uuidString)", name: name, color: color.rawValue)
        let old = store.updateWorkspace(workspace.id) { $0.group = pending }
        // Not held over refreshes (the Mac names the new group with its own
        // id), but it is the workspace's latest edit: earlier ones stop.
        let generation = store.groupEdits.begin([workspace.id], group: pending, holds: false)
        regroup([old].compactMap { $0 }, generation: generation, workspace: workspace, failure: "Couldn't make a group for \(workspace.title)") {
            try await grouper.moveToNewGroup(workspace, name: name, color: color)
        }
    }

    /// Rename Group…: every member shows the new name at once.
    public func renameGroup(_ group: MacWorkspaceGroup, on macID: String, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != group.name else { return }
        updateGroup(group, on: macID, failure: "Couldn't rename \(group.displayName)", { $0.name = name }) { grouper in
            try await grouper.updateGroup(group, on: macID, name: name, color: nil, collapsed: nil)
        }
    }

    /// The group's color (one of the Mac's nine).
    public func setGroupColor(_ group: MacWorkspaceGroup, on macID: String, _ color: WorkspaceColor) {
        guard group.color != color.rawValue else { return }
        updateGroup(group, on: macID, failure: "Couldn't change the color of \(group.displayName)", { $0.color = color.rawValue }) { grouper in
            try await grouper.updateGroup(group, on: macID, name: nil, color: color, collapsed: nil)
        }
    }

    /// The groups of `macID`'s workspaces that show a color, each once, for Remove All Workspace Colors.
    func coloredGroups(on macID: String) -> [MacWorkspaceGroup] {
        guard grouper != nil else { return [] }
        var seen: Set<String> = []
        return store.workspaces.compactMap { ws in
            guard ws.macID == macID, let group = ws.group, group.hasColor, canArrange(ws), seen.insert(group.id).inserted else { return nil }
            return group
        }
    }

    /// The group takes no color (`none`), as the Mac's No Color swatch: every member shows it at once.
    func clearGroupColor(_ group: MacWorkspaceGroup, on macID: String) {
        guard group.hasColor else { return }
        updateGroup(group, on: macID, failure: "Couldn't remove the color of \(group.displayName)",
                    { $0.color = MacWorkspaceGroup.noColor }) { grouper in
            try await grouper.clearGroupColor(group, on: macID)
        }
    }

    /// Collapse Workspace Group / Expand Workspace Group: this phone's view only. The Mac's
    /// sidebar keeps its own fold, so nothing is sent and nothing can fail (Aziz, 2026-12-04:
    /// "they're independent and are just modes of viewing the same data").
    public func setGroupCollapsed(_ group: MacWorkspaceGroup, on macID: String, _ collapsed: Bool) {
        guard group.isCollapsed != collapsed else { return }
        store.setGroupCollapsed(group.id, on: macID, collapsed)
    }

    /// Ungroup Workspaces / Delete Group: the members leave the group at once
    /// and stay open; they come back into it if the Mac refuses.
    public func deleteGroup(_ group: MacWorkspaceGroup, on macID: String) {
        updateGroup(group, on: macID, failure: "Couldn't delete \(group.displayName)", { _ in }, removes: true) { grouper in
            try await grouper.deleteGroup(group, on: macID)
        }
    }

    /// The groups one Mac's rows show on this phone, in the order their first rows show.
    public func shownGroups(on macID: String) -> [MacWorkspaceGroup] {
        var seen = Set<String>()
        return store.workspaces.filter { $0.macID == macID }
            .enumerated()
            .sorted { ($0.element.sidebarIndex ?? Int.max, $0.offset) < ($1.element.sidebarIndex ?? Int.max, $1.offset) }
            .compactMap { $0.element.group }
            .filter { seen.insert($0.id).inserted }
    }

    /// Every group of one Mac whose header the list draws: those its rows show, then those the Mac
    /// lists with no row here (``emptyGroups(on:)``). Each folds on this phone the same way.
    public func foldableGroups(on macID: String) -> [MacWorkspaceGroup] {
        shownGroups(on: macID) + emptyGroups(on: macID)
    }

    /// Collapse All Groups (true) / Expand All Groups (false) on one Mac, empty groups too.
    public func setAllGroupsCollapsed(on macID: String, _ collapsed: Bool) {
        for group in foldableGroups(on: macID) { setGroupCollapsed(group, on: macID, collapsed) }
    }

    /// Collapse Other Groups: every other group of the Mac folds and this one opens (the
    /// Mac's `groupsToggledByCollapsingOthers`).
    public func collapseOtherGroups(keeping group: MacWorkspaceGroup, on macID: String) {
        for other in foldableGroups(on: macID) { setGroupCollapsed(other, on: macID, other.id != group.id) }
    }

    /// Whether Collapse Other Groups would change anything for `group`.
    public func canCollapseOthers(keeping group: MacWorkspaceGroup, on macID: String) -> Bool {
        foldableGroups(on: macID).contains { $0.id == group.id ? $0.isCollapsed : !$0.isCollapsed }
    }

    /// The open workspaces of `groups` on one Mac (Close Workspaces in Group, Close Other Groups).
    public func members(of groups: [MacWorkspaceGroup], on macID: String) -> [Workspace] {
        let ids = Set(groups.map(\.id))
        return store.workspaces.filter { $0.macID == macID && !$0.isHome && ($0.group.map { ids.contains($0.id) } ?? false) }
    }

    /// Close Workspaces in Group / Close Other Groups, as the Mac's `closeGroup`: a pinned
    /// group stays, folded and empty; any other group goes; then each workspace closes as Close
    /// Workspace does (the person already said yes).
    public func closeGroups(_ groups: [MacWorkspaceGroup], on macID: String) {
        let members = members(of: groups, on: macID)
        guard let grouper, let first = members.first, members.allSatisfy({ canArrange($0) }) else { return }
        let previous = groupRequestTail[macID]
        let task = track(first.id) { [weak self] in
            await previous?.value
            for group in groups {
                do {
                    if group.isPinned == true {
                        try await grouper.updateGroup(group, on: macID, name: nil, color: nil, collapsed: true)
                    } else {
                        try await grouper.deleteGroup(group, on: macID)
                    }
                } catch {
                    // The group stays: its workspaces stay with it, never an empty group left behind.
                    self?.onManageFailure?(first, "Couldn't close \(group.displayName)", Self.message(error))
                    continue
                }
                self?.close(members.filter { $0.group?.id == group.id })
            }
        }
        groupRequestTail[macID] = task
    }

    private func updateGroup(_ group: MacWorkspaceGroup, on macID: String, failure: String, _ change: (inout MacWorkspaceGroup) -> Void,
                             removes: Bool = false, _ work: @escaping @MainActor (any WorkspaceGroupBackend) async throws -> Void) {
        // The phone shows a group by its members: one of them names the change.
        let members = store.workspaces.filter { $0.macID == macID && $0.group?.id == group.id }
        guard let grouper, let first = members.first, canArrange(first) else { return }
        var changed = group
        change(&changed)
        let old = members.compactMap { ws in store.updateWorkspace(ws.id) { $0.group = removes ? nil : changed } }
        let generation = store.groupEdits.begin(old.map(\.id), group: removes ? nil : changed)
        regroup(old, generation: generation, workspace: first, failure: failure) { try await work(grouper) }
    }

    /// Sends a group edit already shown, after the Mac's earlier group
    /// requests. `generation` (`PendingGroupEdits`) holds it over refreshes;
    /// a refusal rolls back only the workspaces whose latest edit it still is,
    /// to the group the Mac holds, and says so only when that changes what shows.
    private func regroup(_ old: [Workspace], generation: Int, workspace: Workspace, failure: String,
                         _ work: @escaping @MainActor () async throws -> Void) {
        let ids = old.map(\.id)
        let macID = workspace.macID
        let previous = groupRequestTail[macID]
        let task = track(workspace.id) { [weak self] in
            await previous?.value
            self?.store.groupEdits.sent(ids, generation: generation, at: self?.store.now() ?? Date())
            do {
                try await work()
                guard let self else { return }
                store.groupEdits.answered(ids, generation: generation, at: store.now())
            } catch {
                guard let self else { return }
                let back = store.groupEdits.refused(old, generation: generation)
                var undone = false
                for ws in old {
                    // Under this phone's fold as it is now: a fold made while the edit was out is
                    // not what the refusal undoes.
                    guard let mac = back[ws.id] else { continue }
                    let group = store.groupFolds.shown(mac, on: ws.macID)
                    guard let shown = store.updateWorkspace(ws.id, { $0.group = group }) else { continue }
                    if shown.group != group { undone = true }
                }
                // Said only when it changes what shows. An edit a later one replaced, or one whose
                // workspaces already show what the Mac holds, says nothing (eight quick folder taps,
                // all refused when their channel closed, each said so on 2026-11-28; folds are this
                // phone's own since 2026-12-04 and never fail).
                if undone { onManageFailure?(workspace, failure, Self.message(error)) }
            }
        }
        groupRequestTail[macID] = task
    }
}

#if DEBUG
/// Mock mode: every group change is accepted after the mock latency; the groups a fixture lists
/// (`listedGroups`), none by default.
extension MockWorkspaceCreationBackend: WorkspaceGroupBackend {
    public func groups(on macID: String) -> [MacWorkspaceGroup] { listedGroups[macID] ?? [] }
    public func place(_ workspace: Workspace, in group: MacWorkspaceGroup?) async throws { try await rename(workspace, to: workspace.title) }
    public func moveToNewGroup(_ workspace: Workspace, name: String, color: WorkspaceColor) async throws { try await rename(workspace, to: workspace.title) }
    public func createGroup(named name: String, color: WorkspaceColor, on macID: String) async throws -> MacWorkspaceGroup {
        MacWorkspaceGroup(id: "mock-\(UUID().uuidString)", name: name, color: color.rawValue)
    }
    public func updateGroup(_ group: MacWorkspaceGroup, on macID: String, name: String?, color: WorkspaceColor?, collapsed: Bool?) async throws {}
    public func clearGroupColor(_ group: MacWorkspaceGroup, on macID: String) async throws {}
    public func deleteGroup(_ group: MacWorkspaceGroup, on macID: String) async throws {}
}
#endif
