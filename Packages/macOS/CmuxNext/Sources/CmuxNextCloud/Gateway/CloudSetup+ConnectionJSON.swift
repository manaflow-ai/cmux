import Foundation

extension CloudSetup.Connection {
    /// A `Connection` object of `_acpmux/connections`; nil for anything without an id.
    public init?(json: [String: Any]) {
        guard let id = json["id"] as? String, !id.isEmpty else { return nil }
        let endpoint = json["kind"] as? String == "endpoint"
        self.init(id: id, families: json["cloud_families"] as? [String] ?? json["families"] as? [String] ?? [],
                  signedIn: json["signed_in"] as? Bool ?? true, enabled: json["enabled"] as? Bool ?? true,
                  servesCloud: json["serves_cloud"] as? Bool ?? true,
                  canServeCloud: json["can_serve_cloud"] as? Bool,
                  endpointProfile: endpoint,
                  endpointCredentials: json["endpoint_credentials"] as? Bool == true, launchHarness: json["launch_harness"] as? String,
                  subscriptionCredentials: ["grok-plan", "copilot-plan", "kimi-plan"].contains(json["kind"] as? String ?? ""),
                  kind: json["kind"] as? String, credentialInstance: json["credential_instance"] as? String,
                  label: (json["label"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                  defaultFor: json["default_for"] as? [String] ?? [])
    }
}
