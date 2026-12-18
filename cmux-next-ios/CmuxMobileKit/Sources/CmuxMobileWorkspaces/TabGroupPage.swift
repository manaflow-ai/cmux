#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileSupport
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// A tab group's actions: the Mac's group chip menu (`TabGroupActionCatalog`), pushed from a
/// member's menu (Tab Group: <name>…; swipe back returns). Its tabs, then Appearance (Rename,
/// Color, Icon, Collapse), New Tab in Group, the moves, and Pin / Ungroup / Close. Each change is
/// the Mac's own request; the page shows what the Mac lists, and pops when the group is gone.
struct TabGroupPage: View {
    let source: WorkspaceTabsSource
    let groupID: String
    @Environment(\.dismiss) private var dismiss
    @State private var renaming = false
    @State private var name = ""
    @State private var choosingEmoji = false
    @State private var emojiText = ""
    @State private var choosingWorkspace = false

    var body: some View {
        // The page and its menus (Color, Icon, Move to Split) from a snapshot of the group
        // (`TabGroupModel`): the workspace it is read from changes with every Mac publish (agents
        // at work), and a page that read it rebuilt an open menu each time.
        let source = source
        let groupID = groupID
        MenuSnapshotHost(read: { TabGroupModel(source, groupID: groupID) }) { model, _ in
            page(model)
        }
    }

    private func page(_ model: TabGroupModel) -> some View {
        let members = model.members
        let group = model.group
        return content(model)
            .navigationTitle(group?.displayName ?? "Tab Group")
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarOwned(.visible)
            .background(theme.colors.bg.color.ignoresSafeArea())
            .overlay(alignment: .bottom) { PageToast(source: source) }
            // Ungrouped, closed or moved to another workspace on the Mac: nothing left to act on.
            // Not while the Mac's link is down or coming back (its list returns in pieces): the
            // page goes only when the group stays empty on a connected Mac (`groupStaysGone`).
            .task(id: members.isEmpty ? (model.macLinkUp ? 2 : 1) : 0) {
                if await source.groupStaysGone(groupID) { dismiss() }
            }
            .alert("Rename Tab Group", isPresented: $renaming) {
                TextField(group?.name.isEmpty == false ? group?.name ?? "Name" : "Name", text: $name)
                    // Names are code-like: no autocorrect, no capitals (full verify D5).
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .accessibilityIdentifier("tabGroup.rename.field")
                Button("Cancel", role: .cancel) {}
                Button("Rename") { Task { await source.editGroup(.rename(name), group: groupID) } }
                    .keyboardShortcut(.defaultAction)
            }
            .alert("Set Tab Group Icon", isPresented: $choosingEmoji) {
                TextField("Emoji", text: $emojiText)
                Button("Cancel", role: .cancel) {}
                Button("Set") {
                    if let emoji = WorkspaceIcon.emoji(emojiText) { Task { await source.editGroup(.setIcon(emoji), group: groupID) } }
                }
                .disabled(WorkspaceIcon.emoji(emojiText) == nil)
                .keyboardShortcut(.defaultAction)
            } message: {
                Text("One emoji.")
            }
            .sheet(isPresented: $choosingWorkspace) {
                if let first = members.first {
                    WorkspacePicker(tab: first, workspaces: source.otherWorkspaces, title: "Move Tab Group to Workspace") { destination in
                        Task { await source.editGroup(.moveToWorkspace(destination), group: groupID) }
                    }
                    .presentationDetents([.medium, .large])
                }
            }
            // Close Tab Group's question when a tab in it is busy (the workspace's own is under this page).
            .alert(source.pendingClose?.title ?? "", isPresented: Binding(
                get: { source.pendingClose != nil },
                set: { shown in if !shown { source.resolvePendingClose(false) } }
            )) {
                Button("Close", role: .destructive) { source.resolvePendingClose(true) }
                Button("Cancel", role: .cancel) { source.resolvePendingClose(false) }
            } message: {
                Text(source.pendingClose?.message ?? "")
            }
            .accessibilityIdentifier("tabGroup.page")
    }

