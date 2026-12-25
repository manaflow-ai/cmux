#if os(iOS)
@preconcurrency import CmuxMetalListCore
import CmuxMobileModel
import Foundation

/// What the Metal Workspaces list draws for one item of `WorkspacesListModel`, as plain values (the presenter
/// lays rows out off the main thread, so nothing here is a live model object). Each kind mirrors one SwiftUI cell
/// of today's list (`WorkspacesCollection`): a row is `WorkspaceRow` in its cell, a title `SectionTitle`, a group
/// header `GroupHeaderLabel` in its button, a folder header `FolderHeaderLabel`. Mac lines, the all-asleep note and
/// the loading placeholders stay SwiftUI views over the list (`hosted`): the Metal row only keeps their room.
enum WorkspacesMetalKind: Int {
    case row = 1
    case title
    case group
    case folder
    case hosted
}

/// A workspace row's values.
struct WorkspacesMetalRow: Hashable, Sendable {
    enum Mark: Hashable, Sendable {
        case none
        case needsYou
        case working
        case done
        /// The Mac's workspace color (`colorHex`: a palette name or `#RRGGBB`).
        case color(String)
    }

    enum Icon: Hashable, Sendable {
        case symbol(String)
        case emoji(String)
    }

    enum Ink: Hashable, Sendable {
        case label, label2, label3
    }

    var title: String
    var icon: Icon?
    var pinnedInGroup: Bool
    var mark: Mark
    /// "4m", "Yesterday": nil for a workspace with no activity time.
    var time: String?
    /// Needs You: the time in the primary ink.
    var timeStrong: Bool
    /// Line 2's emphasized lead ("Claude is asking permission", "Done") and the rest; both nil: no line 2.
    var lineLead: String?
    var lineRest: String?
    /// The "is working" line shimmers (SPEC 4.5).
    var lineShimmers: Bool
    var titleInk: Ink
    /// Archived: the glyphs, time and line at 0.45.
    var glyphOpacity: Double
    /// Line 2's opacity: 0.6 on an offline Mac, else the glyphs'.
    var lineOpacity: Double
    /// A last-known row: the whole row at 0.55.
    var isStale: Bool
    var compact: Bool
    /// Old's status mark animates when this changes (`.animation(snap, value: status)`), a Mac's change too.
    var status: WorkspaceStatus

    var showsLine: Bool { lineLead != nil || lineRest != nil }
}

/// A group header's values (`GroupHeaderLabel` in `WorkspacesList.groupHeader`).
struct WorkspacesMetalGroup: Hashable, Sendable {
    var name: String
    var colorHex: String?
    var count: Int
    var isCollapsed: Bool
    var isArchived: Bool
}

/// The values of one item, and its room above it (`sectionSpacing` before a section's first item).
struct WorkspacesMetalContent: Hashable, Sendable {
    enum Body: Hashable, Sendable {
        case row(WorkspacesMetalRow)
        case title(String)
        case group(WorkspacesMetalGroup)
        case folder(name: String, count: Int)
        /// A SwiftUI item over the list: its measured height (nil: not measured yet).
        case hosted(height: Double?, estimate: Double)
        /// A workspace row away from the screen, not converted yet (`WorkspacesMetalSnapshotBuilder.window`): only
        /// what its estimated height reads. Converted before it is drawn.
        case pending(showsLine: Bool)
    }

    var body: Body
    var spacingAbove: Double
    /// VoiceOver: what `WorkspaceListRow` and the headers say, and the actions they offer.
    var label: String
    var value: String?
    var hint: String?
    var actions: [String]
    var isHeading: Bool
    var identifier: String
}

