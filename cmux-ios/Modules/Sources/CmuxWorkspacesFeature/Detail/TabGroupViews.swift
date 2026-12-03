import CmuxDesignSystem
import CmuxDomain
import CmuxPagedList
import SwiftUI

/// One row of a tab group's page. A row that holds no tab (Rename, the color menu, Close Tab
/// Group) is a row like the others, so the list draws the whole page.
enum TabGroupRow: Identifiable, Equatable {
    case tab(WorkspaceTab)
    case rename
    /// The color menu, with the group's color.
    case color(String)
    /// The icon menu, with the group's icon.
    case icon(String?)
    case removeIcon
    case collapse(isCollapsed: Bool)
    case newTab
    case pin(isSaved: Bool)
    case ungroup
    case close

    var id: String {
        switch self {
        case let .tab(tab): "tab:\(tab.id)"
        case .rename: "rename"
        case .color: "color"
        case .icon: "icon"
        case .removeIcon: "removeIcon"
        case .collapse: "collapse"
        case .newTab: "newTab"
        case .pin: "pin"
        case .ungroup: "ungroup"
        case .close: "close"
        }
    }

    /// A row that opens its own menu takes its own taps.
    var isMenu: Bool {
        switch self {
        case .color, .icon: true
        default: false
        }
    }
}

/// A tab group's page as sections of rows: its tabs, Appearance (Rename, Color, Icon, Collapse),
/// New Tab in Group, then Pin, Ungroup and Close. The rows under the tabs show only when the Mac
/// takes tab changes from this iPhone.
enum TabGroupRows {
    /// The icons the menu offers, as the Mac's.
    static let symbols = [
        "folder", "terminal", "globe", "star", "flame", "bolt", "hammer", "ladybug",
        "book", "sparkles", "leaf", "heart", "cube", "gearshape", "doc.text", "server.rack",
    ]

    static func sections(
        members: [WorkspaceTab], group: WorkspaceTabGroup, capabilities: WorkspaceTabCapabilities
    ) -> [PagedListSection<TabGroupRow>] {
        var sections = [PagedListSection("tabs", items: members.map(TabGroupRow.tab))]
        guard capabilities.canEdit else { return sections }
        var appearance: [TabGroupRow] = [.rename, .color(group.color), .icon(group.icon)]
        if group.icon != nil { appearance.append(.removeIcon) }
        appearance.append(.collapse(isCollapsed: group.isCollapsed))
        sections.append(PagedListSection("appearance", items: appearance, header: "Appearance"))
        if capabilities.creatable.contains(.terminal) {
            sections.append(PagedListSection("new", items: [.newTab]))
        }
        sections.append(PagedListSection("group", items: [.pin(isSaved: group.isSaved), .ungroup, .close]))
        return sections
    }

    /// The line above the tabs: how many, and whether the Mac shows the group collapsed.
    static func summary(count: Int, group: WorkspaceTabGroup, macName: String) -> String {
        let tabs = count == 1 ? "1 tab" : "\(count) tabs"
        return group.isCollapsed ? "\(tabs) · Collapsed on \(macName)" : tabs
    }
}

/// A tab group's actions: the Mac's group chip menu, pushed from a member's menu (Tab Group:
/// <name>…; swipe back returns). Each change is the Mac's own request; the page shows what the
/// port lists, and pops when the group is gone.
struct TabGroupPage<Provider: TabContentProvider>: View {
    let source: WorkspaceTabsSource<Provider>
    let groupID: WorkspaceTabGroup.ID
    @State private var renaming = false
    @State private var name = ""
    @State private var choosingEmoji = false
    @State private var emojiText = ""

    /// How long an empty group may stay on screen before the page pops (a list coming back in
    /// pieces is not a group that is gone).
    private static var goneGrace: Duration { .seconds(1) }

