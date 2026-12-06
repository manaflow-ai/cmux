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
                // Move Tab…: New Workspace first (the Mac's Move Tab to New Workspace), then the
                // Mac's other workspaces.
                WorkspacePicker(tab: tab, workspaces: source.otherWorkspaces, title: "Move Tab",
                                newWorkspace: source.movesToNewWorkspace ? { Task { await source.move(tab.id, to: nil) } } : nil) { destination in
                    Task { await source.move(tab.id, to: destination) }
                }
                .presentationDetents([.medium, .large])
            }
            .sheet(item: Binding(get: { source.addingToGroupTab }, set: { source.addingToGroupTab = $0 })) { tab in
                // Add Tab to Group…: New Tab Group first (a group of this tab alone), then the
                // workspace's groups.
                TabGroupPicker(groups: source.groups(besides: tab),
                               newGroup: tab.isPinned ? nil : { Task { await source.editGroup(.create, tab.id) } }) { group in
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

/// Move Tab… (and Move Tab Group to Workspace…): New Workspace when `newWorkspace` is given, then
/// the other workspaces on this Mac.
struct WorkspacePicker: View {
    let tab: WorkspaceTab
    let workspaces: [Workspace]
    var title = "Move Tab to Workspace"
    /// Move Tab to New Workspace, the chooser's first row; nil: only the workspaces.
    var newWorkspace: (() -> Void)? = nil
    let pick: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let newWorkspace {
                    Section {
                        Button {
                            dismiss()
                            newWorkspace()
                        } label: {
                            Label("New Workspace", systemImage: "plus.rectangle.on.rectangle").foregroundStyle(.primary)
                        }
                        .accessibilityIdentifier("move-to.new")
                    }
                }
                Section {
                    ForEach(workspaces) { workspace in
                        Button {
                            dismiss()
                            pick(workspace.id)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(workspace.title).foregroundStyle(.primary)
                                if !workspace.directory.isEmpty {
                                    Text(workspace.directory).font(.footnote).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                                }
                            }
                        }
                        .accessibilityIdentifier("move-to.\(workspace.id)")
                    }
                }
            }
            .overlay {
                // The last other workspace closed while the sheet was open.
                if workspaces.isEmpty, newWorkspace == nil {
                    ContentUnavailableView("No Other Workspaces", systemImage: "rectangle.stack",
                                           description: Text("Open another workspace on this Mac to move tabs to it."))
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }
}

/// Add Tab to Group…: New Tab Group when `newGroup` is given, then the groups of this workspace.
struct TabGroupPicker: View {
    let groups: [WorkspaceTab.TabGroupRef]
    /// New Tab Group (a group of the tab alone), the chooser's first row; nil: only the groups.
    var newGroup: (() -> Void)? = nil
    let pick: (WorkspaceTab.TabGroupRef) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let newGroup {
                    Section {
                        Button {
                            dismiss()
                            newGroup()
                        } label: {
                            Label(TabGroupEdit.create.title, systemImage: "rectangle.badge.plus").foregroundStyle(.primary)
                        }
                        .accessibilityIdentifier("add-to-group.new")
                    }
                }
                Section {
                    ForEach(groups, id: \.id) { group in
                        Button {
                            dismiss()
                            pick(group)
                        } label: {
                            HStack {
                                Circle().fill(TabGroupChip.color(group.color)).frame(width: 10, height: 10)
                                Text(group.displayName).foregroundStyle(.primary)
                            }
                        }
                        .accessibilityIdentifier("add-to-group.\(group.id)")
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
