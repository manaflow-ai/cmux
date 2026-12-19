import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation

// The single operations of `SidebarReloadEquivalenceTests`, each through the entry point the App uses: an edit of the
// document shown by `SidebarModel.setSections`, a row's content through `patchWorkspaces`, a fold through the header
// click's `toggleCollapse`, a selection, a scroll. The operations made of several of these are in
// `SidebarReloadEquivalenceScenarios.swift`.
extension ReloadEquivHarness {
    typealias Place = ReloadEquivDoc.Place

    // MARK: Choosing rows

    /// The keys of the rows that reach into the viewport, top to bottom.
    func visibleKeys() -> [SidebarRowKey] {
        guard let clip = list.enclosingScrollView?.contentView else { return [] }
        let shown = list.displayed
        return shown.rowIndices(from: clip.bounds.minY, to: clip.bounds.maxY).map { shown.rows[$0].key }
    }

    /// A workspace's place: half the time one drawn in the viewport, so the realized rows change and not only rows
    /// far below them. `member`: only a group's member (true), only a top-level row (false), or either.
    func pickRow(member: Bool? = nil) -> Place? {
        if random.chance(50) {
            let ids = Set(visibleKeys().compactMap { key -> WorkspaceID? in
                guard case let .workspace(id) = key else { return nil }
                return id
            })
            let near = doc.places(of: ids).filter { member == nil || ($0.member != nil) == member }
            if let place = random.pick(near) { return place }
        }
        if member ?? random.chance(85) {
            let groups = doc.groups { !$0.workspaces.isEmpty }
            if let place = random.pick(groups), let count = doc.group(at: place)?.workspaces.count {
                return Place(section: place.section, node: place.node, member: random.below(count))
            }
            if member == true { return nil }
        }
        return random.pick(doc.looseRows())
    }

    /// A group's place: half the time one whose header is drawn in the viewport.
    func pickGroup(_ keep: (SidebarGroup) -> Bool = { _ in true }) -> Place? {
        if random.chance(50) {
            let ids = Set(visibleKeys().compactMap { key -> GroupID? in
                guard case let .group(id) = key else { return nil }
                return id
            })
            let near = doc.groups { ids.contains($0.id) && keep($0) }
            if let place = random.pick(near) { return place }
        }
        return random.pick(doc.groups(keep))
    }

    /// The group at `place`, or the top level, by name.
    func home(_ place: Place) -> String {
        place.member == nil ? "the top level" : doc.group(at: place)?.id.rawValue ?? "no group"
    }

    // MARK: One operation

    /// Runs one operation of `kind`. Returns a check's failure from part way through an operation of several steps;
    /// the caller checks the end state.
    func perform(_ kind: ReloadEquivKind) async -> String? {
        switch kind {
        case .groupFold, .groupUnfold:
            note = fold(to: kind == .groupFold) ?? Self.noCandidate
            render()
        case .contentTitle, .contentHeight, .unreadFlip, .activityFlip:
            note = patch(kind) ?? Self.noCandidate
            render()
        case .select:
            guard let place = pickRow(), let id = doc.workspace(at: place)?.id else {
                note = Self.noCandidate
                return nil
            }
            model.send(.select(id))
            render()
            note = "selects \(id) in \(home(place))"
        case .scroll:
            note = scroll()
        case .batchOneSet:
            batch()
        case .missedSets:
            missedSets()
        case .patchBeforeRender:
            patchBeforeRender()
        case .heldRelease:
            return await heldRelease()
        case .scrollHold:
            return await scrollHold()
        case .animatedThenSet:
            return await animatedThenSet()
        case .filterCycle:
            return await filterCycle()
        case .groupByCycle:
            return await groupByCycle()
        default:
            note = edit(kind) ?? Self.noCandidate
            setAndRender()
        }
        return nil
    }

    /// One of the edits a set shows, of a seeded kind.
    func randomEdit() -> String? { edit(random.pick(ReloadEquivKind.edits) ?? .memberCreate) }

    /// An edit that changes the rows drawn or their order: a set of it is a change the list holds under the pointer.
    func structuralEdit() -> String {
        edit(random.pick(ReloadEquivKind.structural) ?? .topCreate) ?? edit(.topCreate) ?? "no edit"
    }

    // MARK: Edits of the document

    /// One edit of the document, no set and no render: what it did, or nil when the document offers no candidate.
    /// The active workspace is never closed (the App moves the selection before the set that closes a row).
    func edit(_ kind: ReloadEquivKind) -> String? {
        switch kind {
        case .memberCreate, .memberClose, .memberMoveWithin, .memberMoveAcross, .memberToTopLevel, .topLevelToMember,
             .pinFlip, .archiveFlip:
            return editMember(kind)
        case .topCreate, .topClose, .topMove:
            return editTopLevel(kind)
        case .groupCreate, .groupClose, .groupMove, .groupRename, .groupRecolor, .groupFoldBySet:
            return editGroup(kind)
        default:
            return nil
        }
    }

