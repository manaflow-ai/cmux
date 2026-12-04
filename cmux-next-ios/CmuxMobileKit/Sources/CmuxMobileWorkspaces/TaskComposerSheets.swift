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
    private var mac: MacDevice? { creator.taskMac(for: draft) }
    private var folders: [String] { mac.map { creator.taskFolders(on: $0.id) } ?? [] }
    private var folder: String? { mac.flatMap { creator.taskFolder(for: draft, on: $0.id) } }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    nameCard
                    launchCard
                    routeCard
                    if let blocker, blocker == .noFolder || blocker == .noMac {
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
/// one held and starts an empty one. A SwiftUI `List` as shipped: its rows are the drafts the store
/// holds in memory (its newest, ``TaskDraftStore/memoryLimit``), then older ones read from disk a
/// page at a time as the last row comes on screen.
struct TaskComposerDraftsSheet: View {
    @Bindable var creator: WorkspaceCreator
    let macName: String
    /// Drafts read from disk past the ones the store holds, oldest last.
    @State private var older: [SavedTaskDraft] = []
    @State private var readingOlder = false
    /// The last row came on screen while a read ran: read the next page when it ends.
    @State private var wantsMore = false
    /// The store's held drafts changed while a read ran: read the older rows again when it ends.
    @State private var needsReread = false
    /// Drafts deleted while the sheet is open: a page read that started before the delete lands
    /// without them.
    @State private var deleted: Set<UUID> = []
    @Environment(\.dismiss) private var dismiss

    /// Drafts per page read from disk.
    static let pageSize = 50

    var body: some View {
        NavigationStack {
            Group {
                let drafts = Self.rows(held: creator.taskDrafts.drafts, older: older, excluding: creator.taskDraft.id)
                if !creator.taskDrafts.isLoaded {
                    CmuxSpinner(label: Text("Loading drafts…"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if drafts.isEmpty, creator.otherTaskDraftCount == 0 {
                    ContentUnavailableView {
                        Label("No Other Drafts", systemImage: "tray")
                    } description: {
                        Text("Leave New Task with a task you haven't started and it's saved here.")
                    }
                    .accessibilityIdentifier("taskComposer.drafts.empty")
                } else {
                    List {
                        ForEach(drafts) { draft in
                            Button {
                                Task {
                                    await creator.resumeTaskDraft(draft.id)
                                    dismiss()
                                }
                            } label: {
                                TaskComposerDraftRow(draft: draft)
                            }
                            .buttonStyle(.cmuxPressFill)
                            .accessibilityIdentifier("taskComposer.draftRow")
                            .onAppear {
                                if draft.id == drafts.last?.id { readOlder(after: draft, shown: drafts.count) }
                            }
                        }
                        .onDelete { offsets in
                            let ids = Set(offsets.map { drafts[$0].id })
                            deleted.formUnion(ids)
                            older.removeAll { ids.contains($0.id) }
                            creator.taskDrafts.delete(ids)
                        }
                    }
                    .accessibilityIdentifier("taskComposer.draftsList")
                    // Every draft held was deleted and older ones wait on disk: read them.
                    .onChange(of: drafts.isEmpty, initial: true) { _, empty in
                        if empty { readOlder(after: nil, shown: 0) }
                    }
                    // A draft saved while the sheet is open pushes the store's oldest held draft out of
                    // memory; it sits on disk before the older rows read so far, so read them again.
                    .onChange(of: creator.taskDrafts.drafts.last?.id) { _, _ in
                        if !older.isEmpty { rereadOlder() }
                    }
                }
            }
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

    /// The list's rows: the drafts the store holds, newest first, then the older ones read from
    /// disk that it does not hold, never the one the composer holds.
    static func rows(held: [SavedTaskDraft], older: [SavedTaskDraft], excluding: UUID?) -> [SavedTaskDraft] {
        var seen = Set<UUID>()
        var rows: [SavedTaskDraft] = []
        rows.reserveCapacity(held.count + older.count)
        for draft in held + older where draft.id != excluding && seen.insert(draft.id).inserted {
            rows.append(draft)
        }
        return rows
    }

    /// The last row came on screen (nil: no row is left): the next page past it is read from disk
    /// (off the main thread, in the store), when more drafts are saved than the list shows.
    private func readOlder(after last: SavedTaskDraft?, shown: Int) {
        guard creator.otherTaskDraftCount > shown else { return }
        guard !readingOlder else { wantsMore = true; return }
        readingOlder = true
        let store = creator.taskDrafts
        let excluding = creator.taskDraft.id
        Task {
            let page = await store.page(after: last.map { TaskDraftCursor($0) }, limit: Self.pageSize, excluding: excluding)
            older = Self.olderRows(older + page.drafts, deleted: deleted, excluding: excluding)
            finishRead()
        }
    }

    /// The older rows again from just past the store's oldest held draft, through the last one
    /// shown: the drafts that left memory lead them, and none shown is dropped.
    private func rereadOlder() {
        guard !readingOlder else { needsReread = true; return }
        readingOlder = true
        let store = creator.taskDrafts
        let excluding = creator.taskDraft.id
        let after = store.drafts.last.map { TaskDraftCursor($0) }
        let shown = older
        Task {
            let page = await store.page(after: after, limit: shown.count + Self.pageSize, excluding: excluding)
            older = Self.reread(page.drafts, shown: shown, deleted: deleted, excluding: excluding)
            finishRead()
        }
    }

    /// Older rows after a page read: once each, without the drafts deleted meanwhile or the one
    /// the composer holds.
    static func olderRows(_ rows: [SavedTaskDraft], deleted: Set<UUID>, excluding: UUID?) -> [SavedTaskDraft] {
        Self.rows(held: [], older: rows.filter { !deleted.contains($0.id) }, excluding: excluding)
    }

    /// The older rows read again (`page`, from past the store's oldest held draft): through the
    /// last row that was shown, so the drafts a save pushed out of memory lead and none shown is
    /// lost; when that row is gone, as many as were shown and one more.
    static func reread(_ page: [SavedTaskDraft], shown: [SavedTaskDraft], deleted: Set<UUID>,
                       excluding: UUID?) -> [SavedTaskDraft] {
        let through: ArraySlice<SavedTaskDraft>
        if let last = shown.last?.id, let end = page.firstIndex(where: { $0.id == last }) {
            through = page[...end]
        } else {
            through = page.prefix(shown.count + 1)
        }
        return olderRows(Array(through), deleted: deleted, excluding: excluding)
    }

    /// A read ended: read the older rows again when the held ones changed meanwhile, else past
    /// the last row when it came on screen meanwhile.
    private func finishRead() {
        readingOlder = false
        if needsReread {
            needsReread = false
            if !older.isEmpty { rereadOlder(); return }
        }
        guard wantsMore else { return }
        wantsMore = false
        let rows = Self.rows(held: creator.taskDrafts.drafts, older: older, excluding: creator.taskDraft.id)
        readOlder(after: rows.last, shown: rows.count)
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