/// `WorkspacesListModel` as the Metal list's snapshot: one `ListSection` per model section, one `ListRow` per
/// item, its content plain values (`WorkspacesMetalContent`). Converted once per item value: an item equal to the
/// one converted before reuses its row. A model patched from the one shown (`WorkspacesListModel.patchedItems`)
/// converts only the items it names (`patch`, or `snapshot(changed:)` when rows also moved): the rest of the list
/// is not looked at beyond its ids.
@MainActor
final class WorkspacesMetalSnapshotBuilder {
    /// A class: a look-up of an unchanged row (5000 a reused model at n5000) retains one object, not a copy of its
    /// item's workspace.
    final class Converted {
        let item: WorkspacesListItem
        let spacing: Double
        var minute: Date
        /// The row's time at `minute` (`stamp(_:now:)`): a later minute with the same one draws and reads the same.
        let stamp: Int?
        let row: ListRow
        let isRow: Bool
        let isHosted: Bool
        /// A `pending` row: its item is not converted yet.
        let isPending: Bool

        init(item: WorkspacesListItem, spacing: Double, minute: Date, stamp: Int?, row: ListRow, isPending: Bool = false) {
            self.item = item
            self.spacing = spacing
            self.minute = minute
            self.stamp = stamp
            self.row = row
            self.isPending = isPending
            isRow = item.isRow
            isHosted = WorkspacesMetalSnapshotBuilder.isHosted(item)
        }
    }

    var converted: [String: Converted] = [:]
    /// The last snapshot's sections and minute, and the rows patched since (`patch`): a row of the next snapshot found
    /// where it was in them, and not changed, is taken as it was with no look-up.
    var lastSections: [ListSection] = []
    private var lastNow: Date?
    private var patchedSince: Set<String> = []
    /// The sections the list draws now (the engine's snapshot), read as the last snapshot's in place of `lastSections`:
    /// a builder that kept its own copy shared the engine's rows, and the engine's first write to them (an edit, a
    /// patched row) copied every row of the section. Nil: the builder keeps `lastSections`.
    var drawnSections: (@MainActor () -> [ListSection])?
    /// The minute every converted row's time was read at, when one was (a whole snapshot, or a minute's turn of every
    /// converted row): an edit converts only its own rows, so it needs the rest at `now` too (`edit`).
    var rowsMinute: Date?
    /// Ids a snapshot or an edit looked at (each id walked or row made) since the list began, for the tests.
    var rowsSnapshotted = 0
    /// Ids an edit compared with the shown ones (`edit`): a string compare each, no row made.
    var idsCompared = 0
    /// Measured heights of hosted items, by id.
    var hostedHeights: [String: Double] = [:]
    /// Rows converted (a content built and hashed) since the list began: what an update cost, for the tests.
    var rowsConverted = 0
    /// The places (over every section's rows, in order) of the rows the list may draw before the next `realize`:
    /// workspace rows elsewhere are held `pending`, their height a row's estimate, until they come near. Nil: every
    /// row converts. Converting all 5000 rows at the list's mount cost 51 ms of its first frame (iPhone 17 Pro
    /// simulator, 2026-12-22) where the UICollectionView list mounts a 100-row page.
    var window: Range<Int>?
    /// The ids held `pending` now.
    var pending: Set<String> = []
    /// `pending` rows made since the list began.
    private(set) var pendingMade = 0
    /// The rows a drag may lift (`isDraggable`): rows of Pinned and the list; the owner decides at the lift.
    static let draggableSections: Set<String> = ["pinned", "recent"]