    private func editMember(_ kind: ReloadEquivKind) -> String? {
        switch kind {
        case .memberCreate:
            let near = random.chance(60) ? pickRow(member: true) : nil
            guard let place = near ?? pickGroup(), let group = doc.group(at: place) else { return nil }
            let at = min(place.member ?? random.below(group.workspaces.count + 1), group.workspaces.count)
            let machine = doc.machine(place.section)
            let ws = doc.makeWorkspace(&random, machine: machine)
            doc.updateGroup(at: place) { $0.workspaces.insert(ws, at: at) }
            lastRow = ws.id
            return "\(ws.id) created in \(group.id) at \(at) of \(group.workspaces.count)"
        case .memberClose:
            guard let place = pickRow(member: true), let ws = doc.workspace(at: place), ws.id != model.activeWorkspaceID else { return nil }
            doc.removeWorkspace(at: place)
            return "\(ws.id) closed in \(home(place))"
        case .memberMoveWithin:
            guard let place = pickRow(member: true), let from = place.member, let group = doc.group(at: place),
                  group.workspaces.count > 1 else { return nil }
            let last = group.workspaces.count - 1
            var to = random.chance(50) ? min(last, max(0, from + random.below(11) - 5)) : random.below(last + 1)
            if to == from { to = from == last ? from - 1 : from + 1 }
            doc.updateGroup(at: place) { $0.workspaces.insert($0.workspaces.remove(at: from), at: to) }
            lastRow = group.workspaces[from].id
            return "\(group.workspaces[from].id) moved in \(group.id) from \(from) to \(to)"
        case .memberMoveAcross:
            guard let place = pickRow(member: true), var ws = doc.workspace(at: place), let target = pickGroup(),
                  target.section != place.section || target.node != place.node, let group = doc.group(at: target) else { return nil }
            doc.removeWorkspace(at: place)
            let machine = doc.machine(target.section)
            if ws.machineID != machine { ws.machineID = machine }
            let at = random.below(group.workspaces.count + 1)
            doc.updateGroup(at: target) { $0.workspaces.insert(ws, at: at) }
            lastRow = ws.id
            return "\(ws.id) moved from \(home(place)) to \(group.id) at \(at)"
        case .memberToTopLevel:
            guard let place = pickRow(member: true), let ws = doc.workspace(at: place) else { return nil }
            let slots = doc.topLevelSlots(place.section)
            // Half the time right before or after its group, where a drag out of a group lands.
            let edges = [place.node, doc.subtree(at: place).upperBound].filter { slots.contains($0) }
            guard let at = random.chance(50) ? random.pick(edges) ?? random.pick(slots) : random.pick(slots) else { return nil }
            let from = home(place)
            doc.removeWorkspace(at: place)
            doc.sections[place.section].nodes.insert(.workspace(ws), at: at)
            lastRow = ws.id
            return "\(ws.id) moved from \(from) to the top level at node \(at)"
        case .topLevelToMember:
            guard let place = pickRow(member: false), var ws = doc.workspace(at: place), var target = pickGroup(),
                  let group = doc.group(at: target) else { return nil }
            doc.removeWorkspace(at: place)
            // The row's node left the section: a group listed after it is one node earlier now.
            if target.section == place.section, target.node > place.node { target.node -= 1 }
            let machine = doc.machine(target.section)
            if ws.machineID != machine { ws.machineID = machine }
            let at = random.below(group.workspaces.count + 1)
            doc.updateGroup(at: target) { $0.workspaces.insert(ws, at: at) }
            lastRow = ws.id
            return "\(ws.id) moved from the top level (node \(place.node)) into \(group.id) at \(at)"
        case .pinFlip:
            guard let place = pickRow(member: true), var ws = doc.workspace(at: place) else { return nil }
            ws.isPinnedInGroup.toggle()
            doc.setWorkspace(ws, at: place)
            return "\(ws.id) in \(home(place)) \(ws.isPinnedInGroup ? "pinned" : "unpinned") in its group"
        default:
            // Archive: half the time a row that is archived comes back (no archived row is drawn, so the viewport never offers one).
            let archived = doc.rows(\.isArchived)
            guard let place = random.chance(50) ? random.pick(archived) ?? pickRow() : pickRow(),
                  var ws = doc.workspace(at: place) else { return nil }
            ws.isArchived.toggle()
            doc.setWorkspace(ws, at: place)
            return "\(ws.id) in \(home(place)) \(ws.isArchived ? "archived" : "unarchived")"
        }
    }

