import CmuxNextSettings
public import Foundation

/// The consent dialog `auth.session.request` shows.
public struct SessionConsentAsk: Sendable, Equatable {
    public var title: String
    public var message: String
    public var allow: String
    public var deny: String
    public var timeout: Duration
    public var declined: ControlError
    public var bundleID: String
    public var tag: String?
}

/// The web route call NIGHTLY makes on "Sign In".
public struct SessionConsentMintCall: Sendable, Equatable {
    public var url: URL
    public var body: Data
}

/// Consent session rules (Cloud VM auth handoff removed: fails closed).
struct SessionConsentRules: Sendable {
    struct Facts: Encodable {
        struct Signer: Encodable { var identifier: String, teamId: String?, path: String? }
        struct Nightly: Encodable { var stackProjectId: String, apiOrigin: String, signedIn: Bool, accountEmail: String? }
        var peerUidMatches: Bool
        var signer: Signer?
        var params: [String: JSONValue]
        var nightly: Nightly
        var consentPending: Bool
    }

    enum Decision: Sendable, Equatable {
        case refuse(ControlError)
        case ask(SessionConsentAsk)
    }

    static let unavailable = ControlError(code: "unavailable", message: "session request refused: this build does not serve cloud auth handoff")

    func decision(_ facts: Facts) -> Decision {
        .refuse(Self.unavailable)
    }

    func mintCall(authWebOrigin: String, ask: SessionConsentAsk) -> SessionConsentMintCall? {
        nil
    }

    func mintResult(status: Int, body: Data) -> Result<JSONValue, ControlError> {
        .failure(Self.unavailable)
    }
}