    /// The whole list. `changed`: the items that may differ from the ones converted (a patched model); every other
    /// id reuses its row without comparing its item. Nil: every item is compared (a model built whole).
    func snapshot(_ sections: [ListSectionIDs], items: WorkspacesListItems, now: Date,
                  changed: Set<String>? = nil) -> ListSnapshot {
        var out: [ListSection] = []
        out.reserveCapacity(sections.count)
        var seen = 0
        // A few changed items (a row came or went) are compared by value, not hashed, against each id.
        let few = changed.flatMap { $0.count <= 16 ? Array($0) : nil }
        func isChanged(_ id: String) -> Bool {
            guard let changed else { return true }
            if let few { return few.contains(id) }
            return changed.contains(id)
        }
        let walks = changed != nil && lastNow == now
        let last = walks ? drawnSections?() ?? lastSections : []
        var place = 0
        for (sectionIndex, section) in sections.enumerated() {
            var rows: [ListRow] = []
            rows.reserveCapacity(section.items.count)
            rowsSnapshotted += section.items.count
            let before = walks ? last.first { $0.id == section.id }?.rows ?? [] : []
            var cursor = 0
            for (index, id) in section.items.enumerated() {
                let near = window.map { $0.contains(place + rows.count) } ?? true
                let spacing = sectionIndex > 0 && index == 0 ? Double(WorkspacesListController.sectionSpacing) : 0
                // Where it was in the last snapshot (the next row there, or one a few further: rows before it went),
                // not changed since, not first in its section (its spacing), not a hosted view (its measured height):
                // the row drawn last time.
                if index > 0, !before.isEmpty {
                    var at = cursor
                    let limit = min(before.count, cursor + 4)
                    while at < limit, before[at].id != id { at += 1 }
                    if at < limit {
                        cursor = at + 1
                        let old = before[at]
                        if at > 0, old.kind != WorkspacesMetalKind.hosted.rawValue, !isChanged(id),
                           patchedSince.isEmpty || !patchedSince.contains(id) {
                            seen += 1
                            rows.append(old)
                            continue
                        }
                    }
                }
                // A row the model did not change, converted at this minute in this place: as it was (its item is
                // not looked up).
                if let changed, !changed.contains(id), let old = converted[id], old.spacing == spacing, !old.isHosted,
                   old.isPending ? !near : old.minute == (old.isRow ? now : .distantPast) {
                    seen += 1
                    rows.append(old.row)
                    continue
                }
                guard let item = items[id] else { continue }
                seen += 1
                rows.append(row(id, item: item, section: section.id, spacing: spacing, now: now,
                                compare: isChanged(id), near: near))
            }
            place += rows.count
            out.append(ListSection(id: section.id, rows: rows))
        }
        lastSections = drawnSections == nil ? out : []
        lastNow = now
        rowsMinute = now
        patchedSince = []
        // Items the model no longer has, once they are a quarter more than it holds: a removed row's entry is a few
        // values, and dropping one per removal walked all 5000 (half of a removal's 5 ms at n5000).
        if converted.count > seen + max(64, seen / 4) {
            let shown = Set(sections.lazy.flatMap(\.items))
            converted = converted.filter { shown.contains($0.key) }
        }
        return ListSnapshot(sections: out)
    }

    /// The rows of `ids` converted again, for an update in place (`MetalListView.update(rows:)`): the model's
    /// sections are the shown ones and only these items changed. Nil when that cannot be done row by row (an id
    /// never converted, or the minute turned since: every row's time reads it).
    func patch(_ ids: Set<String>, items: WorkspacesListItems, now: Date) -> [ListRow]? {
        // The last snapshot's rows of these ids are no longer the ones drawn.
        patchedSince.formUnion(ids)
        var rows: [ListRow] = []
        rows.reserveCapacity(ids.count)
        for id in ids {
            guard let item = items[id], let old = converted[id] else { return nil }
            if old.isPending {
                // Still away from the screen: its estimate's inputs alone (it converts when it comes near).
                let row = row(id, item: item, section: nil, spacing: old.spacing, now: now, compare: true, near: false)
                if row.contentHash != old.row.contentHash || row.isDraggable != old.row.isDraggable { rows.append(row) }
                continue
            }
            guard old.minute == (item.isRow ? now : .distantPast) else { return nil }
            let row = row(id, item: item, section: nil, spacing: old.spacing, now: now, compare: true)
            if row.contentHash != old.row.contentHash || row.isDraggable != old.row.isDraggable
                || row.acceptsInto != old.row.acceptsInto {
                rows.append(row)
            }
        }
        return rows
    }

