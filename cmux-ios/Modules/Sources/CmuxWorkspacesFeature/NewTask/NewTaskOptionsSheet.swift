import CmuxDesignSystem
import CmuxDomain
import SwiftUI

/// Task Options: the workspace's name, Chat or Terminal, then where the task runs (Mac and
/// folder). While a start is under way it shows what was sent and edits nothing.
struct NewTaskOptionsSheet: View {
    @Bindable var model: NewTaskModel
    @Environment(\.dismiss) private var dismiss

    private var draft: NewTaskDraft { model.shown }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.m) {
                    nameCard
                    launchCard
                    routeCard
                    if let blocker = model.blocker, blocker == .noFolder || blocker == .noMac {
                        Text(blocker.message)
                            .font(Typeface.meta)
                            .foregroundStyle(Palette.warning)
                            .padding(.horizontal, Spacing.l)
                            .accessibilityIdentifier("taskComposer.blocker.options")
                    }
                }
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .frame(maxWidth: NewTaskSizing.optionsMaxWidth)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, Spacing.xl)
                .padding(.vertical, Spacing.l)
            }
            .background(NewTaskPalette.sheetGround.ignoresSafeArea())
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
        VStack(alignment: .leading, spacing: NewTaskSizing.optionsNameGap) {
            Text("Workspace name (optional)")
                .font(NewTaskTypeface.optionsCaption)
                .foregroundStyle(Palette.label2)
            TextField(draft.trimmedPrompt.isEmpty ? "Generated from prompt" : draft.title, text: Binding(
                get: { draft.name }, set: { if !model.isSent { model.draft.name = $0 } }
            ))
            .font(NewTaskTypeface.optionsValue)
            .lineLimit(1)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.done)
            .accessibilityLabel("Workspace name")
            .accessibilityIdentifier("taskComposer.name")
        }
        .frame(maxWidth: .infinity, minHeight: NewTaskSizing.optionsRow, alignment: .leading)
        .padding(.horizontal, Spacing.l)
        .padding(.vertical, Spacing.tight)
        .background(NewTaskPalette.sheetCard, in: cardShape)
    }

    /// Where the task opens: the agent's chat, or its command line in a terminal (the composer's
    /// subtitle says which; the next task starts on the same).
    private var launchCard: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Text("Open in")
                .font(NewTaskTypeface.optionsCaption)
                .foregroundStyle(Palette.label2)
            Picker("Open in", selection: Binding(get: { draft.launch }, set: { if !model.isSent { model.draft.launch = $0 } })) {
                ForEach(NewTaskLaunch.allCases, id: \.self) { launch in
                    Label(launch.title, systemImage: launch.symbol).tag(launch)
                }
            }
            .pickerStyle(.segmented)
            .disabled(model.isSent)
            .accessibilityIdentifier("taskComposer.launch")
            Text(draft.launch == .chat ? "The agent's chat, with its replies and approvals on this iPhone."
                                       : "The agent's command line in a terminal tab, as on the Mac.")
                .font(Typeface.meta)
                .foregroundStyle(Palette.label2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Spacing.l)
        .padding(.vertical, Spacing.m)
        .background(NewTaskPalette.sheetCard, in: cardShape)
    }

    private var routeCard: some View {
        VStack(spacing: 0) {
            macRow
            Divider().padding(.leading, NewTaskSizing.optionsDividerInset)
            folderRow
        }
        .padding(.vertical, Spacing.xs)
        .background(NewTaskPalette.sheetCard, in: cardShape)
    }

    @ViewBuilder private var macRow: some View {
        let macs = model.source.macs
        if macs.count > 1, let mac = model.mac {
            Menu {
                Picker("Mac", selection: Binding(get: { mac.id }, set: { if !model.isSent { model.draft.chooseMac($0) } })) {
                    ForEach(macs) { Text($0.name).tag($0.id) }
                }
            } label: {
                routeLabel(symbol: "desktopcomputer", title: "Mac", value: mac.name, chevron: "chevron.up.chevron.down")
            }
            .accessibilityLabel("Mac")
            .accessibilityValue(mac.name)
            .accessibilityIdentifier("taskComposer.mac")
        } else {
            routeLabel(symbol: "desktopcomputer", title: "Mac", value: model.mac?.name ?? "No Mac online", chevron: nil)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("taskComposer.mac.only")
        }
    }

    @ViewBuilder private var folderRow: some View {
        let folders = model.folders
        if folders.isEmpty {
            routeLabel(symbol: "folder.fill", title: "Folder", value: "None open on this Mac", chevron: nil)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("taskComposer.folder.none")
        } else {
            Menu {
                Picker("Folder", selection: Binding(get: { model.folder ?? "" }, set: { if !model.isSent { model.draft.directory = $0 } })) {
                    ForEach(folders, id: \.self) { directory in
                        Text(NewTaskWords.folderName(directory)).tag(directory)
                    }
                }
            } label: {
                routeLabel(symbol: "folder.fill", title: "Folder", value: model.folder ?? "", chevron: "chevron.up.chevron.down", path: true)
            }
            .accessibilityLabel("Folder")
            .accessibilityValue(model.folder ?? "")
            .accessibilityIdentifier("taskComposer.folder")
        }
    }

    /// A route row: a symbol, the field's name over its value, and a chevron when it opens a menu.
    private func routeLabel(symbol: String, title: String, value: String, chevron: String?, path: Bool = false) -> some View {
        HStack(spacing: Spacing.m) {
            Image(systemName: symbol)
                .font(NewTaskTypeface.optionsSymbol)
                .foregroundStyle(Palette.accent)
                .frame(width: NewTaskSizing.optionsSymbolTile, height: NewTaskSizing.optionsSymbolTile)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(title)
                    .font(NewTaskTypeface.optionsCaption)
                    .foregroundStyle(Palette.label2)
                Text(value)
                    .font(NewTaskTypeface.optionsValue)
                    .foregroundStyle(Palette.label)
                    .lineLimit(1)
                    .truncationMode(path ? .middle : .tail)
            }
            Spacer(minLength: 0)
            if let chevron {
                Image(systemName: chevron)
                    .font(NewTaskTypeface.optionsChevron)
                    .foregroundStyle(Palette.label3)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, Spacing.l)
        .frame(maxWidth: .infinity, minHeight: NewTaskSizing.optionsRow, alignment: .leading)
        .contentShape(.rect)
    }

    private var cardShape: RoundedRectangle { RoundedRectangle(cornerRadius: NewTaskSizing.optionsCard, style: .continuous) }
}
