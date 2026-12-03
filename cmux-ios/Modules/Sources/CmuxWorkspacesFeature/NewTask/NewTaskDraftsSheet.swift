import CmuxDesignSystem
import CmuxDomain
import CmuxFeatureKit
import CmuxPagedList
import SwiftUI

/// Drafts: the saved, unsent tasks but the one the composer holds. A row opens its draft in the
/// composer (the one it held is saved first); swipe to delete; New Draft saves the one held and
/// starts an empty one. The rows are a paged list, so any number of drafts costs the same memory.
struct NewTaskDraftsSheet: View {
    let model: NewTaskModel
    /// Made with the sheet and kept while it is open.
    @State private var feed: PagedFeed<NewTaskDraftSummary>
    @Environment(\.dismiss) private var dismiss

    /// Rows held in memory at most.
    static let window = 120

    init(model: NewTaskModel) {
        self.model = model
        _feed = State(initialValue: PagedFeed<NewTaskDraftSummary>(
            model.source.drafts.list(excluding: model.draft.id), memory: .window(Self.window)
        ))
    }

    var body: some View {
        let list = feed.model
        NavigationStack {
            Group {
                if !model.source.drafts.isLoaded, list.phase == .loading {
                    loading
                } else if isEmpty(list) {
                    ContentUnavailableView {
                        Label("No Other Drafts", systemImage: "tray")
                    } description: {
                        Text("Leave New Task with a task you haven't started and it's saved here.")
                    }
                    .accessibilityIdentifier("taskComposer.drafts.empty")
                } else {
                    rows(list)
                }
            }
            .task { await feed.run() }
            .navigationTitle("Drafts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        model.leave(keep: true)
                        dismiss()
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("New Draft")
                    .disabled(model.draft.isEmpty)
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

    /// No other draft: the count says so before the list's first page is read (so the state
    /// shows at once), and the list says so after (the last one deleted).
    private func isEmpty(_ list: PagedListModel<NewTaskDraftSummary>) -> Bool {
        guard list.phase != .loading else { return model.otherDraftCount == 0 }
        return list.total == 0 && list.edge == .end
    }

    private var loading: some View {
        VStack(spacing: Spacing.s) {
            Spinner().accessibilityHidden(true)
            Text("Loading drafts…").foregroundStyle(Palette.label2)
        }
        .accessibilityElement(children: .combine)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func rows(_ list: PagedListModel<NewTaskDraftSummary>) -> some View {
        PagedList(list) { draft in
            Button {
                Task {
                    _ = await model.resume(draft.id)
                    dismiss()
                }
            } label: {
                NewTaskDraftRow(draft: draft)
                    .padding(.horizontal, Spacing.l)
                    .padding(.vertical, NewTaskSizing.draftRowVertical)
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(NewTaskPalette.separator).frame(height: NewTaskSizing.draftSeparator).padding(.leading, Spacing.l)
                    }
            }
            .buttonStyle(.pressFill)
            .accessibilityIdentifier("taskComposer.draftRow")
        } empty: {
            EmptyView()
        }
        .pagedSwipeActions { draft in
            [PagedListAction("Delete", systemImage: "trash", tint: Palette.danger.color, removesRow: true) {
                list.remove(draft.id)
                model.source.drafts.delete([draft.id])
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

/// A draft's row: its prompt's first line and when it was saved, then its agents, where it opens,
/// its folder, and how many photos and files it has.
struct NewTaskDraftRow: View {
    let draft: NewTaskDraftSummary

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(alignment: .firstTextBaseline) {
                Text(draft.title)
                    .font(NewTaskTypeface.draftTitle)
                    .lineLimit(2)
                    .foregroundStyle(draft.hasPrompt ? Palette.label : Palette.label2)
                Spacer(minLength: Spacing.s)
                Text(draft.updatedAt, format: .relative(presentation: .named))
                    .font(NewTaskTypeface.draftMeta)
                    .foregroundStyle(Palette.label2)
                    .layoutPriority(1)
            }
            if !subtitle.isEmpty || !draft.imageIDs.isEmpty || !draft.files.isEmpty {
                HStack(spacing: Spacing.tight) {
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
                .font(NewTaskTypeface.draftMeta)
                .foregroundStyle(Palette.label2)
            }
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    private var subtitle: String {
        var parts = draft.picks.isEmpty ? ["Default agent"] : draft.picks.map { $0.name ?? NewTaskWords.agentTitle($0.agentID) }
        parts.append(draft.launch.title)
        if let directory = draft.directory, !directory.isEmpty { parts.append(NewTaskWords.folderName(directory)) }
        return parts.joined(separator: " · ")
    }
}
