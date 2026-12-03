import CmuxDesignSystem
import CmuxDomain
import SwiftUI

/// New Task: a full-screen prompt canvas, and above the keyboard one row of controls (Task
/// Options, attach, the agents and their settings as pills, Start). Drafts sit in the bar;
/// leaving with an unsent task offers to save it there.
///
/// Several agents can run one task (one workspace each, each with its own settings), on the
/// agents and models the Mac lists; a start the Mac refuses comes back with the Mac's reason.
struct NewTaskScreen: View {
    @Bindable var model: NewTaskModel
    /// Runs after Start with the workspaces it made.
    let started: @MainActor ([Workspace]) -> Void
    /// Closes the screen (its cover).
    let close: @MainActor () -> Void
    @Environment(\.scenePhase) private var scenePhase

    @State private var attaching = NewTaskAttaching()
    @State private var showsOptions = false
    @State private var showsDrafts = false
    @State private var confirmsLeave = false
    @FocusState private var promptFocused: Bool

    private var draft: NewTaskDraft { model.shown }

    var body: some View {
        NavigationStack {
            canvas
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    NewTaskAccessory(model: model, attaching: attaching, showOptions: { showsOptions = true }, start: start)
                }
                .background(Palette.bg.color.ignoresSafeArea())
                .navigationTitle(title)
                .navigationSubtitle(subtitle)
                .navigationBarTitleDisplayMode(.inline)
                // The title's menu: rename the task in place.
                .toolbarTitleMenu {
                    RenameButton()
                        .disabled(model.isSent)
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(action: leave) {
                            Image(systemName: "chevron.left")
                        }
                        .accessibilityLabel("Back")
                        .accessibilityIdentifier("taskComposer.cancel")
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button { showsDrafts = true } label: {
                            Image(systemName: model.otherDraftCount == 0 ? "tray" : "tray.full")
                        }
                        .accessibilityLabel("Drafts")
                        .accessibilityValue(model.otherDraftCount == 0 ? "" : "\(model.otherDraftCount)")
                        .accessibilityIdentifier("taskComposer.drafts")
                    }
                }
                .sheet(isPresented: $showsOptions) {
                    NewTaskOptionsSheet(model: model)
                }
                .sheet(isPresented: $showsDrafts) {
                    NewTaskDraftsSheet(model: model)
                }
                .alert("Save this task as a draft?", isPresented: $confirmsLeave) {
                    Button("Save Draft") { finishLeaving(keep: true) }
                        .accessibilityIdentifier("taskComposer.leave.save")
                    Button("Delete Draft", role: .destructive) { finishLeaving(keep: false) }
                        .accessibilityIdentifier("taskComposer.leave.delete")
                    Button("Cancel", role: .cancel) {}
                }
                .modifier(NewTaskAttachPickers(model: model, attaching: attaching))
        }
        .task(id: model.mac?.id) {
            await model.reload()
            #if DEBUG
            await debugAfterOffer()
            #endif
        }
        .task { await model.source.drafts.load() }
        .onAppear {
            model.opened()
            promptFocused = true
        }
        // A sheet takes the keyboard away (it would cover the sheet's rows); closing it brings
        // the keyboard back.
        .onChange(of: showsOptions) { _, open in promptFocused = !open }
        .onChange(of: showsDrafts) { _, open in promptFocused = !open }
        // Leaving the app saves the draft (the app may not come back): Drafts has it.
        .onChange(of: scenePhase) { _, now in if now != .active, !model.isSent { model.saveDraft() } }
    }

    // MARK: Canvas

    private var canvas: some View {
        ZStack(alignment: .topLeading) {
            if draft.prompt.isEmpty {
                Text(placeholder)
                    .font(NewTaskTypeface.prompt)
                    .foregroundStyle(Palette.label3)
                    // On the editor's first line.
                    .padding(.top, NewTaskSizing.placeholderTop)
                    .padding(.horizontal, NewTaskSizing.placeholderSide)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            TextEditor(text: prompt)
                .font(NewTaskTypeface.prompt)
                .scrollContentBackground(.hidden)
                .focused($promptFocused)
                .padding(.horizontal, Spacing.xl)
                .padding(.vertical, NewTaskSizing.canvasVertical)
                .accessibilityLabel("Task")
                .accessibilityHint(placeholder)
                .accessibilityIdentifier("taskComposer.prompt")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var placeholder: String {
        model.folder.map { "Describe a coding task in \(NewTaskWords.folderName($0))" } ?? "Describe a task"
    }

    /// Reads what the screen shows, writes the composer's task.
    private var prompt: Binding<String> {
        Binding(get: { draft.prompt }, set: { if !model.isSent { model.draft.prompt = $0 } })
    }

    /// The task's name as its workspace gets it: the typed name, else the prompt's first line,
    /// else New Task. Renamed in place from the title's menu (an unchanged rename keeps it
    /// following the prompt).
    private var title: Binding<String> {
        Binding(get: { draft.title }, set: { name in
            guard !model.isSent else { return }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed != draft.title else { return }
            model.draft.name = trimmed
        })
    }

    /// Where the task opens and in which folder: "Terminal · cmux".
    private var subtitle: String {
        [draft.launch.title, model.folder.map(NewTaskWords.folderName)].compactMap { $0 }.joined(separator: " · ")
    }

    // MARK: Actions

    /// Back: with an unsent task not saved as it is, ask (Save Draft / Delete Draft).
    private func leave() {
        guard model.needsSaving else {
            finishLeaving(keep: true)
            return
        }
        confirmsLeave = true
    }

    private func finishLeaving(keep: Bool) {
        model.leave(keep: keep)
        close()
    }

    private func start() {
        guard !attaching.isReading else { return }
        Task {
            guard let made = await model.start() else {
                Haptics.warning()
                return
            }
            Haptics.send()
            close()
            started(made)
        }
    }

    #if DEBUG
    /// What the launch arguments ask for once the Mac's agents are read (`NewTaskDebugLaunch`).
    private func debugAfterOffer() async {
        guard let debug = NewTaskDebugLaunch.takeAfterOffer() else { return }
        debug.pick(in: model)
        switch debug.sheet {
        case "options": showsOptions = true
        case "drafts": showsDrafts = true
        case "leave": confirmsLeave = true
        default: break
        }
        if debug.startsAtOnce { start() }
    }
    #endif
}
