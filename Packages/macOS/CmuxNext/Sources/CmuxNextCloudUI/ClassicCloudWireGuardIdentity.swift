import CryptoKit
import Foundation

/// Ephemeral WireGuard client identity for one classic VM tunnel.
nonisolated struct ClassicCloudWireGuardIdentity: Sendable {
    private let key = Curve25519.KeyAgreement.PrivateKey()

    var publicKey: String { key.publicKey.rawRepresentation.base64EncodedString() }

    enum ConfigurationError: Error { case missingInterface }

    @concurrent func config(byFilling enrolled: String) async throws -> String {
        var lines = enrolled.components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "[interface]"
        }) else { throw ConfigurationError.missingInterface }
        let end = lines.indices.dropFirst(start + 1).first {
            lines[$0].trimmingCharacters(in: .whitespaces).hasPrefix("[")
        } ?? lines.endIndex
        let privateLine = "PrivateKey = \(key.rawRepresentation.base64EncodedString())"
        let fields = lines[(start + 1)..<end].filter {
            $0.components(separatedBy: "=")[0].trimmingCharacters(in: .whitespaces).lowercased() != "privatekey"
        }
        lines.replaceSubrange((start + 1)..<end, with: [privateLine] + fields)
        return lines.joined(separator: "\n")
    }
}
