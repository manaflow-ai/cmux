import Foundation

// `cloud-conversations-v1` session lease (plans/cmux-next/home-cloud-proxy.md section 4). The requests
// (`CloudSessionSetRequest`, `CloudSessionClearRequest`, `CloudSessionStatusRequest`) are generated from the
// schema (cmux-tui/bindings/codegen/swift_app/bindings.json); what only the app says stays here.

extension CloudSessionSetRequest: CustomStringConvertible {
    /// A self-hosted chat server the daemon reaches over Tailscale (`auth: "tailscale"`, `cloud-selfhost-v1`):
    /// no token and no expiry.
    public static func tailscale(apiBaseURL: String, clientVersion: String? = nil) -> Self {
        Self(apiBaseURL: apiBaseURL, clientVersion: clientVersion, auth: "tailscale")
    }

    /// Never the token.
    public var description: String {
        if let auth { return "cloud-session-set(\(apiBaseURL), auth: \(auth))" }
        return "cloud-session-set(\(apiBaseURL), expires_at: \(expiresAt ?? 0))"
    }
}
