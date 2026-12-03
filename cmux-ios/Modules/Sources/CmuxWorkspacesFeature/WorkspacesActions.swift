import CmuxDesignSystem
import CmuxDomain
import Observation
import SwiftUI

/// What the Workspaces tab does to workspaces and their groups, and the one question it may be
/// asking about it (a name, a confirmation). The screen owns one and draws its dialogs from it;
/// the rows, heads and bar items call it.
@MainActor
@Observable
final class WorkspacesActions {
    /// A question answered with one line of text.
    enum Prompt: Identifiable {
        case rename(Workspace)
        case moveToNewGroup(Workspace)
        case newGroup(macID: Mac.ID, macName: String)
        case renameGroup(WorkspaceGroup, macID: Mac.ID)
        case openFolder(macID: Mac.ID)

        var id: String {
            switch self {
            case .rename(let workspace): "rename.\(workspace.id)"
            case .moveToNewGroup(let workspace): "group.new.\(workspace.id)"
            case .newGroup(let macID, _): "group.create.\(macID)"
            case .renameGroup(let group, _): "group.rename.\(group.id)"
            case .openFolder(let macID): "folder.\(macID)"
            }
        }

        var title: String {
            switch self {
            case .rename: "Rename Workspace"
            case .moveToNewGroup: "Move Workspace to New Group"
            case .newGroup: "New Workspace Group"
            case .renameGroup: "Rename Group"
            case .openFolder: "Open Folder"
            }
        }

        var message: String? {
            if case .newGroup(_, let macName) = self {
                return "An empty group on \(macName). Add workspaces with New Workspace in Group or Move Workspace to Group."
            }
            return nil
        }

        var placeholder: String {
            switch self {
            case .rename, .renameGroup: "Name"
            case .moveToNewGroup, .newGroup: "New Group"
            case .openFolder: "~/code/project"
            }
        }

        var confirm: String {
            switch self {
            case .rename, .renameGroup: "Rename"
            case .moveToNewGroup, .newGroup: "Create"
            case .openFolder: "Open"
            }
        }
    }

    /// Several workspaces about to close.
    struct ClosingMany: Identifiable {
        var workspace: Workspace
        var which: WorkspaceEdit.CloseMany
        var id: String { workspace.id }

        var title: String {
            switch which {
            case .others: "Close Other Workspaces?"
            case .othersInGroup: "Close Other Workspaces in Group?"
            case .below: "Close Workspaces Below?"
            case .above: "Close Workspaces Above?"
            case .all: "Close All Workspaces?"
            }
        }
    }

    /// A group about to go, or to close with its workspaces.
    struct GroupQuestion: Identifiable {
        enum Kind { case delete, closeAll, closeOthers }
        var group: WorkspaceGroup
        var macID: Mac.ID
        var macName: String
        var kind: Kind
        var id: String { group.id }
    }

    @ObservationIgnored private let workspaces: any WorkspaceRepository
    @ObservationIgnored private let open: @MainActor (Workspace) -> Void

    var prompt: Prompt?
    var promptText = ""
    var closing: Workspace?
    var closingMany: ClosingMany?
    var groupQuestion: GroupQuestion?
    /// A workspace the person tapped whose Mac is offline.
    var offlineNotice: Workspace?
    var pickingIcon: Workspace?
    var failure: UserFacingError?
    /// A New Workspace is on its way to the Mac: the button does not start a second.
    private(set) var isCreating = false

    init(workspaces: any WorkspaceRepository, open: @escaping @MainActor (Workspace) -> Void) {
        self.workspaces = workspaces
        self.open = open
    }

    func capabilities(on macID: Mac.ID) -> WorkspaceCapabilities { workspaces.capabilities(on: macID) }

    // MARK: Opening and creating

    func show(_ workspace: Workspace) { open(workspace) }

    /// Creates at once and opens the new workspace: no form.
    func create(_ request: WorkspaceRequest) {
        guard !isCreating else { return }
        isCreating = true
        Task {
            do throws(UserFacingError) {
                let workspace = try await workspaces.create(request)
                Haptics.send()
                open(workspace)
            } catch {
                Haptics.warning()
                failure = error
            }
            isCreating = false
        }
    }

    // MARK: Edits

    func apply(_ edit: WorkspaceEdit, to workspace: Workspace) {
        if case .setPinned = edit { Haptics.selection() }
        Task {
            do throws(UserFacingError) {
                try await workspaces.apply(edit, to: workspace.id)
            } catch {
                failed(error)
            }
        }
    }

    func apply(_ edit: WorkspaceGroupEdit, on macID: Mac.ID) {
        Task {
            do throws(UserFacingError) {
                try await workspaces.apply(edit, on: macID)
            } catch {
                failed(error)
            }
        }
    }

    func close(_ workspace: Workspace) {
        Haptics.send()
        Task {
            do throws(UserFacingError) {
                try await workspaces.close(workspace.id)
            } catch {
                failed(error)
            }
        }
    }

