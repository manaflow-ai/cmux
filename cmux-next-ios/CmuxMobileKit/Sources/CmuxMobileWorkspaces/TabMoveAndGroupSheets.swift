#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

/// The pickers behind the tab menu's Move Tab to Workspace…, Add Tab to Group… and the saved
/// groups. The group's own actions are a pushed page (`TabGroupPage`).
struct TabMoveAndGroupSheets: ViewModifier {
    let source: WorkspaceTabsSource

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(get: { source.movingTab }, set: { source.movingTab = $0 })) { tab in
                WorkspacePicker(tab: tab, workspaces: source.otherWorkspaces) { destination in
                    Task { await source.move(tab.id, to: destination) }
                }
                .presentationDetents([.medium, .large])
            }
            .sheet(item: Binding(get: { source.addingToGroupTab }, set: { source.addingToGroupTab = $0 })) { tab in
                TabGroupPicker(groups: source.groups(besides: tab)) { group in
                    Task { await source.editGroup(.add(group: group.id), tab.id) }
                }
                .presentationDetents([.medium])
            }
            .sheet(item: Binding(get: { source.savedGroupsChooser }, set: { source.savedGroupsChooser = $0 })) { chooser in
                SavedTabGroupPicker(chooser: chooser) { saved in
                    Task {
                        switch chooser.action {
                        case .reopen: await source.reopenSaved(saved, besides: chooser.tab.id)
                        case .delete: await source.deleteSaved(saved)
                        }
                    }
                }
                .presentationDetents([.medium, .large])
            }
    }
}

/// Move Tab to Workspace… (and Move Tab Group to Workspace…): the other workspaces on this Mac,
/// on the shared infinite-scroll list (``PagedList``). The rows are read a page at a time from the
/// workspaces as they are now, at most ``WorkspacePickerList/window`` of them held in memory, and
/// a workspace that comes or goes while the sheet is open shows without moving the row being read.
/// The first page is on hand (the app's workspaces), so the sheet slides up with its rows drawn.
struct WorkspacePicker: View {
    let tab: WorkspaceTab
    var title: String
    let pick: (String) -> Void
    private let workspaces: @MainActor () -> [Workspace]
    @State private var made = MadeOnce<WorkspacePickerList>()
    @Environment(\.dismiss) private var dismiss

    /// `workspaces` is read again for each page and each change (the other workspaces on this Mac,
    /// `WorkspaceTabsSource.otherWorkspaces`): the picker keeps no copy of them.
    init(tab: WorkspaceTab, workspaces: @autoclosure @escaping @MainActor () -> [Workspace],
         title: String = "Move Tab to Workspace", pick: @escaping (String) -> Void) {
        self.tab = tab
        self.title = title
        self.pick = pick
        self.workspaces = workspaces
    }

    var body: some View {
        // Made in the sheet's first body pass, with its first page, and kept while it is open.
        let list = made { WorkspacePickerList(workspaces: workspaces) }
        NavigationStack {
            PagedList(list.model) { row in
                Button {
                    dismiss()
                    pick(row.id)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.title).foregroundStyle(.primary)
                        if !row.directory.isEmpty {
                            Text(row.directory).font(.footnote).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(Color(uiColor: .separator)).frame(height: 1 / 3).padding(.leading, 16)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.cmuxPressFill)
                .accessibilityIdentifier("move-to.\(row.id)")
            } empty: {
                ContentUnavailableView("No Other Workspaces", systemImage: "rectangle.stack",
                                       description: Text("Open another workspace on this Mac to move tabs to it."))
            }
            // A workspace that opens above the reader lands out of view and counts here.
            .pagedNewestIndicator { newest in
                if newest.unseen > 0 { PagedListNewestPill(newest, direction: .down) }
            }
            .pagedIdentifier("move-to.list")
            .task { await list.run() }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }
}

/// One row of Move Tab to Workspace…: what the row draws of a workspace (a window of these is all
/// the picker holds).
struct WorkspacePickerRow: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let title: String
    let directory: String

    init(_ workspace: Workspace) {
        id = workspace.id
        title = workspace.title
        directory = workspace.directory
    }
}

/// The picker's rows (``WorkspacePicker``): a ``PagedListModel`` that keeps at most ``window``
/// rows in memory (the rest are ids, their values on disk), and the source it reads (the model
/// holds its source weakly, so this keeps it).
@MainActor
final class WorkspacePickerList {
    /// Rows held in memory at most (``PagedListMemory/window(_:)``).
    static let window = 120
    let source: WorkspacePickerSource
    let model: PagedListModel<WorkspacePickerRow>