    /// One item's row: the one converted before when it still holds (`compare`: check the item is the same value;
    /// otherwise trusted), else converted now.
    func row(_ id: String, item: WorkspacesListItem, section: String?, spacing: Double, now: Date,
                     compare: Bool, near: Bool = true) -> ListRow {
        // A row's time reads the minute: a row converted at another minute converts again, unless its time reads the
        // same then (`stamp`): a minute's turn converts the rows of the last hour, not all 5000 (88 ms at n5000).
        let minute = item.isRow ? now : .distantPast
        if !near, case let .row(model) = item {
            // Away from the screen: a row converted for this minute stays as it is, else it is held `pending`.
            if let old = converted[id], old.spacing == spacing, !compare || old.item == item,
               old.isPending || old.minute == minute {
                if old.isPending, old.item != item {
                    converted[id] = Converted(item: item, spacing: spacing, minute: .distantPast, stamp: nil, row: old.row,
                                              isPending: true)
                }
                return old.row
            }
            return pendingRow(id, model: model, item: item, section: section, spacing: spacing)
        }
        if let old = converted[id], !old.isPending, old.spacing == spacing, !compare || old.item == item,
           !Self.isHosted(item) || old.row.content(as: WorkspacesMetalContent.self).map({ Self.height(of: $0) == hostedHeights[id] }) == true {
            if old.minute == minute { return old.row }
            if Self.stamp(item, now: now) == old.stamp {
                old.minute = minute
                return old.row
            }
        }
        // A patch keeps the row's section, so its drag rules (`isDraggable`, a header's `acceptsInto`) are the ones
        // converted before: both hold only in the list's sections.
        let before = converted[id]?.row
        let sectionID = section ?? (before?.isDraggable == true || before?.acceptsInto == true ? "recent" : "")
        let row = Self.row(id: id, item: item, section: sectionID, spacing: spacing, now: now, hostedHeight: hostedHeights[id])
        rowsConverted += 1
        pending.remove(id)
        converted[id] = Converted(item: item, spacing: spacing, minute: minute, stamp: Self.stamp(item, now: now), row: row)
        return row
    }

    /// A workspace row held until it comes near: a `pending` content with what its estimated height reads.
    private func pendingRow(_ id: String, model: WorkspaceRowModel, item: WorkspacesListItem, section: String?,
                            spacing: Double) -> ListRow {
        let showsLine = WorkspaceRow.showsStatusLine(model.workspace, status: model.status, macName: model.macName,
                                                     compact: model.compact)
        let content = WorkspacesMetalContent(body: .pending(showsLine: showsLine), spacingAbove: spacing, label: "",
                                             value: nil, hint: nil, actions: [], isHeading: false, identifier: "")
        let draggable = section.map(Self.draggableSections.contains) ?? (converted[id]?.row.isDraggable ?? false)
        let row = ListRow(id: id, kind: WorkspacesMetalKind.row.rawValue, content: content, isDraggable: draggable)
        pendingMade += 1
        pending.insert(id)
        converted[id] = Converted(item: item, spacing: spacing, minute: .distantPast, stamp: nil, row: row, isPending: true)
        return row
    }

    /// A minute's turn: the converted rows whose time reads differently at `now`, converted again (for
    /// `MetalListView.update(rows:)`); the rest only note the new minute. A whole snapshot at each turn walked every
    /// row (8 ms at 5000, plus the engine's apply) to change the few of the last hour; `pending` rows read the time
    /// when they convert.
    func minuteTurned(items: WorkspacesListItems, now: Date) -> [ListRow] {
        var rows: [ListRow] = []
        for (id, old) in converted where old.isRow && !old.isPending && old.minute != now {
            guard let item = items[id] else { continue }
            let row = row(id, item: item, section: nil, spacing: old.spacing, now: now, compare: false)
            if row.contentHash != old.row.contentHash || row.isDraggable != old.row.isDraggable { rows.append(row) }
        }
        // The last snapshot's rows of these ids are no longer the ones drawn.
        patchedSince.formUnion(rows.map(\.id))
        rowsMinute = now
        return rows
    }

    /// The `pending` rows of `ids`, converted (for `MetalListView.update(rows:)`): they came near the screen.
    func realize(_ ids: [String], items: WorkspacesListItems, now: Date) -> [ListRow] {
        var rows: [ListRow] = []
        for id in ids {
            guard let old = converted[id], old.isPending, let item = items[id] else { continue }
            rows.append(row(id, item: item, section: nil, spacing: old.spacing, now: now, compare: true))
        }
        // The last snapshot's rows of these ids are no longer the ones drawn.
        patchedSince.formUnion(rows.map(\.id))
        return rows
    }

