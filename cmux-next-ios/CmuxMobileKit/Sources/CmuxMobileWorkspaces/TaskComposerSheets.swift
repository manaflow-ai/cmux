#if os(iOS)
import CmuxAgentBrands
import CmuxMobileDesign
import CmuxMobileModel
import CmuxSpinner
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Task Options (classic's): the workspace's name, Chat or Terminal, then where it runs (Mac
/// and folder).
struct TaskComposerOptionsSheet: View {
    @Bindable var creator: WorkspaceCreator
    let sameNames: MacNameDisambiguation
    /// What Start sent (the screen is closing): shown, never edited.
    let sent: TaskDraft?
    let blocker: TaskStartBlocker?
    @Environment(\.dismiss) private var dismiss

    private var draft: TaskDraft { sent ?? creator.taskDraft }
    /// The task's Mac; with no agent set up on any Mac, the Mac it would run on (named, not
    /// "No Mac online", beside the note that says to set up an agent there).
    private var mac: MacDevice? { creator.taskMac(for: draft) ?? creator.targetMac }
    private var folders: [String] { mac.map { creator.taskFolders(on: $0.id) } ?? [] }
    private var folder: String? { mac.flatMap { creator.taskFolder(for: draft, on: $0.id) } }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    nameCard
                    launchCard
                    routeCard
                    if let blocker, [.noFolder, .noMac, .noAgentSetUp].contains(blocker) {
                        Text(blocker.message)
                            .font(theme.type.meta)
                            .foregroundStyle(theme.colors.warning.color)
                            .padding(.horizontal, 16)
                            .accessibilityIdentifier("taskComposer.blocker.options")
                    }
                }
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .frame(maxWidth: 680)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            }
            .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("Task Options")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("taskComposer.options.done")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var nameCard: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("Workspace name (optional)")
                .font(.caption2.weight(.medium))
                .foregroundStyle(theme.colors.label2.color)
            TextField(draft.trimmedPrompt.isEmpty ? "Generated from prompt" : draft.title, text: Binding(
                get: { draft.name }, set: { if sent == nil { creator.taskDraft.name = $0 } }
            ))
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.done)
            .accessibilityLabel("Workspace name")
            .accessibilityIdentifier("taskComposer.name")
        }
        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(card, in: cardShape)
    }

    /// Where the task opens: the agent's chat, or its CLI in a terminal (the composer's
    /// subtitle says which; the next task starts on the same).
    private var launchCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Open in")
                .font(.caption2.weight(.medium))
                .foregroundStyle(theme.colors.label2.color)
            Picker("Open in", selection: Binding(get: { draft.launch }, set: { if sent == nil { creator.taskDraft.launch = $0 } })) {
                ForEach(TaskLaunch.allCases, id: \.self) { launch in
                    Label(launch.title, systemImage: launch.systemImage).tag(launch)
                }
            }
            .pickerStyle(.segmented)
            .disabled(sent != nil)
            .accessibilityIdentifier("taskComposer.launch")
            Text(draft.launch == .chat ? "The agent's chat, with its replies and approvals on this iPhone."
                                       : "The agent's command line in a terminal tab, as on the Mac.")
                .font(theme.type.meta)
                .foregroundStyle(theme.colors.label2.color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(card, in: cardShape)
    }

    private var routeCard: some View {
        VStack(spacing: 0) {
            macRow
            Divider().padding(.leading, 58)
            folderRow
        }
        .padding(.vertical, 4)
        .background(card, in: cardShape)
    }

    @ViewBuilder private var macRow: some View {
        let macs = creator.taskMacs
        if macs.count > 1, let mac {
            Menu {
                Picker("Mac", selection: Binding(get: { mac.id }, set: { if sent == nil { creator.taskDraft.chooseMac($0) } })) {
                    ForEach(macs) { Text(sameNames.displayName($0)).tag($0.id) }
                }
            } label: {
                routeLabel(symbol: "desktopcomputer", title: "Mac", value: sameNames.displayName(mac), chevron: "chevron.up.chevron.down")
            }
            .accessibilityLabel("Mac")
            .accessibilityValue(sameNames.displayName(mac))
            .accessibilityIdentifier("taskComposer.mac")
        } else {
            routeLabel(symbol: "desktopcomputer", title: "Mac", value: mac.map { sameNames.displayName($0) } ?? "No Mac online", chevron: nil)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("taskComposer.mac.only")
        }
    }

    @ViewBuilder private var folderRow: some View {
        if folders.isEmpty {
            routeLabel(symbol: "folder.fill", title: "Folder", value: "None open on this Mac", chevron: nil)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("taskComposer.folder.none")
        } else {
            Menu {
                Picker("Folder", selection: Binding(get: { folder ?? "" }, set: { if sent == nil { creator.taskDraft.directory = $0 } })) {
                    ForEach(folders, id: \.self) { directory in
                        Text(NewWorkspaceButton.folderName(directory)).tag(directory)
                    }
                }
            } label: {
                routeLabel(symbol: "folder.fill", title: "Folder", value: folder ?? "", chevron: "chevron.up.chevron.down", path: true)
            }
            .accessibilityLabel("Folder")
            .accessibilityValue(folder ?? "")
            .accessibilityIdentifier("taskComposer.folder")
        }
    }

    /// Classic's route row: a tinted symbol tile, the field's name over its value.
    private func routeLabel(symbol: String, title: String, value: String, chevron: String?, path: Bool = false) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(theme.colors.accent.color)
                .frame(width: 30, height: 30)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(theme.colors.label2.color)
                Text(value)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(theme.colors.label.color)
                    .lineLimit(1)
                    .truncationMode(path ? .middle : .tail)
            }
            Spacer(minLength: 0)
            if let chevron {
                Image(systemName: chevron)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.colors.label3.color)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
        .contentShape(.rect)
    }

    private var card: Color { Color(uiColor: .secondarySystemGroupedBackground) }
    private var cardShape: RoundedRectangle { RoundedRectangle(cornerRadius: 16, style: .continuous) }
}

