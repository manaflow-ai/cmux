import CmuxNextAccounts
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDaemonService
import Foundation
import Testing

/// `cmux agent deliver-secrets --target agent-chat:<session id> --names A,B` (CloudHandlers+OwnMachineSecrets, CmuxNextAccounts ChatSecrets,
/// hq RFD 0211 VM item 4): one chat's secrets, sent to this Mac's acpmux (`_acpmux/chat_secrets_set`),
/// which holds them in memory with a TTL for that chat only (acpmux `chat_secrets.rs`, its own tests).
@MainActor @Suite(.serialized)
struct ChatSecretsDeliveryTests {



    /// The request is the shape acpmux `server/secrets.rs` reads: the session and a name-to-value map, no TTL
    /// (acpmux's own one-hour default, capped by it), and nothing else.
    @Test func theRequestCarriesTheSessionAndTheNamedValuesOnly() throws {
        let params = AcpmuxChatSecrets.params(session: "sess-42", values: [("API_KEY", "v1"), ("DATABASE_URL", "v2")])
        #expect(Set(params.keys) == ["sessionId", "secrets"])
        #expect(params["sessionId"] as? String == "sess-42")
        #expect(try #require(params["secrets"] as? [String: String]) == ["API_KEY": "v1", "DATABASE_URL": "v2"])
    }
}
