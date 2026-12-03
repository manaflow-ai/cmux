import CmuxDesignSystem
import CmuxDomain
import SwiftUI
import UIKit

/// A workspace row's long-press menu: the Mac's own workspace menu, in the Mac's order, with only
/// the rows this phone may use on this workspace (``Workspace/actions``).
struct WorkspaceMenu: View {
    let workspace: Workspace
    /// The workspace's Mac is offline: nothing on it can change.
    let isOffline: Bool
    /// The list shows every Mac: an offline row offers to show only its Mac.
    let showsAllMacs: Bool
    /// The other workspaces of its Mac the list holds, for Move Above, Below and Merge Into.
    let others: [Workspace]
    /// Its Mac's groups.
    let groups: [WorkspaceGroup]
    let actions: WorkspacesActions
    let showMac: @MainActor (Mac.ID) -> Void

    /// A submenu of other workspaces lists this many at most: the ones nearest in the list.
    static let othersLimit = 40

    private var can: WorkspaceActions { isOffline ? [] : workspace.actions }

    var body: some View {
        if isOffline, showsAllMacs {
            Section(header) {
                Button("Show \(workspace.macName)", systemImage: "line.3.horizontal.decrease") { showMac(workspace.macID) }
            }
        }
        if workspace.publicID != nil { copy }
        Section {
            if can.contains(.pin) {
                Button(workspace.isPinned ? "Unpin Workspace" : "Pin Workspace", systemImage: workspace.isPinned ? "pin.slash" : "pin") {
                    actions.apply(.setPinned(!workspace.isPinned), to: workspace)
                }
            }
            if can.contains(.appearance) { appearance }
            if can.contains(.read) || can.contains(.clearName) { options }
            if can.contains(.group) { group }
            if !can.isDisjoint(with: [.move, .sort, .merge]) { move }
        }
        Section {
            if can.contains(.createNear) { new }
            if can.contains(.rename) {
                Button("Rename", systemImage: "pencil") { actions.ask(.rename(workspace)) }
            }
            if can.contains(.duplicate) {
                Button("Duplicate Workspace", systemImage: "plus.square.on.square") {
                    actions.apply(.duplicate(withBrowserTabs: true), to: workspace)
                }
                if workspace.tabs.contains(where: { $0.kind == .browser }) {
                    Button("Duplicate Workspace Without Browser Tabs", systemImage: "terminal") {
                        actions.apply(.duplicate(withBrowserTabs: false), to: workspace)
                    }
                }
            }
            if can.contains(.close) {
                Button("Close Workspace", systemImage: "xmark", role: .destructive) { actions.closing = workspace }
            }
            if can.contains(.closeMany) { closeMany }
        }
    }

    /// "<Mac> · <branch or folder>", and that the Mac is offline.
    private var header: String {
        let place = workspace.branch ?? WorkspaceLine.folderName(workspace.directory)
        return [workspace.macName, place, isOffline ? "Offline" : nil].compactMap(\.self).joined(separator: " · ")
    }

    @ViewBuilder private var copy: some View {
        if let id = workspace.publicID {
            Menu("Copy", systemImage: "doc.on.doc") {
                Button("Copy Workspace Link", systemImage: "link") { put("cmux://workspace/\(id)") }
                Button("Copy Workspace ID", systemImage: "number") { put("workspace_id=\(id)") }
                Button("Copy Workspace ID and Ref", systemImage: "number.square") {
                    put("workspace_ref=workspace:\(id)\nworkspace_id=\(id)")
                }
            }
        }
    }

    private func put(_ text: String) {
        UIPasteboard.general.string = text
        Haptics.copy()
    }

