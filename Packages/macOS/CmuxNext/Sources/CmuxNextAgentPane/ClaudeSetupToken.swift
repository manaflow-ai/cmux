import Foundation

/// Where the chat's Add account puts a setup token: the login Keychain, written by acpmux itself
/// (`_acpmux/connections/secret.store`, as Settings > Models' `KeychainModelKeyStore` does), so the item
/// trusts acpmux and not `/usr/bin/security`. acpmux gets back only its `keychain:SERVICE/ACCOUNT`
/// reference; the token goes only over acpmux's unix socket.
protocol ClaudeTokenStoring: Sendable {
    /// Stores TOKEN; answers its `keychain:` reference.
    func store(_ token: String, socket: String) async throws -> String
    /// Takes a stored token back out by its reference (an add acpmux refused).
    func delete(_ reference: String, socket: String) async
}

struct AcpmuxClaudeTokenStore: ClaudeTokenStoring {
    func store(_ token: String, socket: String) async throws -> String {
        let account = "claude-token-\(UUID().uuidString.lowercased().prefix(8))"
        let reply = try await AcpmuxStatusClient.call(socketPath: socket, method: AcpmuxHarnessMethod.connectionsSecretStore.rawValue,
                                                      params: ["account": account, "label": "cmux claude-token API key", "secret": token],
                                                      deadline: .seconds(20), detailed: true)
        guard let reference = reply["secret"] as? String, reference.hasPrefix("keychain:") else {
            throw AcpmuxStatusClient.Failure.rpc("the token could not be stored in the Keychain")
        }
        return reference
    }

    func delete(_ reference: String, socket: String) async {
        // acpmux's reference is `keychain:SERVICE/ACCOUNT`; `secret.delete` removes only an item
        // `secret.store` wrote, by its account.
        let parts = reference.split(separator: "/", omittingEmptySubsequences: false)
        guard reference.hasPrefix("keychain:"), parts.count == 2, !parts[1].isEmpty else { return }
        let account = String(parts[1])
        _ = try? await AcpmuxStatusClient.call(socketPath: socket, method: AcpmuxHarnessMethod.connectionsSecretDelete.rawValue,
                                               params: ["account": account], deadline: .seconds(20), detailed: true)
    }
}
