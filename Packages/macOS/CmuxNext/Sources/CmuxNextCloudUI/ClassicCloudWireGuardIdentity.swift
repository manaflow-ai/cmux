import CryptoKit
import Foundation

/// Ephemeral WireGuard client identity for one classic VM tunnel.
struct ClassicCloudWireGuardIdentity {
    private let key = Curve25519.KeyAgreement.PrivateKey()

    var publicKey: String { key.publicKey.rawRepresentation.base64EncodedString() }

    func config(byFilling enrolled: String) -> String {
        let privateLine = "PrivateKey = \(key.rawRepresentation.base64EncodedString())"
        var replaced = false
        let lines = enrolled.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            guard line.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("privatekey") else { return String(line) }
            replaced = true
            return privateLine
        }
        return replaced ? lines.joined(separator: "\n") : "\(privateLine)\n\(enrolled)"
    }
}
