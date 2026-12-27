#if os(iOS)
import SwiftUI

/// Opens the live fork a chat continues in when switching between accounts with separate session
/// folders.
struct AccountSwitchAlert: ViewModifier {
    let store: AgentChatStore
    let openSession: (@MainActor (_ sessionID: String, _ harness: String, _ title: String?) async -> Void)?

    func body(content: Content) -> some View {
        content
            // `initial`: the fork may come while an approval card stands in the composer's place.
            .onChange(of: store.accountFork, initial: true) { openFork() }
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
