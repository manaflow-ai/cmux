#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

private func isPresented<T>(_ item: Binding<T?>) -> Binding<Bool> {
    Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
}

/// Rename Workspace's question, the same from the workspace's row in Workspaces and from the tab
/// grid's More: the name in a field, Cancel and Rename.
struct WorkspaceRenameAlert: ViewModifier {
    @Binding var renaming: Workspace?
    @Binding var text: String
    let rename: (Workspace, String) -> Void

    func body(content: Content) -> some View {
        content.alert(WorkspaceActionCopy.renameQuestion, isPresented: isPresented($renaming), presenting: renaming) { ws in
            TextField("Name", text: $text)
                // Names and prompts are code-like: no autocorrect, no capitals (full verify D5).
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .submitLabel(.done)
            Button("Cancel", role: .cancel) {}
            Button(WorkspaceActionCopy.renameConfirm) { rename(ws, text) }
                .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
                .keyboardShortcut(.defaultAction)
        }
    }
}

/// Move Workspace to New Group's question: the group's name (the Mac's "New Group" when none is
/// given), Cancel and Create.
struct WorkspaceNewGroupAlert: ViewModifier {
    @Binding var workspace: Workspace?
    @Binding var name: String
    let create: (Workspace, String) -> Void

    func body(content: Content) -> some View {
        content.alert(WorkspaceActionCopy.moveToNewGroupTitle, isPresented: isPresented($workspace), presenting: workspace) { (ws: Workspace) in
            TextField(MacWorkspaceGroup.newGroupName, text: $name)
                // Names and prompts are code-like: no autocorrect, no capitals (full verify D5).
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            Button("Cancel", role: .cancel) {}
            Button("Create") { create(ws, name) }
                .keyboardShortcut(.defaultAction)
        }
    }
}

/// Close Workspace's question, on the view it points at (the row in Workspaces, More in the tab
/// grid): which workspace, where its tabs close, the destructive Close Workspace and Cancel.
struct WorkspaceCloseDialog: ViewModifier {
    @Binding var closing: Workspace?
    let macName: (Workspace) -> String?
    let close: (Workspace) -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog(closing.map { WorkspaceActionCopy.closeQuestion($0.title) } ?? "", isPresented: isPresented($closing),
                                   titleVisibility: .visible, presenting: closing) { ws in
            Button(WorkspaceActionCopy.closeTitle, role: .destructive) {
                CmuxMobileTheme.standard.haptics.impactLight()
                close(ws)
            }
            Button("Cancel", role: .cancel) {}
        } message: { ws in
            Text(WorkspaceActionCopy.closeMessage(macName: macName(ws)))
        }
    }
}

/// The questions the tab grid's More asks about the workspace (`WorkspaceTabsSource.runWorkspaceAction`), and
/// its icon picker, over the workspace's screen: the grid stays under them, and Rename works with the grid shown.
struct WorkspaceMenuQuestions: ViewModifier {
    let source: WorkspaceTabsSource
    /// More's side: the bar's own item under a host bar, else the kit's circle (`overviewTopControl`).
    var moreSize: CGFloat = 36
    @State private var renameText = ""
    @State private var groupName = ""

    func body(content: Content) -> some View {
        content
            // The field starts with the name, as from the row (the list's `startRename`).
            .onChange(of: source.renamingWorkspace?.id) { _, id in
                if id != nil { renameText = source.renamingWorkspace?.title ?? "" }
            }
            .onChange(of: source.groupingWorkspace?.id) { _, id in
                if id != nil { groupName = "" }
            }
            .modifier(WorkspaceRenameAlert(renaming: Binding(get: { source.renamingWorkspace }, set: { source.renamingWorkspace = $0 }),
                                           text: $renameText) { ws, text in source.renameWorkspace(ws, to: text) })
            .modifier(WorkspaceNewGroupAlert(workspace: Binding(get: { source.groupingWorkspace }, set: { source.groupingWorkspace = $0 }),
                                             name: $groupName) { ws, name in source.moveWorkspaceToNewGroup(ws, name: name) })
            // Set Icon…: the Workspaces row's picker.
            .sheet(item: Binding(get: { source.choosingWorkspaceIcon }, set: { source.choosingWorkspaceIcon = $0 })) { ws in
                WorkspaceIconPicker(workspace: ws) { icon in source.creator?.setIcon(ws, icon) }
            }
            // Asked where More is, so the question points at the control that opened it: the top
            // row's trailing end, 20 pt in and 4 pt down (the kit's top row and the bar's item).
            .overlay(alignment: .topTrailing) {
                Color.clear
                    .frame(width: moreSize, height: moreSize)
                    .padding(.trailing, 20)
                    .padding(.top, 4)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .modifier(WorkspaceCloseDialog(closing: Binding(get: { source.closingWorkspace }, set: { source.closingWorkspace = $0 }),
                                                   macName: { ws in source.store.teams.flatMap(\.macs).first { $0.id == ws.macID }?.name }) { ws in source.closeWorkspace(ws) })
            }
    }
}
#endif
