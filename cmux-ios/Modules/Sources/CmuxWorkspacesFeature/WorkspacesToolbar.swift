import CmuxDesignSystem
import CmuxDomain
import SwiftUI

/// The bar's filter menu: how the list groups its rows and, with more than one Mac, which Mac's
/// workspaces it shows.
struct WorkspacesFilterMenu: View {
    let macs: [Mac]
    @Binding var scope: Mac.ID?
    @Binding var grouping: WorkspaceQuery.Grouping
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let now = Date.now
        Menu {
            Section("Group") {
                groupToggle(.none, "Group by None", "list.bullet")
                groupToggle(.folder, "Group by Folder", "folder")
            }
            if macs.count > 1 {
                Section {
                    Toggle(isOn: selection(nil)) { Label("All Macs", systemImage: "square.stack.3d.up") }
                        .accessibilityIdentifier("workspaces.filter.all")
                    // Online first, each in the account's order.
                    ForEach(macs.filter(\.link.isOnline) + macs.filter { !$0.link.isOnline }) { mac in
                        Toggle(isOn: selection(mac.id)) {
                            Label {
                                Text(mac.name)
                                Text(WorkspaceStamp.presence(mac, now: now))
                            } icon: {
                                Image(systemName: "desktopcomputer")
                            }
                        }
                        .accessibilityIdentifier("workspaces.filter.\(mac.id)")
                    }
                }
            }
        } label: {
            Label(macs.count > 1 ? "Filter" : "View Options", systemImage: symbol)
        }
        .accessibilityIdentifier(macs.count > 1 ? "workspaces.filter" : "workspaces.viewOptions")
        .accessibilityValue(value(now))
    }

    private var symbol: String {
        if macs.count > 1 { return scope == nil ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill" }
        return grouping == .folder ? "folder.circle" : "line.3.horizontal.decrease"
    }

    private func value(_ now: Date) -> String {
        guard macs.count > 1 else { return grouping == .folder ? "Group by Folder" : "Group by None" }
        guard let mac = macs.first(where: { $0.id == scope }) else { return "All Macs" }
        return "\(mac.name), \(WorkspaceStamp.presence(mac, now: now))"
    }

    private func groupToggle(_ value: WorkspaceQuery.Grouping, _ title: String, _ symbol: String) -> some View {
        Toggle(isOn: Binding(get: { grouping == value }, set: { _ in change { grouping = value } })) {
            Label(title, systemImage: symbol)
        }
        .accessibilityIdentifier("workspaces.groupBy.\(value.rawValue)")
    }

    private func selection(_ id: Mac.ID?) -> Binding<Bool> {
        Binding(get: { scope == id }, set: { _ in change { scope = id } })
    }

    private func change(_ body: () -> Void) {
        Haptics.selection()
        withAnimation(Motion.resolved(Motion.smooth, reduceMotion: reduceMotion), body)
    }
}

/// The bar's New Workspace button: a tap creates a terminal workspace on the target Mac at once;
/// a long press lists what else that Mac can open, and the Macs to open it on.
struct NewWorkspaceButton: View {
    /// The Mac a new workspace opens on. Nil: no Mac is connected, and the button is off.
    let target: Mac?
    /// The connected Macs, for the long press to choose from.
    let choices: [Mac]
    @Binding var chosen: Mac.ID?
    let actions: WorkspacesActions

    var body: some View {
        Group {
            if let target {
                Menu {
                    NewWorkspaceMenu(target: target, capabilities: actions.capabilities(on: target.id), choices: choices,
                                     chosen: $chosen, actions: actions)
                } label: {
                    label
                } primaryAction: {
                    actions.create(WorkspaceRequest(macID: target.id))
                }
                .accessibilityHint("Creates a workspace with a terminal on \(target.name)")
            } else {
                Button(action: {}) { label }
                    .disabled(true)
            }
        }
        // A Menu with a primary action that first showed disabled keeps its disabled look.
        .id(target != nil)
        .accessibilityIdentifier("workspaces.new")
    }

    private var label: some View { Label("New Workspace", systemImage: "square.and.pencil") }
}

/// What a long press on New Workspace lists: the kinds the target Mac opens, its recent folders,
/// a new group, and the Mac itself.
struct NewWorkspaceMenu: View {
    let target: Mac
    let capabilities: WorkspaceCapabilities
    let choices: [Mac]
    @Binding var chosen: Mac.ID?
    let actions: WorkspacesActions

    var body: some View {
        Section("On \(target.name)") {
            ForEach(capabilities.kinds, id: \.self) { kind in
                switch kind {
                case .agentChat:
                    if capabilities.recentFolders.isEmpty {
                        Button("New Agent Chat", systemImage: "bubble.left.and.bubble.right") { create(.agentChat) }
                    } else {
                        Menu("New Agent Chat", systemImage: "bubble.left.and.bubble.right") {
                            ForEach(capabilities.recentFolders, id: \.self) { folder in
                                Button(folder, systemImage: "folder") { create(.agentChat, folder: folder) }
                            }
                        }
                    }
                case .terminal:
                    Button("New Terminal Workspace", systemImage: "apple.terminal") { create(.terminal) }
                case .agent(let name):
                    Button("New \(name) Workspace", systemImage: "sparkle") { create(kind) }
                case .browser:
                    Button("New Browser Workspace", systemImage: "globe") { create(.browser) }
                }
            }
        }
        if !capabilities.recentFolders.isEmpty || capabilities.canOpenFolder {
            Section {
                if !capabilities.recentFolders.isEmpty {
                    Menu("Open Recent", systemImage: "clock.arrow.circlepath") {
                        ForEach(capabilities.recentFolders, id: \.self) { folder in
                            Button(folder, systemImage: "folder") { create(.terminal, folder: folder) }
                        }
                    }
                }
                if capabilities.canOpenFolder {
                    Button("Open Folder…", systemImage: "folder.badge.plus") { actions.ask(.openFolder(macID: target.id)) }
                }
            }
        }
        if capabilities.canGroup {
            Section {
                Button("New Workspace Group…", systemImage: "rectangle.stack.badge.plus") {
                    actions.ask(.newGroup(macID: target.id, macName: target.name))
                }
            }
        }
        if choices.count > 1 {
            Section {
                Picker(selection: Binding(get: { target.id }, set: { chosen = $0 })) {
                    ForEach(choices) { mac in
                        Label(mac.name, systemImage: "desktopcomputer").tag(mac.id)
                    }
                } label: {
                    Label("Mac", systemImage: "desktopcomputer")
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
        }
    }

    private func create(_ kind: WorkspaceRequest.Kind, folder: String? = nil) {
        actions.create(WorkspaceRequest(macID: target.id, kind: kind, folder: folder))
    }
}
