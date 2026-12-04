import Foundation

// `cloud-conversations-v1` commands (plans/cmux-next/home-cloud-proxy.md
// section 4). The daemon only transports: ConversationDO owns each cloud
// conversation and UserDO owns the inbox. Trusted local connections only.
// The requests are generated (swift_app/bindings.json, CloudConversations family).

extension CloudSessionSetRequest: CustomStringConvertible {
    /// A self-hosted chat server at `apiBaseURL`: no token; the server knows
    /// the person by their Tailscale login.
    public static func tailscale(apiBaseURL: String, clientVersion: String? = nil) -> Self {
        Self(apiBaseURL: apiBaseURL, auth: "tailscale", clientVersion: clientVersion)
    }

    /// Never prints the token.
    public var description: String {
        if let auth { return "cloud-session-set(\(apiBaseURL), auth: \(auth))" }
        return "cloud-session-set(\(apiBaseURL), expires_at: \(expiresAt ?? 0))"
    }
}