    private var appearance: some View {
        Menu("Appearance", systemImage: "paintbrush") {
            Menu("Set Workspace Color…", systemImage: "paintpalette") {
                ForEach(WorkspaceGroup.colors, id: \.self) { name in
                    Toggle(isOn: Binding(get: { workspace.colorName == name }, set: { _ in actions.apply(.setColor(name), to: workspace) })) {
                        Label { Text(WorkspaceGroup.colorTitle(name)) } icon: { WorkspaceSwatch.image(named: name) }
                    }
                }
            }
            if workspace.colorName != nil || workspace.colorHex != nil {
                Button("Reset Workspace Color", systemImage: "circle.slash") { actions.apply(.setColor(nil), to: workspace) }
            }
            Button("Set Icon…", systemImage: workspace.icon.flatMap { WorkspaceIcon.isSymbol($0) ? $0 : nil } ?? "app.badge") {
                actions.pickingIcon = workspace
            }
            if workspace.icon != nil {
                Button("Remove Icon", systemImage: "minus.circle") { actions.apply(.setIcon(nil), to: workspace) }
            }
            Button("Remove All Workspace Colors", systemImage: "circle.slash") { actions.apply(.clearAllColors, to: workspace) }
        }
    }

    private var options: some View {
        Menu("Options", systemImage: "ellipsis.circle") {
            if can.contains(.read) {
                Button(workspace.isUnread ? "Mark Workspace as Read" : "Mark Workspace as Unread",
                       systemImage: workspace.isUnread ? "envelope.open" : "envelope.badge") {
                    actions.apply(.setUnread(!workspace.isUnread), to: workspace)
                }
            }
            if can.contains(.clearName) {
                Button("Clear Workspace Name", systemImage: "textformat") { actions.apply(.clearName, to: workspace) }
            }
        }
    }

    private var group: some View {
        Menu("Group", systemImage: "folder") {
            Menu("Move Workspace to Group…", systemImage: "folder.badge.questionmark") {
                ForEach(groups.filter { $0.id != workspace.listGroup?.id }) { group in
                    Button(group.name) { actions.apply(.moveToGroup(group.id), to: workspace) }
                }
                Button("Move Workspace to New Group", systemImage: "folder.badge.plus") { actions.ask(.moveToNewGroup(workspace)) }
            }
            if workspace.listGroup != nil {
                Button("Remove Workspace from Group", systemImage: "folder.badge.minus") { actions.apply(.moveToGroup(nil), to: workspace) }
            }
        }
    }

    private var move: some View {
        Menu("Move", systemImage: "arrow.up.arrow.down") {
            if can.contains(.move) {
                Button("Move Workspace Up", systemImage: "arrow.up") { actions.apply(.move(.up), to: workspace) }
                Button("Move Workspace Down", systemImage: "arrow.down") { actions.apply(.move(.down), to: workspace) }
                if !others.isEmpty {
                    Menu("Move Workspace Above…", systemImage: "arrow.up.to.line.compact") {
                        ForEach(others) { other in
                            Button(other.name) { actions.apply(.move(.above(other.id)), to: workspace) }
                        }
                    }
                    Menu("Move Workspace Below…", systemImage: "arrow.down.to.line.compact") {
                        ForEach(others) { other in
                            Button(other.name) { actions.apply(.move(.below(other.id)), to: workspace) }
                        }
                    }
                }
                let grouped = workspace.listGroup != nil
                Button(grouped ? "Move to Top of Group" : "Move Workspace to Top", systemImage: "arrow.up.to.line") {
                    actions.apply(.move(.top), to: workspace)
                }
                Button(grouped ? "Move to Bottom of Group" : "Move Workspace to Bottom", systemImage: "arrow.down.to.line") {
                    actions.apply(.move(.bottom), to: workspace)
                }
            }
            if can.contains(.sort) {
                Menu("Sort Workspaces", systemImage: "arrow.up.arrow.down.square") {
                    Button("By Name", systemImage: "textformat.abc") { actions.apply(.sort(.name), to: workspace) }
                    Button("By Last Used", systemImage: "clock") { actions.apply(.sort(.lastUsed), to: workspace) }
                    Button("By Directory", systemImage: "folder") { actions.apply(.sort(.directory), to: workspace) }
                }
            }
            if can.contains(.merge), !others.isEmpty {
                Menu("Merge Workspace Into…", systemImage: "arrow.triangle.merge") {
                    ForEach(others) { other in
                        Button(other.name) { actions.apply(.merge(into: other.id), to: workspace) }
                    }
                }
            }
        }
    }

