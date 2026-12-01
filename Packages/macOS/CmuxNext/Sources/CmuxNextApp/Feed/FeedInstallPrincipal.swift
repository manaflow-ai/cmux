import CmuxNextCompat
import CmuxNextFeedClient
import Foundation
import Observation

/// Local stub for the install principal now that Cloud feed handoff has been removed.
@MainActor
@Observable
final class FeedInstallPrincipal {
    private(set) var installID: String?

    init() {}

    func refresh() {}

    func ensureInstallID() async -> String? { installID }

    func call(_ path: String, _ body: [String: Any]) async throws -> [String: Any] {
        throw FeedServiceError.signedOut
    }

    func presenceKeys() async throws
        -> (context: FeedApproveProofCheck.Context, keys: [String: FeedApproveProofCheck.Key]) {
        throw FeedServiceError.signedOut
    }

    /// The `inst` claim of an install token.
    nonisolated static func install(ofToken token: String) -> String? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let install = claims["inst"] as? String, !install.isEmpty else { return nil }
        return install
    }
}