    // MARK: Questions

    func ask(_ prompt: Prompt) {
        promptText = switch prompt {
        case .rename(let workspace): workspace.name
        case .renameGroup(let group, _): group.name
        case .moveToNewGroup, .newGroup, .openFolder: ""
        }
        self.prompt = prompt
    }

    var canAnswer: Bool { !promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// The person confirmed the prompt with the text in `promptText`.
    func answer(_ prompt: Prompt) {
        let text = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        switch prompt {
        case .rename(let workspace):
            Task {
                do throws(UserFacingError) {
                    try await workspaces.rename(workspace.id, to: text)
                } catch {
                    failed(error)
                }
            }
        case .moveToNewGroup(let workspace):
            apply(.moveToNewGroup(name: text), to: workspace)
        case .newGroup(let macID, _):
            apply(.create(name: text), on: macID)
        case .renameGroup(let group, let macID):
            apply(.rename(group.id, to: text), on: macID)
        case .openFolder(let macID):
            create(WorkspaceRequest(macID: macID, folder: text))
        }
    }

    func confirm(_ question: GroupQuestion) {
        switch question.kind {
        case .delete: apply(.delete(question.group.id), on: question.macID)
        case .closeAll: apply(.closeAll(in: question.group.id), on: question.macID)
        case .closeOthers: apply(.closeOthers(question.group.id), on: question.macID)
        }
    }

    private func failed(_ error: UserFacingError) {
        Haptics.warning()
        failure = error
    }
}

/// The dialogs a ``WorkspacesActions`` asks its questions with.
struct WorkspacesDialogs: ViewModifier {
    @Bindable var actions: WorkspacesActions
    /// A Mac's presence text ("Last seen 2h ago"), for the offline notice.
    let presence: (Mac.ID) -> String

    func body(content: Content) -> some View {
        content
            .alert(actions.prompt?.title ?? "", isPresented: isPresented(\.prompt), presenting: actions.prompt) { prompt in
                TextField(prompt.placeholder, text: $actions.promptText)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .submitLabel(.done)
                Button("Cancel", role: .cancel) {}
                Button(prompt.confirm) { actions.answer(prompt) }
                    .disabled(!actions.canAnswer)
                    .keyboardShortcut(.defaultAction)
            } message: { prompt in
                if let message = prompt.message { Text(message) }
            }
            .confirmationDialog(
                actions.closing.map { "Close “\($0.name)”?" } ?? "", isPresented: isPresented(\.closing),
                titleVisibility: .visible, presenting: actions.closing
            ) { workspace in
                Button("Close Workspace", role: .destructive) { actions.close(workspace) }
                Button("Cancel", role: .cancel) {}
            } message: { workspace in
                Text("Its tabs close on \(workspace.macName).")
            }
            .confirmationDialog(
                actions.closingMany?.title ?? "", isPresented: isPresented(\.closingMany),
                titleVisibility: .visible, presenting: actions.closingMany
            ) { many in
                Button("Close Workspaces", role: .destructive) {
                    Haptics.send()
                    actions.apply(.close(many.which), to: many.workspace)
                }
                Button("Cancel", role: .cancel) {}
            } message: { many in
                Text("They close on \(many.workspace.macName), with their tabs.")
            }
            .confirmationDialog(
                actions.groupQuestion.map(Self.title) ?? "", isPresented: isPresented(\.groupQuestion),
                titleVisibility: .visible, presenting: actions.groupQuestion
            ) { question in
                Button(question.kind == .delete ? "Delete Group" : "Close Workspaces", role: .destructive) { actions.confirm(question) }
                Button("Cancel", role: .cancel) {}
            } message: { question in
                Text(question.kind == .delete ? "Its workspaces stay open on \(question.macName)."
                    : "They close on \(question.macName), with their tabs.")
            }
            .alert(
                actions.offlineNotice.map { "\($0.macName) is offline" } ?? "", isPresented: isPresented(\.offlineNotice),
                presenting: actions.offlineNotice
            ) { _ in
                Button("OK", role: .cancel) {}
            } message: { workspace in
                Text("\(presence(workspace.macID)). “\(workspace.name)” opens when the Mac is awake with cmux running.")
            }
            .alert(actions.failure?.title ?? "", isPresented: isPresented(\.failure), presenting: actions.failure) { _ in
                Button("OK", role: .cancel) {}
            } message: { failure in
                if let message = failure.message { Text(message) }
            }
    }

    private static func title(_ question: WorkspacesActions.GroupQuestion) -> String {
        switch question.kind {
        case .delete: "Delete “\(question.group.name)”?"
        case .closeAll: "Close All in “\(question.group.name)”?"
        case .closeOthers: "Close Other Groups?"
        }
    }

    private func isPresented<Value>(_ path: ReferenceWritableKeyPath<WorkspacesActions, Value?>) -> Binding<Bool> {
        Binding(get: { actions[keyPath: path] != nil }, set: { if !$0 { actions[keyPath: path] = nil } })
    }
}