    var body: some View {
        let members = source.port.members(of: groupID)
        let group = members.first?.group
        content(members, group)
            .navigationTitle(group?.displayName ?? "Tab Group")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.visible, for: .navigationBar)
            .background(Palette.bg.color.ignoresSafeArea())
            .overlay(alignment: .bottom) { PageToast(text: source.toastText) }
            // Ungrouped or closed: nothing left to act on.
            .task(id: members.isEmpty) {
                guard members.isEmpty else { return }
                try? await Task.sleep(for: Self.goneGrace)
                if !Task.isCancelled, source.port.members(of: groupID).isEmpty, source.groupRoute == groupID {
                    source.groupRoute = nil
                }
            }
            .alert("Rename Tab Group", isPresented: $renaming) {
                TextField(group?.name.isEmpty == false ? group?.name ?? "Name" : "Name", text: $name)
                    // Names are code-like: no autocorrect, no capitals.
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .accessibilityIdentifier("tabGroup.rename.field")
                Button("Cancel", role: .cancel) {}
                Button("Rename") { edit(.rename(groupID, to: name)) }
                    .keyboardShortcut(.defaultAction)
            }
            .alert("Set Tab Group Icon", isPresented: $choosingEmoji) {
                TextField("Emoji", text: $emojiText)
                Button("Cancel", role: .cancel) {}
                Button("Set") {
                    if let emoji = WorkspaceIconText.emoji(emojiText) { edit(.setIcon(groupID, emoji)) }
                }
                .disabled(WorkspaceIconText.emoji(emojiText) == nil)
                .keyboardShortcut(.defaultAction)
            } message: {
                Text("One emoji.")
            }
            // Close Tab Group's question when a tab in it is busy (the workspace's own is under this page).
            .tabCloseQuestion(source)
            .accessibilityIdentifier("tabGroup.page")
    }

    @ViewBuilder
    private func content(_ members: [WorkspaceTab], _ group: WorkspaceTabGroup?) -> some View {
        if let group {
            PagedList(
                direction: .down,
                sections: TabGroupRows.sections(members: members, group: group, capabilities: source.port.capabilities),
                phase: .loaded,
                edge: .end,
                loadMore: {},
                retry: {}
            ) { row in
                TabGroupRowView(row: row, groupID: groupID, edit: edit) {
                    emojiText = ""
                    choosingEmoji = true
                }
            }
            .pagedAppearance(.insetGrouped)
            .pagedHeader {
                TabGroupSummary(
                    group: group,
                    text: TabGroupRows.summary(count: members.count, group: group, macName: source.workspace.macName)
                )
            }
            .pagedOnSelect(selectable: { !$0.isMenu }) { row in select(row, group) }
            .pagedIdentifier("tabGroup.list")
        } else {
            EmptyStateView(
                symbol: "rectangle.stack", title: "No Tab Group",
                message: "This group is no longer in the workspace on \(source.workspace.macName)."
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func select(_ row: TabGroupRow, _ group: WorkspaceTabGroup) {
        switch row {
        case let .tab(tab):
            source.activate(tab.id)
            source.groupRoute = nil
            source.openedTab = tab.id
        case .rename:
            // The current name, so Rename without typing keeps it.
            name = group.name
            renaming = true
        case .color, .icon:
            break
        case .removeIcon:
            edit(.setIcon(groupID, nil))
        case let .collapse(isCollapsed):
            edit(.setCollapsed(groupID, !isCollapsed))
        case .newTab:
            source.open(.terminal, title: NewTabOption.title(.terminal), inGroup: groupID)
        case let .pin(isSaved):
            edit(.setSaved(groupID, !isSaved))
        case .ungroup:
            edit(.ungroup(groupID))
        case .close:
            edit(.close(groupID))
        }
    }

    private func edit(_ change: WorkspaceTabGroupEdit) {
        Task { await source.editGroup(change) }
    }
}

/// The line above a group's tabs: its color, its icon, how many tabs.
struct TabGroupSummary: View {
    let group: WorkspaceTabGroup
    let text: String

    var body: some View {
        HStack(spacing: Spacing.s) {
            Circle().fill(Palette.tabGroup(group.color)).frame(width: 10, height: 10)
            if let icon = group.icon { TabGroupIcon(icon: icon) }
            Text(text)
        }
        .font(Typeface.meta)
        .foregroundStyle(Palette.label2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Spacing.xl + Spacing.l)
        .padding(.top, Spacing.s)
        .padding(.bottom, Spacing.xs)
        .accessibilityElement(children: .combine)
    }
}

/// Draws one row of a tab group's page.
struct TabGroupRowView: View {
    let row: TabGroupRow
    let groupID: WorkspaceTabGroup.ID
    let edit: @MainActor (WorkspaceTabGroupEdit) -> Void
    let chooseEmoji: @MainActor () -> Void

    var body: some View {
        switch row {
        case let .tab(tab):
            Label {
                Text(tab.title).foregroundStyle(Palette.label).lineLimit(1)
            } icon: {
                Image(systemName: tab.kind.symbol).foregroundStyle(Palette.label2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("tabGroup.tab.\(tab.id)")
        case .rename:
            action(WorkspaceTabGroupEdit.rename("", to: "").title, "pencil")
        case let .color(color):
            colorMenu(color)
        case let .icon(icon):
            iconMenu(icon)
        case .removeIcon:
            action(WorkspaceTabGroupEdit.setIcon("", nil).title, "xmark.circle")
        case let .collapse(isCollapsed):
            action(WorkspaceTabGroupEdit.setCollapsed("", !isCollapsed).title, isCollapsed ? "chevron.down" : "chevron.right")
        case .newTab:
            action("New Tab in Group", "plus.square.dashed")
        case let .pin(isSaved):
            action(WorkspaceTabGroupEdit.setSaved("", !isSaved).title, isSaved ? "bookmark.slash" : "bookmark")
        case .ungroup:
            action(WorkspaceTabGroupEdit.ungroup("").title, "rectangle.stack.badge.minus")
        case .close:
            action(WorkspaceTabGroupEdit.close("").title, "xmark.rectangle.portrait", destructive: true)
        }
    }

    private func action(_ title: String, _ symbol: String, destructive: Bool = false) -> some View {
        Label(title, systemImage: symbol)
            .foregroundStyle(destructive ? Palette.danger : Palette.label)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isButton)
    }

    private func colorMenu(_ current: String) -> some View {
        Menu {
            ForEach(WorkspaceTabGroup.colors, id: \.self) { color in
                Button {
                    edit(.setColor(groupID, color))
                } label: {
                    if current == color {
                        Label(WorkspaceTabGroup.colorTitle(color), systemImage: "checkmark")
                    } else {
                        Label { Text(WorkspaceTabGroup.colorTitle(color)) } icon: { WorkspaceSwatch.image(named: color) }
                    }
                }
            }
        } label: {
            LabeledContent {
                Text(WorkspaceTabGroup.colorTitle(current)).foregroundStyle(Palette.label2)
            } label: {
                Label(WorkspaceTabGroupEdit.setColor("", "").title, systemImage: "paintpalette")
                    .foregroundStyle(Palette.label)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        }
        .accessibilityIdentifier("tabGroup.color")
    }

    private func iconMenu(_ current: String?) -> some View {
        Menu {
            ForEach(TabGroupRows.symbols, id: \.self) { symbol in
                Button(symbol, systemImage: current == symbol ? "checkmark" : symbol) {
                    edit(.setIcon(groupID, symbol))
                }
            }
            Button("Emoji…", systemImage: "face.smiling") { chooseEmoji() }
        } label: {
            Label(WorkspaceTabGroupEdit.setIcon("", "").title, systemImage: "face.smiling")
                .foregroundStyle(Palette.label)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
        }
        .accessibilityIdentifier("tabGroup.icon")
    }
}

/// Add Tab to Group…: the workspace's groups, in a sheet.
struct TabGroupPicker: View {
    let groups: [WorkspaceTabGroup]
    let pick: @MainActor (WorkspaceTabGroup) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            PagedList(
                direction: .down,
                items: groups,
                phase: .loaded,
                edge: .end,
                loadMore: {},
                retry: {}
            ) { group in
                HStack {
                    Circle().fill(Palette.tabGroup(group.color)).frame(width: 10, height: 10)
                    Text(group.displayName).foregroundStyle(Palette.label)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isButton)
            }
            .pagedAppearance(.insetGrouped)
            .pagedOnSelect { group in
                dismiss()
                pick(group)
            }
            .pagedIdentifier("tabGroup.picker")
            .background(Palette.bgGrouped.color.ignoresSafeArea())
            .navigationTitle("Add Tab to Group")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }
}
