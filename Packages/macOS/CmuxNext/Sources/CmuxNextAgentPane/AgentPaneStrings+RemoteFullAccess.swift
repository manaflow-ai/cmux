import Foundation

extension AgentPaneView {
    /// A keyed SSH daemon still needs a separate, authenticated grant before a chat may skip
    /// permission prompts. The grant is per machine and disappears when that daemon run changes.
    static func remoteFullAccessTitle(_ machine: String) -> String {
        String(format: String(localized: "agentPane.remoteFullAccess.title", defaultValue: "Full access is unavailable on %@", bundle: .localizedModule), machine)
    }

    static func remoteFullAccessDetail(_ machine: String) -> String {
        String(format: String(localized: "agentPane.remoteFullAccess.detail", defaultValue: "SSH chats on %@ stay in Ask until you grant Full access for this machine. The grant is tied to its current daemon run. Chats already started in Ask stay there.", bundle: .localizedModule), machine)
    }

    static var remoteFullAccessGrant: String {
        String(localized: "agentPane.remoteFullAccess.grant", defaultValue: "Grant Full access", bundle: .localizedModule)
    }

    static var remoteFullAccessGrantFailed: String {
        // retry-prompt-ok: local authentication is a user choice and cannot be retried automatically.
        String(localized: "agentPane.remoteFullAccess.grantFailed", defaultValue: "Full access was not granted. Authenticate on this Mac, then try again.", bundle: .localizedModule)
    }
}
