package import CmuxNextCloud
package import Foundation

extension CloudAgentCredentials.Failure {
    /// Localizes a model-connection refusal using the hosting app's catalog.
    package func modelConnectionNotice(harness: String?, bundle: Bundle) -> String {
        guard case .refused(let reason) = self else {
            return generic(bundle: bundle)
        }
        switch reason {
        case "connections.disabled", "connections.not_cloud":
            return String(localized: "cloud.modelConnection.disabled", defaultValue: "This connection is turned off for Cloud chats.", bundle: bundle)
        case "connections.model_unavailable":
            return String(localized: "cloud.modelConnection.modelUnavailable", defaultValue: "This connection cannot use this model. Choose another model or connection.", bundle: bundle)
        case "chatgpt.network", "subscription.network":
            return String(localized: "cloud.modelConnection.offline", defaultValue: "This connection is offline. Try again when you are connected.", bundle: bundle)
        case "chatgpt.keychain_locked", "subscription.keychain_locked":
            let provider = ["codex": "ChatGPT", "grok": "SuperGrok", "github-copilot": "GitHub Copilot", "opencode": "Kimi Code"][harness ?? "codex"] ?? "ChatGPT"
            return String(format: String(localized: "cloud.modelConnection.keychainLocked", defaultValue: "Unlock your Mac's keychain to use %@.", bundle: bundle), provider)
        default:
            if requiresSignIn || reason == "connections.expired" {
                return String(localized: "cloud.modelConnection.expired", defaultValue: "This connection has expired. Reconnect it in Settings > Models.", bundle: bundle)
            }
            return generic(bundle: bundle)
        }
    }

    /// The generic text covers every reason the cases above do not name, so the reason's code goes beside it: a
    /// person (or a probe) can tell `connections.secret_unresolved` from `acpmux.person_line_closed` (2026-11-29:
    /// production starts failed for hours with only this sentence).
    private func generic(bundle: Bundle) -> String {
        String(localized: "cloud.modelConnection.unavailable", defaultValue: "The connection is temporarily unavailable.", bundle: bundle) + " (\(reasonCode))"
    }

    /// A short code naming this failure, for a start's refusal to carry beside its words: the refusal's
    /// reason, or `credential.unavailable` for a connection this Mac could not give.
    package var reasonCode: String {
        switch self {
        case .refused(let reason): reason
        case .unavailable: "credential.unavailable"
        }
    }
}