    /// What a row's time is at `now`, as a number: the unit and count `RelativeStamp` draws ("now", "4m", "3h", "2d")
    /// and, past a day, the whole days, which VoiceOver's "2 weeks ago" counts from (a date older than a week draws
    /// the same at any minute). Nil: nothing of the row reads the time.
    static func stamp(_ item: WorkspacesListItem, now: Date) -> Int? {
        guard case let .row(model) = item, model.workspace.hasActivityTime else { return nil }
        let seconds = max(0, now.timeIntervalSince(model.workspace.lastActivityAt))
        switch seconds {
        case ..<60: return 0
        case ..<3600: return 1_000_000 + Int(seconds / 60)
        case ..<86_400: return 2_000_000 + Int(seconds / 3600)
        default: return 3_000_000 + Int(seconds / 86_400)
        }
    }

    nonisolated static func isHosted(_ item: WorkspacesListItem) -> Bool {
        switch item {
        case .fold, .asleep, .loading: true
        default: false
        }
    }

    private static func height(of content: WorkspacesMetalContent) -> Double? {
        if case let .hosted(height, _) = content.body { return height }
        return nil
    }

    static func row(id: String, item: WorkspacesListItem, section: String, spacing: Double, now: Date,
                    hostedHeight: Double?) -> ListRow {
        let content = Self.content(item, spacing: spacing, now: now, hostedHeight: hostedHeight)
        switch item {
        case .row:
            return ListRow(id: id, kind: WorkspacesMetalKind.row.rawValue, content: content,
                           isDraggable: draggableSections.contains(section))
        case .group:
            // A drop on its middle goes into the group (the Mac's header band; an archived group too: it stays archived).
            return ListRow(id: id, kind: WorkspacesMetalKind.group.rawValue, content: content, isDraggable: false,
                           acceptsInto: section == "recent")
        case .title:
            return ListRow(id: id, kind: WorkspacesMetalKind.title.rawValue, content: content, isDraggable: false)
        case .folder:
            return ListRow(id: id, kind: WorkspacesMetalKind.folder.rawValue, content: content, isDraggable: false)
        case .fold, .asleep, .loading:
            return ListRow(id: id, kind: WorkspacesMetalKind.hosted.rawValue, content: content, isDraggable: false)
        }
    }

    static func content(_ item: WorkspacesListItem, spacing: Double, now: Date, hostedHeight: Double?) -> WorkspacesMetalContent {
        switch item {
        case let .row(model):
            return rowContent(model, spacing: spacing, now: now)
        case let .title(title):
            return WorkspacesMetalContent(body: .title(title), spacingAbove: spacing, label: title, value: nil, hint: nil,
                                          actions: [], isHeading: true, identifier: "workspaces.title.\(title)")
        case let .group(header):
            let group = header.group
            let archived = group.isArchived == true
            let body = WorkspacesMetalGroup(name: group.displayName, colorHex: group.color, count: header.count,
                                            isCollapsed: group.isCollapsed, isArchived: archived)
            return WorkspacesMetalContent(
                body: .group(body), spacingAbove: spacing,
                label: archived ? "\(group.displayName), archived" : group.displayName,
                value: group.isCollapsed ? "Collapsed, \(header.count) workspaces" : "Expanded", hint: nil,
                actions: header.canEdit ? [WorkspacesMetalActionName.renameGroup, WorkspacesMetalActionName.deleteGroup] : [],
                isHeading: true, identifier: "workspace.group.\(group.id)")
        case let .folder(header):
            let title = WorkspaceListGrouping.title(header.folder)
            return WorkspacesMetalContent(
                body: .folder(name: title, count: header.count), spacingAbove: spacing, label: "Folder \(title)",
                value: header.count == 1 ? "1 workspace" : "\(header.count) workspaces", hint: nil, actions: [],
                isHeading: true, identifier: "workspace.folder.\(header.folder.isEmpty ? "none" : header.folder)")
        case .fold, .asleep, .loading:
            let estimate: Double = switch item {
            case .fold: 48
            case .asleep: 180
            default: 4 * 60 + 24
            }
            // VoiceOver reads the hosted SwiftUI view itself; the row is only its room.
            return WorkspacesMetalContent(body: .hosted(height: hostedHeight, estimate: estimate), spacingAbove: spacing,
                                          label: "", value: nil, hint: nil, actions: [], isHeading: false, identifier: "")
        }
    }

