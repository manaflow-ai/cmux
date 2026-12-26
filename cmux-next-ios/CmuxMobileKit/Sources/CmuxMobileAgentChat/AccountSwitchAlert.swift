#if os(iOS)
import SwiftUI

/// The question before a started chat moves to another account, and the opening of the fork a chat
/// goes on in when the two accounts can't share its session. What the switch costs is the Mac's
/// alert's words (`AccountSwitchDialog.tsx`).
struct AccountSwitchAlert: ViewModifier {
    let store: AgentChatStore
    let openSession: (@MainActor (_ sessionID: String, _ harness: String, _ title: String?) async -> Void)?

    func body(content: Content) -> some View {
        content
            .alert(Text(title), isPresented: Binding(get: { store.pendingAccountSwitch != nil },
                                                     set: { if !$0 { store.cancelAccountSwitch() } })) {
                Button(String(localized: "mobile.agentChat.accountSwitch.cancel", defaultValue: "Cancel", bundle: .module), role: .cancel) {
                    store.cancelAccountSwitch()
                }
                Button(String(localized: "mobile.agentChat.accountSwitch.confirm", defaultValue: "Switch Account", bundle: .module)) {
                    store.confirmAccountSwitch()
                }
                .keyboardShortcut(.defaultAction)
            } message: {
                Text(message)
            }
            // `initial`: the fork may come while an approval card stands in the composer's place.
            .onChange(of: store.accountFork, initial: true) { openFork() }
    }

    private var title: String {
        let name = store.pendingAccountSwitch?.displayName ?? ""
        return String(localized: "mobile.agentChat.accountSwitch.title", defaultValue: "Switch to \(name)?", bundle: .module)
    }

    /// Read as it shows: a turn that starts under the alert is named too.
    private var message: String {
        let running = store.subagents.count { $0.state == .running }
        var lines: [String] = []
        if store.isRunning {
            lines.append(String(localized: "mobile.agentChat.accountSwitch.turn", defaultValue: "The current turn stops now.", bundle: .module))
        }
        lines.append(running > 0
            ? String(localized: "mobile.agentChat.accountSwitch.workRunning",
                     defaultValue: "Subagents and background commands may stop. Subagents running now: \(running).", bundle: .module)
            : String(localized: "mobile.agentChat.accountSwitch.work",
                     defaultValue: "Any subagents or background commands still running may stop.", bundle: .module))
        lines.append(String(localized: "mobile.agentChat.accountSwitch.cache",
                            defaultValue: "The prompt cache is lost, so the next turn is slower and costs more.", bundle: .module))
        lines.append(String(localized: "mobile.agentChat.accountSwitch.limits",
                            defaultValue: "Usage limits and billing are the new account’s own.", bundle: .module))
        let keeps = String(localized: "mobile.agentChat.accountSwitch.keeps",
                           defaultValue: "This chat keeps its history, model and effort. Your next message runs on the new account.", bundle: .module)
        return keeps + "\n\n" + lines.joined(separator: "\n")
    }

    private func openFork() {
        guard let id = store.takeAccountFork() else { return }
        guard let openSession else {
            store.clientError = String(
                localized: "mobile.agentChat.accountSwitch.continued",
                defaultValue: "This chat continues in a copy on the new account. Open it from Chats.",
                bundle: .module
            )
            return
        }
        Task { await openSession(id, store.summary.harness, store.summary.name) }
    }
}
#endif