    private func editTopLevel(_ kind: ReloadEquivKind) -> String? {
        switch kind {
        case .topCreate:
            let near = random.chance(50) ? pickRow(member: false) : nil
            let section = near?.section ?? (random.chance(90) ? 0 : doc.sections.count - 1)
            guard let at = near?.node ?? random.pick(doc.topLevelSlots(section)) else { return nil }
            let machine = doc.machine(section)
            let ws = doc.makeWorkspace(&random, machine: machine)
            doc.sections[section].nodes.insert(.workspace(ws), at: at)
            lastRow = ws.id
            return "\(ws.id) created at the top level of section \(section), node \(at)"
        case .topClose:
            guard let place = pickRow(member: false), let ws = doc.workspace(at: place), ws.id != model.activeWorkspaceID,
                  doc.looseRows().count > 3 else { return nil }
            doc.removeWorkspace(at: place)
            return "\(ws.id) closed at the top level of section \(place.section), node \(place.node)"
        default:
            guard let place = pickRow(member: false), let ws = doc.workspace(at: place) else { return nil }
            doc.removeWorkspace(at: place)
            let slots = doc.topLevelSlots(place.section).filter { $0 != place.node }
            let close = slots.filter { abs($0 - place.node) <= 4 }
            guard let at = random.chance(50) ? random.pick(close) ?? random.pick(slots) : random.pick(slots) else {
                doc.sections[place.section].nodes.insert(.workspace(ws), at: place.node)
                return nil
            }
            doc.sections[place.section].nodes.insert(.workspace(ws), at: at)
            lastRow = ws.id
            return "\(ws.id) moved at the top level of section \(place.section) from node \(place.node) to \(at)"
        }
    }

    private func editGroup(_ kind: ReloadEquivKind) -> String? {
        switch kind {
        case .groupCreate:
            // Under a group (to depth 3) three times in ten, else at the top level.
            let under = random.chance(30) ? pickGroup({ $0.depth < 3 }) : nil
            let section = under?.section ?? (random.chance(90) ? 0 : doc.sections.count - 1)
            let parent = under.flatMap { doc.group(at: $0) }
            guard let at = under.map({ doc.subtree(at: $0).upperBound }) ?? random.pick(doc.topLevelSlots(section)) else { return nil }
            let machine = doc.machine(section)
            var members: [SidebarWorkspace] = []
            for _ in 0..<random.below(4) { members.append(doc.makeWorkspace(&random, machine: machine)) }
            // A group of one member named as the member draws as that member's row alone.
            let named = members.count == 1 && random.chance(50) ? members[0].title : nil
            let group = doc.makeGroup(&random, name: named, members: members, parent: parent)
            doc.sections[section].nodes.insert(.group(group), at: at)
            lastRow = members.first?.id
            return "\(group.id) created with \(members.count) members at node \(at) of section \(section)"
                + (parent.map { " under \($0.id)" } ?? "")
        case .groupClose:
            // Small groups only, and never the last few: the run keeps its size and its shape.
            let cap = max(6, rows / 50)
            guard doc.groups().count > 8, let place = pickGroup({ $0.workspaces.count <= cap }), let group = doc.group(at: place) else { return nil }
            let range = doc.subtree(at: place)
            let closing = doc.sections[place.section].nodes[range]
            let active = model.activeWorkspaceID
            guard closing.reduce(0, { $0 + $1.workspaces.count }) <= cap * 2,
                  !closing.contains(where: { $0.workspaces.contains { $0.id == active } }) else { return nil }
            doc.sections[place.section].nodes.removeSubrange(range)
            return "\(group.id) closed with its \(range.count - 1) subgroups (nodes \(range))"
        case .groupMove:
            guard let place = pickGroup({ $0.parent == nil }), let group = doc.group(at: place) else { return nil }
            let range = doc.subtree(at: place)
            let moved = Array(doc.sections[place.section].nodes[range])
            doc.sections[place.section].nodes.removeSubrange(range)
            let slots = doc.topLevelSlots(place.section).filter { $0 != place.node }
            let close = slots.filter { abs($0 - place.node) <= 3 }
            guard let at = random.chance(50) ? random.pick(close) ?? random.pick(slots) : random.pick(slots) else {
                doc.sections[place.section].nodes.insert(contentsOf: moved, at: place.node)
                return nil
            }
            doc.sections[place.section].nodes.insert(contentsOf: moved, at: at)
            return "\(group.id) moved with its \(moved.count - 1) subgroups from node \(place.node) to \(at)"
        case .groupRename:
            guard let place = pickGroup(), let group = doc.group(at: place) else { return nil }
            // Into its one member's title (the member's row then stands for the group) or to a name of its own.
            let name = group.workspaces.count == 1 && group.name != group.workspaces[0].title && random.chance(60)
                ? group.workspaces[0].title : "group \(random.below(100_000)) renamed"
            doc.updateGroup(at: place) { $0.name = name }
            return "\(group.id) renamed to \"\(name)\""
        case .groupRecolor:
            guard let place = pickGroup(), let group = doc.group(at: place),
                  let color = random.pick(ReloadEquivDoc.colors.filter({ $0 != group.color })) else { return nil }
            doc.updateGroup(at: place) { $0.color = color }
            return "\(group.id) recoloured \(group.color.rawValue) to \(color.rawValue)"
        default:
            // A fold another client made: it arrives in a set, not through this window's header.
            guard let place = pickGroup(), let group = doc.group(at: place) else { return nil }
            doc.updateGroup(at: place) { $0.isCollapsed.toggle() }
            return "\(group.id) \(group.isCollapsed ? "opened" : "folded") by a set"
        }
    }