    init(workspaces: @escaping @MainActor () -> [Workspace], window: Int = WorkspacePickerList.window,
         pageSize: Int = WorkspacePickerSource.pageSize) {
        source = WorkspacePickerSource(workspaces: workspaces, pageSize: pageSize)
        model = PagedListModel(direction: .down, source: source, memory: .window(window))
    }

    /// Follows the workspaces' changes (from the list's `.task`). The first page was on hand when
    /// the model was made (``WorkspacePickerSource/firstPageNow()``); a model without it reads it here.
    func run() async {
        if model.phase == .loading {
            async let follows: Void = model.listen()
            await model.loadFirst()
            await follows
        } else {
            await model.listen()
        }
    }
}

/// Where the picker reads: the workspaces a page at a time, in their order, and each change to
/// them while it is open (one diff per store change). The rows the list has read are a run from
/// the top; a change past them waits for its page.
@MainActor
final class WorkspacePickerSource: PagedListSource {
    typealias Item = WorkspacePickerRow
    /// Rows per page.
    static let pageSize = 50
    private let workspaces: @MainActor () -> [Workspace]
    let pageSize: Int
    /// Where the last page ended: its last row's id and place (checked by id before it is used).
    private var lastPage: (id: String, index: Int)?
    /// The rows the list holds, in its order (ids only), and each one's hash (an edit changes it).
    private var listed = IDOrder()
    private var hashes: [String: Int] = [:]
    /// Every workspace the last look saw: one not among them is new. Nil before the first look.
    private var seen: Set<String>?
    private var watching = false

    init(workspaces: @escaping @MainActor () -> [Workspace], pageSize: Int = WorkspacePickerSource.pageSize) {
        self.workspaces = workspaces
        self.pageSize = max(1, pageSize)
    }

    /// The first page, from the workspaces the app holds: the sheet's first frame draws it.
    func firstPageNow() -> PagedListPage<WorkspacePickerRow>? { read(after: nil) }

    func page(after cursor: String?) async throws -> PagedListPage<WorkspacePickerRow> {
        read(after: cursor)
    }

    private func read(after cursor: String?) -> PagedListPage<WorkspacePickerRow> {
        let all = workspaces()
        if seen == nil { seen = Set(all.map(\.id)) }
        var start = 0
        if let cursor {
            // A page goes on after the last row the list holds, not after the cursor it kept: a
            // diff takes the held rows past an unread one off the run's end (``diff()``), and they
            // must come back with this page.
            let after = listed.last ?? cursor
            if let lastPage, lastPage.id == after, all.indices.contains(lastPage.index), all[lastPage.index].id == after {
                start = lastPage.index + 1
            } else if let at = all.firstIndex(where: { $0.id == after }) {
                start = at + 1
            } else if let lastPage {
                // The row the last page ended on is gone: read on from where it was (rows read
                // twice are listed once).
                start = min(lastPage.index, all.count)
            }
        }
        let end = min(all.count, start + pageSize)
        let rows = all[start..<end].map(WorkspacePickerRow.init)
        for row in rows where !listed.contains(row.id) {
            listed.append(row.id)
            hashes[row.id] = row.hashValue
        }
        if let last = rows.last { lastPage = (last.id, end - 1) }
        return PagedListPage(items: rows, nextCursor: end < all.count ? rows.last?.id : nil)
    }

