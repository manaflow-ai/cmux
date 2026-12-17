#if os(iOS)
import struct CmuxMobileModel.AgentChatStart
import struct CmuxMobileModel.AgentHarnessChoice
import enum CmuxMobileModel.UserFacingError
import CmuxMobileDesign
import CmuxSpinner
import SwiftUI
import UIKit

/// What a chat's workspace tab does with the chat beyond the chat itself, set by the tab's
/// owner (a pushed chat outside a workspace has none): `/fork` and Edit and Resend of an
/// earlier prompt open their copy as a new tab next to it, as the Mac does.
public struct AgentChatTabActions {
    /// Fork Conversation to New Tab: the whole chat, copied into a new tab that comes to the front.
    public var fork: @MainActor () async -> Void
    /// Edit and Resend of an earlier prompt: a copy of the chat through the turn `throughSeq`
    /// ends (acpmux `acp.session.fork`) opens as a new tab and gets `prompt`; the chat stays as
    /// it is. False when the copy wasn't made (the tab owner said why).
    public var editAndResend: @MainActor (_ throughSeq: Int, _ prompt: String) async -> Bool
    /// Another chat of the same Mac, by its acpmux session id, as a tab here (the tab already
    /// showing it, else a new one) that comes to the front: the who-else card's session chips. The
    /// tab owner says why when it can't. Nil: chips don't open.
    public var openSession: (@MainActor (_ sessionID: String, _ harness: String, _ title: String?) async -> Void)?
    /// Fork Conversation…: the tab's question of where the copy opens (beside the chat, a new tab,
    /// a new workspace), as its menu asks. Nil: the composer's picker has no Fork row.
    public var forkTo: (@MainActor () -> Void)?
    /// A new agent chat on `start`'s agent and model beside this one, which comes to the front: a
    /// started chat's picker pick of another agent's model, as the Mac's `chat.new {harness}`. Nil:
    /// the picker lists the chat's own agent only.
    public var newChat: (@MainActor (_ start: AgentChatStart) -> Void)?
    /// The Mac's agents with their models for a started chat's picker: the last kept at once, then
    /// the Mac's answer. Nil: none read.
    public var agents: (@MainActor () -> AsyncStream<[AgentHarnessChoice]>)?

    public init(fork: @escaping @MainActor () async -> Void,
                editAndResend: @escaping @MainActor (_ throughSeq: Int, _ prompt: String) async -> Bool,
                openSession: (@MainActor (_ sessionID: String, _ harness: String, _ title: String?) async -> Void)? = nil,
                forkTo: (@MainActor () -> Void)? = nil,
                newChat: (@MainActor (_ start: AgentChatStart) -> Void)? = nil,
                agents: (@MainActor () -> AsyncStream<[AgentHarnessChoice]>)? = nil) {
        self.fork = fork
        self.editAndResend = editAndResend
        self.openSession = openSession
        self.forkTo = forkTo
        self.newChat = newChat
        self.agents = agents
    }
}

/// An earlier prompt being edited (its sheet's item).
struct EarlierPromptEdit: Identifiable, Hashable {
    let turnID: String
    let throughSeq: Int
    let original: String
    var id: String { turnID }
}

/// Edit and Resend of an earlier prompt: the prompt in an editor; Send forks the chat
/// before it into a new tab, which gets the edited text.
struct EarlierPromptEditSheet: View {
    let edit: EarlierPromptEdit
    let actions: AgentChatTabActions
    @State private var text: String
    @State private var sending = false
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    init(edit: EarlierPromptEdit, actions: AgentChatTabActions) {
        self.edit = edit
        self.actions = actions
        _text = State(initialValue: edit.original)
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $text)
                        .font(.body)
                        .frame(minHeight: 160)
                        // Prompts are code-like: no autocorrect, no capitals (full verify D5).
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .focused($focused)
                        .accessibilityLabel(Text("Message", bundle: .module))
                        .accessibilityIdentifier("chat.editEarlier.field")
                } footer: {
                    Text("Sends in a new tab with a copy of this chat up to this message. This chat stays as it is.", bundle: .module)
                }
            }
            .navigationTitle(String(localized: "Edit Message", bundle: .module))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel", bundle: .module), systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Send", bundle: .module), systemImage: "arrow.up") { send() }
                        .disabled(trimmed.isEmpty || trimmed == edit.original.trimmingCharacters(in: .whitespacesAndNewlines) || sending)
                        .accessibilityIdentifier("chat.editEarlier.send")
                }
            }
            .overlay {
                if sending { CmuxSpinner(role: .page).controlSize(.large) }
            }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(sending)
        .onAppear { focused = true }
    }

    private func send() {
        let prompt = trimmed
        sending = true
        Task { @MainActor in
            let sent = await actions.editAndResend(edit.throughSeq, prompt)
            sending = false
            if sent { dismiss() }
        }
    }
}

/// `/status`: the chat's session status, as the Mac's Session status card shows it. Each
/// value copies on a tap; Copy All copies every line.
struct SessionStatusSheet: View {
    let store: AgentChatStore
    @State private var load: Load = .loading
    @State private var copied: String?
    @Environment(\.dismiss) private var dismiss

    enum Load: Equatable {
        case loading
        case loaded(AgentSessionStatus)
        case failed(String)
    }

    var body: some View {
        NavigationStack {
            Group {
                switch load {
                case .loading:
                    CmuxSpinner(role: .page).frame(maxWidth: .infinity, maxHeight: .infinity)
                case .failed(let message):
                    ContentUnavailableView {
                        Label(String(localized: "Status is unavailable", bundle: .module), systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(message)
                    } actions: {
                        // read() swaps this view for the spinner first; keep it out of the button's task.
                        RetryButton("Try Again") { Task { await read() } }
                    }
                case .loaded(let status):
                    List {
                        Section(status.harness) {
                            ForEach(status.fields) { field in
                                Button {
                                    UIPasteboard.general.string = field.value
                                    copied = field.label
                                } label: {
                                    LabeledContent(field.label) {
                                        Text(copied == field.label ? String(localized: "Copied", bundle: .module) : field.value)
                                            .multilineTextAlignment(.trailing)
                                            .lineLimit(3)
                                            .textSelection(.enabled)
                                    }
                                }
                                .tint(.primary)
                                .accessibilityLabel(Text("\(field.label), \(field.value)", bundle: .module))
                                .accessibilityHint(Text("Copies the value", bundle: .module))
                                .accessibilityIdentifier("chat.status.\(field.label)")
                            }
                        }
                    }
                    .sensoryFeedback(.success, trigger: copied)
                }
            }
            .navigationTitle(String(localized: "Session Status", bundle: .module))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Done", bundle: .module), systemImage: "checkmark") { dismiss() }
                }
                if case .loaded(let status) = load {
                    ToolbarItem(placement: .primaryAction) {
                        Button(String(localized: "Copy All", bundle: .module), systemImage: "doc.on.doc") {
                            UIPasteboard.general.string = status.copyText
                            copied = ""
                        }
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .task { await read() }
    }

    private func read() async {
        load = .loading
        do {
            load = .loaded(try await store.source.sessionStatus())
        } catch {
            load = .failed(UserFacingError.message(error, fallback: String(localized: "mobile.error.sessionStatus", defaultValue: "Couldn't read the session status. Try again.", bundle: .module)))
        }
    }
}
#endif