/// Drafts (classic's): the saved, unsent tasks but the one the composer holds. A row opens its
/// draft in the composer (the one it held is saved first); swipe to delete; New Draft saves the
/// one held and starts an empty one. The rows are the shared infinite-scroll list's
/// (``PagedList``): read from the saved drafts a page at a time, at most
/// ``TaskDraftsList/window`` of them in memory, and a draft saved while the list is open lands
/// without moving the row being read. The first page is the drafts the store holds, so the sheet
/// slides up with its rows drawn, as the `List` it replaced did.
struct TaskComposerDraftsSheet: View {
    @Bindable var creator: WorkspaceCreator
    let macName: String
    @State private var made = MadeOnce<TaskDraftsList>()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        // Made in the sheet's first body pass, with its first page, and kept while it is open.
        let list = made { TaskDraftsList(store: creator.taskDrafts, excluding: creator.taskDraft.id) }
        NavigationStack {
            Group {
                if !creator.taskDrafts.isLoaded, list.model.phase == .loading {
                    loading
                } else if isEmpty(list.model) {
                    ContentUnavailableView {
                        Label("No Other Drafts", systemImage: "tray")
                    } description: {
                        Text("Leave New Task with a task you haven't started and it's saved here.")
                    }
                    .accessibilityIdentifier("taskComposer.drafts.empty")
                } else {
                    rows(list.model)
                }
            }
            .task { await list.run() }
            .navigationTitle("Drafts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        creator.newTaskDraft()
                        dismiss()
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("New Draft")
                    .disabled(creator.taskDraft.isEmpty)
                    .accessibilityIdentifier("taskComposer.newDraft")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("taskComposer.drafts.done")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    /// No other draft: the store says so before the list's first page is read (so the state shows
    /// at once), and the list says so after (the last one deleted).
    private func isEmpty(_ model: PagedListModel<SavedTaskDraft>) -> Bool {
        guard model.phase != .loading else { return creator.otherTaskDraftCount == 0 }
        return model.total == 0 && model.edge == .end
    }

    private var loading: some View {
        CmuxSpinner(label: Text("Loading drafts…"))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func rows(_ model: PagedListModel<SavedTaskDraft>) -> some View {
        PagedList(model) { draft in
            Button {
                Task {
                    await creator.resumeTaskDraft(draft.id)
                    dismiss()
                }
            } label: {
                TaskComposerDraftRow(draft: draft)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(Color(uiColor: .separator)).frame(height: 1 / 3).padding(.leading, 16)
                    }
            }
            .buttonStyle(.cmuxPressFill)
            .accessibilityIdentifier("taskComposer.draftRow")
        } empty: {
            EmptyView()
        }
        .pagedSwipeActions { draft in
            [PagedListAction("Delete", systemImage: "trash", tint: theme.colors.danger.color, removesRow: true) {
                model.remove(draft.id)
                creator.taskDrafts.delete([draft.id])
            }]
        }
        // A draft saved above the reader (a refused task comes back) lands out of view and counts here.
        .pagedNewestIndicator { newest in
            if newest.unseen > 0 { PagedListNewestPill(newest, direction: .down) }
        }
        .pagedLabels(loading: "Loading drafts…", failure: "Couldn't load drafts")
        .pagedIdentifier("taskComposer.draftsList")
    }
}

/// The drafts list's rows (``TaskComposerDraftsSheet``): a ``PagedListModel`` over the saved
/// drafts that keeps at most ``window`` rows in memory (the rest are ids, their values on disk),
/// and the source it reads (the model holds its source weakly, so this keeps it).
@MainActor
final class TaskDraftsList {
    /// Rows held in memory at most (``PagedListMemory/window(_:)``).
    static let window = 120
    let source: TaskDraftsListSource
    let model: PagedListModel<SavedTaskDraft>

    init(store: TaskDraftStore, excluding: UUID?, window: Int = TaskDraftsList.window,
         pageSize: Int = TaskDraftsListSource.pageSize) {
        source = TaskDraftsListSource(store: store, excluding: excluding, pageSize: pageSize)
        model = PagedListModel(direction: .down, source: source, memory: .window(window))
    }

    /// Follows the saved drafts' changes and reads the first page (from the list's `.task`). The
    /// first page was on hand when the model was made (``TaskDraftsListSource/firstPageNow()``),
    /// so this read lands over the rows shown, as a refresh does; a list made before the store's
    /// first read shows its rows from it.
    func run() async {
        async let follows: Void = model.listen()
        await model.loadFirst()
        await follows
    }
}

/// Where the drafts list reads: the saved drafts a page at a time, newest first, without the one
/// the composer holds, and each save or delete as it happens.
@MainActor
final class TaskDraftsListSource: PagedListSource {
    typealias Item = SavedTaskDraft
    /// Drafts per page.
    static let pageSize = 50
    let store: TaskDraftStore
    /// The draft the composer holds: never listed.
    let excluding: UUID?
    let pageSize: Int
    /// The store's changes, followed from the moment the list is made: a save that lands while
    /// the first page is read still reaches the list. The first ``changes()`` takes it; a later
    /// one (the list's task run again) follows the store anew.
    private var saved: AsyncStream<TaskDraftChange>?

    init(store: TaskDraftStore, excluding: UUID?, pageSize: Int = TaskDraftsListSource.pageSize) {
        self.store = store
        self.excluding = excluding
        self.pageSize = pageSize
        saved = store.changes()
    }

    /// The drafts the store holds (its newest): the sheet's first frame draws them.
    func firstPageNow() -> PagedListPage<SavedTaskDraft>? {
        store.firstPageNow(limit: pageSize, excluding: excluding).map { PagedListPage(items: $0.drafts, nextCursor: $0.next?.string) }
    }

    func page(after cursor: String?) async throws -> PagedListPage<SavedTaskDraft> {
        let page = await store.page(after: cursor.flatMap(TaskDraftCursor.init(string:)), limit: pageSize, excluding: excluding)
        return PagedListPage(items: page.drafts, nextCursor: page.next?.string)
    }

    func changes() -> AsyncStream<[PagedListChange<SavedTaskDraft>]> {
        let saved = self.saved ?? store.changes()
        self.saved = nil
        let excluding = excluding
        return AsyncStream { continuation in
            let task = Task { @MainActor in
                for await change in saved {
                    switch change {
                    case .saved(let draft):
                        // A save lists first (the newest); the composer's own draft never lists.
                        continuation.yield(draft.id == excluding ? [.remove([draft.id])] : [.newest([draft])])
                    case .deleted(let ids):
                        continuation.yield([.remove(Array(ids))])
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// A draft's row: its prompt's first line and when it was saved, then its agents, folder and
/// photo count.
struct TaskComposerDraftRow: View {
    let draft: SavedTaskDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(draft.title)
                    .font(.body.weight(.medium))
                    .lineLimit(2)
                    .foregroundStyle(draft.hasPrompt ? theme.colors.label.color : theme.colors.label2.color)
                Spacer(minLength: 8)
                Text(draft.updatedAt, format: .relative(presentation: .named))
                    .font(.caption)
                    .foregroundStyle(theme.colors.label2.color)
                    .layoutPriority(1)
            }
            if !subtitle.isEmpty || !draft.imageIDs.isEmpty || !draft.files.isEmpty {
                HStack(spacing: 6) {
                    if !subtitle.isEmpty { Text(subtitle).lineLimit(1) }
                    if !draft.imageIDs.isEmpty {
                        Label("\(draft.imageIDs.count)", systemImage: "photo")
                            .labelStyle(.titleAndIcon)
                            .layoutPriority(1)
                    }
                    if !draft.files.isEmpty {
                        Label("\(draft.files.count)", systemImage: "doc")
                            .labelStyle(.titleAndIcon)
                            .layoutPriority(1)
                    }
                }
                .font(.caption)
                .foregroundStyle(theme.colors.label2.color)
            }
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    private var subtitle: String {
        var parts = draft.picks.isEmpty ? ["Default agent"] : draft.picks.map { $0.name ?? WorkspaceCreator.agentTitle($0.harness) }
        parts.append(draft.launch.title)
        if let directory = draft.directory, !directory.isEmpty { parts.append(NewWorkspaceButton.folderName(directory)) }
        return parts.joined(separator: " · ")
    }
}
#endif