    private var new: some View {
        Menu("New", systemImage: "plus.square") {
            Button("New Workspace Above", systemImage: "arrow.up.square") { create(.above(workspace.id)) }
            Button("New Workspace Below", systemImage: "arrow.down.square") { create(.below(workspace.id)) }
            Button("New Workspace at Top", systemImage: "arrow.up.to.line") { create(.top) }
            Button("New Workspace at Bottom", systemImage: "arrow.down.to.line") { create(.bottom) }
        }
    }

    private func create(_ place: WorkspaceRequest.Place) {
        actions.create(WorkspaceRequest(macID: workspace.macID, place: place))
    }

    private var closeMany: some View {
        Menu("Close", systemImage: "xmark.square") {
            Button("Close Other Workspaces") { ask(.others) }
            if workspace.listGroup != nil {
                Button("Close Other Workspaces in Group") { ask(.othersInGroup) }
            }
            Button("Close Workspaces Below") { ask(.below) }
            Button("Close Workspaces Above") { ask(.above) }
            Button("Close All Workspaces") { ask(.all) }
        }
    }

    private func ask(_ which: WorkspaceEdit.CloseMany) {
        actions.closingMany = WorkspacesActions.ClosingMany(workspace: workspace, which: which)
    }
}

/// A group header's long-press menu: the Mac's workspace group menu.
struct WorkspaceGroupMenu: View {
    let group: WorkspaceGroup
    let macID: Mac.ID
    let macName: String
    let isOpen: Bool
    let actions: WorkspacesActions
    let toggle: @MainActor () -> Void

    var body: some View {
        Section {
            Button("New Workspace in Group", systemImage: "plus.rectangle.on.folder") {
                actions.create(WorkspaceRequest(macID: macID, place: .inGroup(group.id)))
            }
            Button("Rename Group…", systemImage: "pencil.line") { actions.ask(.renameGroup(group, macID: macID)) }
            Menu("Set Workspace Group Color…", systemImage: "paintpalette") {
                ForEach(WorkspaceGroup.colors, id: \.self) { name in
                    Toggle(isOn: Binding(get: { group.color == name }, set: { _ in actions.apply(.setColor(group.id, name), on: macID) })) {
                        Label { Text(WorkspaceGroup.colorTitle(name)) } icon: { WorkspaceSwatch.image(named: name) }
                    }
                }
            }
            Button(isOpen ? "Collapse Workspace Group" : "Expand Workspace Group", systemImage: isOpen ? "chevron.right" : "chevron.down", action: toggle)
            Menu("Options", systemImage: "ellipsis.circle") {
                Button("Collapse Others") { actions.apply(.collapseOthers(group.id), on: macID) }
                Button("Collapse All Groups") { actions.apply(.collapseAll, on: macID) }
                Button("Expand All Groups") { actions.apply(.expandAll, on: macID) }
                Button("Remove All Workspace Colors", systemImage: "circle.slash") { actions.apply(.clearAllColors, on: macID) }
            }
            Button("Duplicate Workspace Group", systemImage: "plus.square.on.square") { actions.apply(.duplicate(group.id), on: macID) }
        }
        Section {
            Button("Ungroup Workspaces", systemImage: "rectangle.stack.badge.minus") { actions.apply(.ungroup(group.id), on: macID) }
            Button("Close All in Group", systemImage: "xmark.square") { ask(.closeAll) }
            Button("Close Other Groups", systemImage: "xmark.circle") { ask(.closeOthers) }
            Button("Delete Group", systemImage: "trash", role: .destructive) { ask(.delete) }
        }
    }

    private func ask(_ kind: WorkspacesActions.GroupQuestion.Kind) {
        actions.groupQuestion = WorkspacesActions.GroupQuestion(group: group, macID: macID, macName: macName, kind: kind)
    }
}