    func changes() -> AsyncStream<[PagedListChange<WorkspacePickerRow>]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [PagedListChange<WorkspacePickerRow>].self)
        if seen == nil { seen = Set(workspaces().map(\.id)) }
        // What changed since the rows were read (the first page is read as the sheet is made, a
        // frame or more before its task follows the workspaces).
        let since = diff()
        if !since.isEmpty { continuation.yield(since) }
        watching = true
        watch(continuation)
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor [weak self] in self?.watching = false }
        }
        return stream
    }

    private func watch(_ continuation: AsyncStream<[PagedListChange<WorkspacePickerRow>]>.Continuation) {
        guard watching else { return }
        withObservationTracking {
            _ = workspaces()
        } onChange: { [weak self] in
            // Called before the change lands: diff once it has, later in this turn.
            Task { @MainActor [weak self] in
                guard let self, self.watching else { return }
                let changes = self.diff()
                if !changes.isEmpty { continuation.yield(changes) }
                self.watch(continuation)
            }
        }
    }

    /// What changed for the rows the list holds since the last look, in the order the list
    /// applies it: rows gone; then, top to bottom, each row out of its place put back after the
    /// row before it (a new row the same way), and each edited row's new value. A row the list
    /// hasn't read ends the run: a held row past it is taken out (its page lists it again where
    /// it is), and a new row past it waits for its page.
    func diff() -> [PagedListChange<WorkspacePickerRow>] {
        let all = workspaces()
        let ids = Set(all.map(\.id))
        var changes: [PagedListChange<WorkspacePickerRow>] = []
        let gone = listed.all().filter { !ids.contains($0) }
        if !gone.isEmpty {
            changes.append(.remove(gone))
            for id in gone { forget(id) }
        }
        var prior: String?
        var past = false
        var leaving: [String] = []
        for workspace in all {
            let id = workspace.id
            if listed.contains(id) {
                if past {
                    leaving.append(id)
                    forget(id)
                    continue
                }
                let row = WorkspacePickerRow(workspace)
                if listed.before(id) != prior {
                    changes.append(prior.map { .insert([row], after: $0) } ?? .newest([row]))
                    listed.insert(id, after: prior)
                } else if hashes[id] != row.hashValue {
                    changes.append(.update([row]))
                }
                hashes[id] = row.hashValue
                prior = id
            } else if seen?.contains(id) == true {
                past = true
            } else if !past {
                let row = WorkspacePickerRow(workspace)
                changes.append(prior.map { .insert([row], after: $0) } ?? .newest([row]))
                listed.insert(id, after: prior)
                hashes[id] = row.hashValue
                prior = id
            }
        }
        if !leaving.isEmpty { changes.append(.remove(leaving)) }
        seen = ids
        return changes
    }

    private func forget(_ id: String) {
        listed.remove(id)
        hashes[id] = nil
    }
}

/// Ids in order with O(1) insert, move and remove (the picker's copy of the list's order).
private struct IDOrder {
    private var head: String?
    private var tail: String?
    private var next: [String: String] = [:]
    private var prev: [String: String] = [:]
    private var members: Set<String> = []

    func contains(_ id: String) -> Bool { members.contains(id) }
    func before(_ id: String) -> String? { prev[id] }
    /// The last id (nil: none).
    var last: String? { tail }

    func all() -> [String] {
        var out: [String] = []
        var cursor = head
        while let id = cursor {
            out.append(id)
            cursor = next[id]
        }
        return out
    }

    mutating func append(_ id: String) {
        insert(id, after: tail)
    }

    /// Puts `id` after `anchor` (nil: first), moving it if it is here.
    mutating func insert(_ id: String, after anchor: String?) {
        guard id != anchor else { return }
        remove(id)
        members.insert(id)
        let following = anchor.map { next[$0] } ?? head
        if let anchor { next[anchor] = id } else { head = id }
        prev[id] = anchor
        if let following {
            next[id] = following
            prev[following] = id
        } else {
            tail = id
        }
    }

    mutating func remove(_ id: String) {
        guard members.remove(id) != nil else { return }
        let before = prev.removeValue(forKey: id)
        let after = next.removeValue(forKey: id)
        if let before { next[before] = after } else { head = after }
        if let after { prev[after] = before } else { tail = before }
    }
}

/// Add Tab to Group…: the groups of this workspace.
struct TabGroupPicker: View {
    let groups: [WorkspaceTab.TabGroupRef]
    let pick: (WorkspaceTab.TabGroupRef) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(groups, id: \.id) { group in
                Button {
                    dismiss()
                    pick(group)
                } label: {
                    HStack {
                        Circle().fill(TabGroupChip.color(group.color)).frame(width: 10, height: 10)
                        Text(group.displayName).foregroundStyle(.primary)
                    }
                }
            }
            .navigationTitle("Add Tab to Group")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }
}

/// Reopen Saved Tab Group… / Delete Saved Tab Group…: the Mac's saved groups. A group that
/// is already open can't be reopened (the Mac refuses it too).
struct SavedTabGroupPicker: View {
    let chooser: WorkspaceTabsSource.SavedGroupsChooser
    let pick: (SavedTabGroup) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(chooser.groups) { group in
                let blocked = chooser.action == .reopen && group.isOpen
                Button(role: chooser.action == .delete ? .destructive : nil) {
                    dismiss()
                    pick(group)
                } label: {
                    HStack {
                        Circle().fill(TabGroupChip.color(group.color)).frame(width: 10, height: 10)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(group.displayName).foregroundStyle(chooser.action == .delete ? Color.red : .primary)
                            Text(group.isOpen ? "Open · \(group.summary)" : group.summary)
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(blocked)
                .accessibilityIdentifier("saved-group.\(chooser.action.rawValue).\(group.id)")
            }
            .navigationTitle(chooser.action.sheetTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }
}

#endif
