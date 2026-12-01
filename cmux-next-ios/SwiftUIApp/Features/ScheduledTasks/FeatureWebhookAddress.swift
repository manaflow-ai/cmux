import Foundation

struct FeatureWebhookAddress: Equatable {
    let address: String
    let copyable: Bool
    let note: String?

    init(endpoint: ScheduledTaskWebhookEndpoint, httpBaseURL: String?) {
        if let url = endpoint.url {
            address = url
            copyable = true
            note = nil
        } else if let httpBaseURL, let base = URL(string: httpBaseURL),
                  ["http", "https"].contains(base.scheme?.lowercased() ?? ""), base.host != nil,
                  let url = URL(string: endpoint.path, relativeTo: base)?.absoluteURL {
            address = url.absoluteString
            copyable = true
            let host = url.host?.lowercased() ?? ""
            let local = host == "localhost" || host.hasSuffix(".localhost") || host == "[::1]"
                || host == "::1" || host.hasPrefix("127.")
            note = local
                ? "Only this computer can call this address."
                : "Works wherever this environment is reachable, including over LAN or Tailscale."
        } else {
            address = endpoint.path
            copyable = false
            note = "Use a reachable LAN or Tailscale address for webhook delivery."
        }
    }
}
