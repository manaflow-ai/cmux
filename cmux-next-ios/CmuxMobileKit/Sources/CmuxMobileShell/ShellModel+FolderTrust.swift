import CmuxMobileAgentChat
import CmuxMobileModel
import SwiftUI

/// The Mac's folder trust question for a chat start it refused (``FolderTrustAsk``: New Task, New
/// Agent Chat With…, a new chat tab on an older Mac), asked here as the Mac's pane asks it: "Trust
/// this folder?", or for a folder the person marked Don't Trust the Mac's receipt, each with Trust
/// Folder and Not Now (T45, Aziz: "Everything should be allowed by default").
@MainActor
final class PendingFolderTrust {
    let ask: FolderTrustAsk
    let macName: String
    private var continuation: CheckedContinuation<Bool, Never>?

    init(ask: FolderTrustAsk, macName: String, continuation: CheckedContinuation<Bool, Never>) {
        self.ask = ask
        self.macName = macName
        self.continuation = continuation
    }

    var title: String { ask.marked ? AgentStartCopy.markedTitle(ask.folderName) : AgentStartCopy.trustTitle }
    /// The folder and its Mac, then what Trust Folder allows.
    var message: String { "\(ask.folder) (\(macName))\n\n\(ask.marked ? AgentStartCopy.markedBody : AgentStartCopy.trustBody)" }

    /// The person's answer; only the first one counts.
    func answer(_ trust: Bool) {
        continuation?.resume(returning: trust)
        continuation = nil
    }
}

extension ShellModel {
    /// Asks the person `ask`; true for Trust Folder. One question at a time: another start's
    /// question while one is up gets Not Now (its refusal shows, and its next try asks).
    func askFolderTrust(_ ask: FolderTrustAsk) async -> Bool {
        guard folderTrust == nil else { return false }
        let mac = store.teams.flatMap(\.macs).first { $0.id == ask.macID }?.name ?? "Mac"
        return await withCheckedContinuation { continuation in
            folderTrust = PendingFolderTrust(ask: ask, macName: mac, continuation: continuation)
        }
    }

    /// The alert's answer, Trust Folder or Not Now; the question goes.
    func answerFolderTrust(_ pending: PendingFolderTrust, trust: Bool) {
        if folderTrust === pending { folderTrust = nil }
        pending.answer(trust)
    }
}

/// The question as an alert over the shell.
struct FolderTrustAlert: ViewModifier {
    let shell: ShellModel

    func body(content: Content) -> some View {
        content.alert(shell.folderTrust?.title ?? AgentStartCopy.trustTitle, isPresented: Binding(
            get: { shell.folderTrust != nil },
            set: { shown in
                guard !shown, let pending = shell.folderTrust else { return }
                shell.folderTrust = nil
                // A button's own answer runs first; Not Now is for an alert closed any other way.
                Task { @MainActor in pending.answer(false) }
            }
        ), presenting: shell.folderTrust) { pending in
            Button(AgentStartCopy.trustFolder) { shell.answerFolderTrust(pending, trust: true) }
                .accessibilityIdentifier("folderTrust.trust")
            Button(AgentStartCopy.notNow, role: .cancel) { shell.answerFolderTrust(pending, trust: false) }
                .accessibilityIdentifier("folderTrust.notNow")
        } message: { pending in
            Text(pending.message)
        }
    }
}