    @ViewBuilder
    private func content(_ model: TabGroupModel) -> some View {
        let members = model.members
        if let group = model.group {
            List {
                Section {
                    ForEach(members) { tab in
                        Button {
                            source.activate(tab.id)
                            source.route = nil
                            source.openedTab = tab.id
                        } label: {
                            Label {
                                Text(tab.title).foregroundStyle(theme.colors.label.color).lineLimit(1)
                            } icon: {
                                Image(systemName: tab.systemImage).foregroundStyle(theme.colors.label2.color)
                            }
                        }
                        .accessibilityIdentifier("tabGroup.tab.\(tab.id)")
                    }
                } header: {
                    HStack(spacing: 8) {
                        Circle().fill(TabGroupChip.color(group.color)).frame(width: 10, height: 10)
                        if let icon = group.icon { TabGroupIcon(icon: icon) }
                        Text(members.count == 1 ? "1 tab" : "\(members.count) tabs").textCase(nil)
                        if group.isCollapsed { Text("· Collapsed on \(model.macName)").textCase(nil) }
                    }
                }
                if model.canEdit {
                    appearance(group)
                    Section {
                        Button("New Tab in Group", systemImage: "plus.square.dashed") { Task { await source.newTabInGroup(groupID) } }
                    }
                    moves(model)
                    Section {
                        if group.isSaved {
                            Button(TabGroupEdit.unsave.title, systemImage: "bookmark.slash") { Task { await source.editGroup(.unsave, group: groupID) } }
                        } else {
                            Button(TabGroupEdit.save.title, systemImage: "bookmark") { Task { await source.editGroup(.save, group: groupID) } }
                        }
                        Button(TabGroupEdit.ungroup.title, systemImage: "rectangle.stack.badge.minus") {
                            Task { await source.editGroup(.ungroup, group: groupID) }
                        }
                        Button(TabGroupEdit.close.title, systemImage: "xmark.rectangle.portrait", role: .destructive) {
                            Task { await source.editGroup(.close, group: groupID) }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
        } else {
            ContentUnavailableView("No Tab Group", systemImage: "rectangle.stack",
                                   description: Text("This group is no longer in the workspace on \(model.macName)."))
        }
    }

    @ViewBuilder
    private func appearance(_ group: WorkspaceTab.TabGroupRef) -> some View {
        Section("Appearance") {
            Button(TabGroupEdit.rename("").title, systemImage: "pencil") {
                // The current name, so Rename without typing keeps it.
                name = group.name
                renaming = true
            }
            Menu {
                #if DEBUG
                let _ = MenuBuildProbe.built("tabGroup.color")
                #endif
                ForEach(WorkspaceTab.TabGroupRef.colors, id: \.self) { color in
                    Button {
                        Task { await source.editGroup(.setColor(color), group: groupID) }
                    } label: {
                        if group.color == color {
                            Label(WorkspaceTab.TabGroupRef.colorTitle(color), systemImage: "checkmark")
                        } else {
                            Label { Text(WorkspaceTab.TabGroupRef.colorTitle(color)) } icon: { Self.swatch(color) }
                        }
                    }
                }
            } label: {
                LabeledContent {
                    Text(WorkspaceTab.TabGroupRef.colorTitle(group.color))
                } label: {
                    Label(TabGroupEdit.setColor("").title, systemImage: "paintpalette")
                }
            }
            .accessibilityIdentifier("tabGroup.color")
            Menu {
                ForEach(WorkspaceIcon.symbols, id: \.self) { symbol in
                    Button(symbol, systemImage: group.icon == symbol ? "checkmark" : symbol) {
                        Task { await source.editGroup(.setIcon(symbol), group: groupID) }
                    }
                }
                Button("Emoji…", systemImage: "face.smiling") {
                    emojiText = ""
                    choosingEmoji = true
                }
            } label: {
                Label(TabGroupEdit.setIcon("").title, systemImage: "face.smiling")
            }
            .accessibilityIdentifier("tabGroup.icon")
            if group.icon != nil {
                Button(TabGroupEdit.setIcon(nil).title, systemImage: "xmark.circle") {
                    Task { await source.editGroup(.setIcon(nil), group: groupID) }
                }
            }
            Button(TabGroupEdit.setCollapsed(!group.isCollapsed).title,
                   systemImage: group.isCollapsed ? "chevron.down" : "chevron.right") {
                Task { await source.editGroup(.setCollapsed(!group.isCollapsed), group: groupID) }
            }
        }
    }

    @ViewBuilder private func moves(_ model: TabGroupModel) -> some View {
        Section("Move") {
            if model.canMoveLeft {
                Button(TabGroupEdit.moveLeft.title, systemImage: "arrow.left") { Task { await source.editGroup(.moveLeft, group: groupID) } }
            }
            if model.canMoveRight {
                Button(TabGroupEdit.moveRight.title, systemImage: "arrow.right") { Task { await source.editGroup(.moveRight, group: groupID) } }
            }
            Menu {
                ForEach(TabGroupEdge.allCases) { edge in
                    Button(edge.title, systemImage: edge.systemImage) { Task { await source.editGroup(.moveToSplit(edge), group: groupID) } }
                }
            } label: {
                Label(TabGroupEdit.moveToSplit(.right).title, systemImage: "rectangle.split.2x1")
            }
            .accessibilityIdentifier("tabGroup.moveToSplit")
            Button(TabGroupEdit.moveToColumn.title, systemImage: "rectangle.split.3x1") {
                Task { await source.editGroup(.moveToColumn, group: groupID) }
            }
            if model.hasOtherWorkspaces {
                Button(TabGroupEdit.moveToWorkspace("").title, systemImage: "arrow.right.square") { choosingWorkspace = true }
            }
            // Home's tabs stay in Home (the Mac's TabPromotion), as a tab's Move Tab to New Workspace.
            if !model.isHome {
                Button(TabGroupEdit.moveToNewWorkspace.title, systemImage: "rectangle.portrait.and.arrow.right") {
                    Task { await source.editGroup(.moveToNewWorkspace, group: groupID) }
                }
            }
        }
    }

    /// A menu icon: a filled circle in the group color, drawn as the workspace colors are (the
    /// Mac's tab groups and workspaces share one palette).
    static func swatch(_ color: String) -> Image {
        WorkspaceSwatch.image(WorkspaceColor(rawValue: color) ?? .grey)
    }
}
/// What a tab group's page shows (`TabGroupPage`): its tabs' names and the group, and what its
/// rows offer, without what agents at work change (a tab's agent status, what it waits for, other
/// workspaces' activity).
struct TabGroupModel: Equatable {
    var members: [WorkspaceTab]
    var canEdit: Bool
    var macName: String
    var macLinkUp: Bool
    var canMoveLeft: Bool
    var canMoveRight: Bool
    var hasOtherWorkspaces: Bool
    var isHome: Bool

    var group: WorkspaceTab.TabGroupRef? { members.first?.group }

    @MainActor init(_ source: WorkspaceTabsSource, groupID: String) {
        members = source.members(ofGroup: groupID).map { tab in
            var tab = tab
            tab.agentStatus = nil
            tab.waitingFor = nil
            return tab
        }
        canEdit = source.canEditTabs
        macName = source.macName
        macLinkUp = source.macLinkUp
        canMoveLeft = source.canMoveGroup(groupID, forward: false)
        canMoveRight = source.canMoveGroup(groupID, forward: true)
        hasOtherWorkspaces = !source.otherWorkspaces.isEmpty
        isHome = source.workspace?.isHome == true
    }
}
#endif