    static func rowContent(_ model: WorkspaceRowModel, spacing: Double, now: Date) -> WorkspacesMetalContent {
        let ws = model.workspace
        let status = model.status
        let archived = ws.isArchived
        let glyphOpacity = archived ? WorkspaceRow.archivedOpacity : 1
        let mark: WorkspacesMetalRow.Mark = switch status {
        case .needsYou: .needsYou
        case .working, .creating: .working
        case .done: .done
        case .idle, .offline: WorkspaceSwatch.color(stored: ws.colorHex) == nil ? .none : .color(ws.colorHex ?? "")
        }
        var icon: WorkspacesMetalRow.Icon?
        if let name = ws.icon, !name.isEmpty {
            if WorkspaceSwatch.isSymbol(name) { icon = .symbol(name) } else if WorkspaceIcon.emoji(name) != nil { icon = .emoji(name) }
        }
        let line = WorkspaceRow.showsStatusLine(ws, status: status, macName: model.macName, compact: model.compact)
            ? StatusLine.pieces(ws, status: status, macName: model.macName) : (lead: nil, rest: nil, shimmers: false)
        let row = WorkspacesMetalRow(
            title: ws.title, icon: icon, pinnedInGroup: ws.isPinnedInGroup, mark: mark,
            time: ws.hasActivityTime ? RelativeStamp(now: now).string(for: ws.lastActivityAt) : nil,
            timeStrong: status == .needsYou, lineLead: line.lead, lineRest: line.rest, lineShimmers: line.shimmers,
            titleInk: status == .offline ? .label3 : archived ? .label2 : .label,
            glyphOpacity: glyphOpacity, lineOpacity: status == .offline ? 0.6 : glyphOpacity,
            isStale: model.isStale, compact: model.compact, status: status)
        return spokenContent(model, body: .row(row), spacing: spacing, now: now)
    }

    /// A workspace row's content with what VoiceOver reads of it (`WorkspaceListRow`): its words, hint, actions and
    /// identifier around `body`. A converted row's (`rowContent`) and a `pending` row's when VoiceOver asks
    /// (`WorkspacesMetalController.spokenContent`) alike.
    static func spokenContent(_ model: WorkspaceRowModel, body: WorkspacesMetalContent.Body, spacing: Double,
                              now: Date) -> WorkspacesMetalContent {
        let ws = model.workspace
        return WorkspacesMetalContent(
            body: body, spacingAbove: spacing,
            label: WorkspaceRow.spoken(ws, status: model.status, macName: model.macName, now: now),
            value: nil, hint: model.offlineMacName.map { "\($0) is offline" }, actions: WorkspacesMetalActionName.rowActions(model),
            isHeading: false, identifier: "workspace.row.\(ws.id)")
    }
}

/// The VoiceOver action names the Metal list offers, the same words today's list's rows and headers offer.
enum WorkspacesMetalActionName {
    static let moveUp = "Move Workspace Up"
    static let moveDown = "Move Workspace Down"
    static let rename = "Rename"
    static let close = "Close"
    static let renameGroup = "Rename Group…"
    static let deleteGroup = "Delete Group"

    /// `WorkspaceListRow`'s `.accessibilityActions`, in its order.
    @MainActor static func rowActions(_ model: WorkspaceRowModel) -> [String] {
        guard model.canManage else { return [] }
        let ws = model.workspace
        var names: [String] = []
        if model.canArrange {
            names.append(WorkspaceActionCopy.pinTitle(pinned: ws.isPinnedAnywhere))
            if model.canArchive { names.append(WorkspaceActionCopy.archiveTitle(archived: ws.isArchived)) }
            if model.canMoveUp { names.append(moveUp) }
            if model.canMoveDown { names.append(moveDown) }
        }
        names.append(rename)
        if model.canDuplicate { names.append(WorkspaceCreator.duplicateTitle) }
        names.append(close)
        return names
    }
}

#endif