    // MARK: Fold, content, scroll

    /// Folds or opens one group through the entry a header click uses (`toggleCollapse`, then `setGroupCollapsed` and
    /// the list's `foldGroup`): no set. The document takes the fold the model holds, so the next set carries it as
    /// the App's echo does.
    func fold(to collapsed: Bool) -> String? {
        guard let place = pickGroup({ $0.isCollapsed != collapsed }), let id = doc.group(at: place)?.id else { return nil }
        model.send(.toggleCollapse(.group(id)))
        let folded = model.group(id)?.isCollapsed ?? collapsed
        doc.updateGroup(at: place) { $0.isCollapsed = folded }
        return "\(id) \(folded ? "folds" : "opens") by its header"
    }

    /// One row's new content through `patchWorkspaces`, kept in the document too; no render. A patch the model
    /// refuses (it moves rows: a filter, a sole member's rename) goes in a set, as the App sends it.
    func patch(_ kind: ReloadEquivKind, at given: Place? = nil) -> String? {
        // One title change in ten goes to a group's one member: named as its group, its row stands for the group.
        let sole = kind == .contentTitle && random.chance(10)
            ? random.pick(doc.groups({ $0.workspaces.count == 1 })).map({ Place(section: $0.section, node: $0.node, member: 0) }) : nil
        guard let place = given ?? sole ?? pickRow(), var ws = doc.workspace(at: place) else { return nil }
        let what: String
        switch kind {
        case .contentHeight:
            // Status lines under the title: the row grows, or shrinks back.
            ws.reported = ws.reported == nil
                ? SidebarWorkspaceStatus(entries: [.init(key: "build", text: "Building")], progressLabel: "412 of 900 targets") : nil
            what = ws.reported == nil ? "drops its status lines" : "takes status lines"
        case .unreadFlip:
            ws.unread = ws.unread.isUnread ? UnreadState.none : random.chance(50) ? .dot : .count(1 + random.below(9))
            what = "unread is \(ws.unread)"
        case .activityFlip:
            switch ws.activity {
            case .idle: ws.activity = .working(progress: nil)
            case .working: ws.activity = .waiting(kind: nil)
            case .waiting: ws.activity = .error
            default: ws.activity = .idle
            }
            what = "activity is \(ws.activity)"
        default:
            if place.member != nil, let group = doc.group(at: place), group.workspaces.count == 1, ws.title != group.name, random.chance(50) {
                ws.title = group.name
            } else {
                ws.title = "\(ReloadEquivDoc.words[random.below(ReloadEquivDoc.words.count)]) \(random.below(100_000)) renamed"
            }
            what = "is titled \"\(ws.title)\""
        }
        doc.setWorkspace(ws, at: place)
        let taken = model.patchWorkspaces([ws])
        if !taken { set() }
        return "\(ws.id) in \(home(place)) \(what)" + (taken ? "" : " (patch refused: set)")
    }

    /// Scrolls the list in one step, as a wheel step lands: by up to a viewport, to anywhere, to the top or to the
    /// end. `near`: by up to a viewport only.
    @discardableResult
    func scroll(near: Bool = false) -> String {
        guard let clip = list.enclosingScrollView?.contentView else { return "no scroll view" }
        let limit = max(0, list.displayed.totalHeight - clip.bounds.height)
        let roll = near ? 0 : random.below(100)
        var y = clip.bounds.minY
        if roll < 45 {
            y += CGFloat(random.below(Int(clip.bounds.height) * 2 + 1)) - clip.bounds.height
        } else if roll < 85 {
            y = CGFloat(random.below(Int(limit) + 1))
        } else {
            y = roll < 92 ? 0 : limit
        }
        y = min(limit, max(0, y.rounded()))
        list.scrollClip(to: y, animated: false)
        return "scrolls to \(Int(y)) of \(Int(limit))"
    }
}
