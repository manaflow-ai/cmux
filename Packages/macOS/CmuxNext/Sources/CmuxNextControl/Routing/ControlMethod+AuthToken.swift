public import CmuxNextActions
import CmuxNextSettings
public import Foundation

/// A token `auth.token` hands out: a short-lived cmux access token for one team
/// (cmux-platform#111). The app mints it (CmuxNextCloud's CloudAccessToken).
public struct AuthTokenGrant: Sendable, Equatable {
    public var accessToken: String
    public var team: String
    public var user: String?
    public var expiresAt: Date?
    /// The cmux API that issued it.
    public var apiOrigin: URL

    public init(accessToken: String, team: String, user: String?, expiresAt: Date?, apiOrigin: URL) {
        self.accessToken = accessToken
        self.team = team
        self.user = user
        self.expiresAt = expiresAt
        self.apiOrigin = apiOrigin
    }
}

/// Why the mint gave no token: `code` is the socket error's code (`not_signed_in`, `no_team`,
/// `invalid_params`, `forbidden`, `managed`, `client_too_old`, `unavailable`, `bad_reply`, `local_failure`) and `detail`
/// the owner's refusal code, the minimum app version, or what went wrong (`keychain(-25244: …)`). `team` is the backend team the mint was for, when known:
/// with no `--team` it is the app's own team, which the refusal names (never "-").
public struct AuthTokenRefusal: Error, Sendable, Equatable {
    public var code: String
    public var detail: String?
    public var team: String?

    public init(code: String, detail: String? = nil, team: String? = nil) {
        self.code = code
        self.detail = detail
        self.team = team
    }

    /// A `forbidden` refusal that is about membership (no owner code, `auth.forbidden`, `team.not_member`). Any
    /// other owner code (`owner.state_full`, `owner.migrating`, ...) is not, and its text says the code instead.
    var isMembership: Bool {
        guard let detail else { return true }
        return detail == "auth.forbidden" || detail == "team.not_member"
    }
}

/// What `auth.token` mints for: the asked `team` (nil: the app's own), or with `machineRoutes` the team the app makes
/// and lists this Mac's Cloud machines in (`CloudAccessToken.machineRoutesTeam`; `team` is then nil).
public struct AuthTokenAsk: Sendable, Equatable {
    public var team: String?
    public var machineRoutes: Bool

    public init(team: String?, machineRoutes: Bool = false) {
        self.team = team
        self.machineRoutes = machineRoutes
    }
}

extension ControlMethod {
    /// `auth.token` (`cmux auth token [--team T]`, docs/cmux-next/auth-token.md): a fresh
    /// token from the app's signed-in session, so `export CMUX_TOKEN=$(cmux auth token)` works
    /// for the platform API and the hosted MCP. No refresh token and no session leave the app.
    /// Any process this socket admits can ask, as it can already drive Cloud through the app;
    /// off with Cloud (`ActionFeature(controlMethod:)`). Nothing here logs the token.
    ///
    /// `purpose: "machine-routes"` (`cmux auth token --machine-routes`, acpmux's Auto mode) asks `mint` for the team
    /// the app makes and lists this Mac's Cloud machines in, not the active one (chat-move readback, run 46827880157: the active team had no machine, so every move to Cloud was refused
    /// `auto.no_machine` while the personal team held 18).
    ///
    /// `purpose: "inference"` (`cmux auth token --inference`, the built-in cmux models harness's `apiKeyHelper`) is
    /// the same mint signed in; signed out, `anonymous` answers it with this Mac's free Particle lease (`cmuxanon_…`,
    /// about two minutes), when the app offers one. Any other signed-out ask stays `not_signed_in`.
    public static func authToken(
        disabledFeatures: @escaping @MainActor @Sendable () -> Set<ActionFeature>,
        isSignedIn: @escaping @MainActor @Sendable () -> Bool,
        mint: @escaping @Sendable (_ ask: AuthTokenAsk) async throws -> AuthTokenGrant,
        anonymous: (@Sendable () async throws -> AuthTokenGrant)? = nil
    ) -> ControlMethod {
        .async("auth.token") { call in
            let (disabled, signedIn) = await MainActor.run { (disabledFeatures(), isSignedIn()) }
            if let refusal = ControlError.policyRefusal("auth.token", disabled: disabled) { throw refusal }
            guard signedIn else {
                guard let anonymous, call.params["purpose"]?.stringValue == inferencePurpose,
                      call.params["team"]?.stringValue.map({ $0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? true else {
                    throw authTokenError(AuthTokenRefusal(code: "not_signed_in"), team: nil)
                }
                do {
                    return authTokenReply(try await anonymous(), now: Date())
                } catch let refusal as AuthTokenRefusal {
                    throw authTokenError(refusal, team: nil)
                }
            }
            let team = try authTokenTeam(call.params)
            let forMachineRoutes = try authTokenForMachineRoutes(call.params, team: team)
            do {
                return authTokenReply(try await mint(AuthTokenAsk(team: team, machineRoutes: forMachineRoutes)), now: Date())
            } catch let refusal as AuthTokenRefusal {
                throw authTokenError(refusal, team: team)
            }
        }.withDeadline(.fixed(.seconds(25)))
    }

    /// Whether the ask is `purpose: "machine-routes"`. Any other purpose, or one beside a `team`, is `invalid_params`.
    static func authTokenForMachineRoutes(_ params: [String: JSONValue], team: String?) throws -> Bool {
        guard let raw = params["purpose"], !raw.isNull else { return false }
        // Signed in, an inference token is the plain mint for the asked (or the app's own) team.
        if raw.stringValue == inferencePurpose { return false }
        guard raw.stringValue == "machine-routes", team == nil else {
            throw authTokenError(AuthTokenRefusal(code: "invalid_params"), team: team)
        }
        return true
    }

    /// The asked team (`team`), or nil for the app's own team. Empty reads as not given.
    static func authTokenTeam(_ params: [String: JSONValue]) throws -> String? {
        guard let raw = params["team"], !raw.isNull else { return nil }
        guard let team = raw.stringValue?.trimmingCharacters(in: .whitespaces) else {
            throw authTokenError(AuthTokenRefusal(code: "invalid_params"), team: nil)
        }
        return team.isEmpty ? nil : team
    }

    /// The `purpose` of `cmux auth token --inference`.
    static let inferencePurpose = "inference"

    /// The answer: the token and what a script needs beside it, never a refresh token.
    /// `expires_at` is ISO 8601 UTC, `expires_in` whole seconds from `now`.
    static func authTokenReply(_ grant: AuthTokenGrant, now: Date) -> JSONValue {
        var fields: [String: JSONValue] = [
            "access_token": .string(grant.accessToken),
            "token_type": .string("Bearer"),
            "team": .string(grant.team),
            "user": grant.user.map(JSONValue.string) ?? .null,
            "api_origin": .string(grant.apiOrigin.absoluteString),
            "expires_at": .null,
            "expires_in": .null,
        ]
        if let expiry = grant.expiresAt, expiry.timeIntervalSince(now).isFinite {
            fields["expires_at"] = .string(ISO8601DateFormatter().string(from: expiry))
            // Whole seconds, clamped, so a garbled `exp` reads as at most a day.
            let seconds = min(max(0, expiry.timeIntervalSince(now)), 86_400).rounded(.down)
            fields["expires_in"] = JSONValue(foundation: NSNumber(value: seconds)) ?? .null
        }
        return .object(fields)
    }

    /// A refusal as this socket's error, with its message in the person's language. It names the team the mint
    /// was for: the refusal's own, else the asked `team`.
    static func authTokenError(_ refusal: AuthTokenRefusal, team: String?) -> ControlError {
        let detail: JSONValue? = refusal.detail.map { ["detail": .string($0)] }
        let message: String = switch refusal.code {
        case "not_signed_in":
            ControlStrings.text("control.authToken.notSignedIn", "Sign in to cmux first: run `cmux cloud sign-in`, or choose Sign In in the cmux app.")
        case "no_team":
            ControlStrings.text("control.authToken.noTeam", "Choose a cmux team in the cmux app first, or pass --team.")
        case "invalid_params":
            ControlStrings.text("control.authToken.invalidTeam", "--team takes a cmux team id: team_ and 20 hex digits.")
        case "forbidden" where refusal.isMembership:
            ControlStrings.format("control.authToken.refused", "cmux Cloud refused a token for team %@. Check that your account belongs to it.", refusal.team ?? team ?? "-")
        case "forbidden":
            // Any other owner code is the account's or the service's trouble, not membership: the probe account's full
            // head (`owner.state_full`, 2026-11-24 and 11-25) read as "check that your account belongs to it" for a day.
            ControlStrings.format("control.authToken.refusedCode", "cmux Cloud refused a token for team %1$@ (%2$@). Run cmux auth token again; if it keeps happening, this account needs a fix on the cmux side.", refusal.team ?? team ?? "-", refusal.detail ?? "-")
        case "client_too_old":
            ControlStrings.text("control.authToken.clientTooOld", "This team needs a newer cmux. Install the newest cmux, then run cmux auth token again.")
        case "managed":
            ControlStrings.text("control.authToken.managed", "Your organization limits cmux on this Mac to its managed team, so a token for another team isn't available.")
        case "unavailable":
            // retry-prompt-ok: a socket API reply to a script, which owns its own retry
            ControlStrings.text("control.authToken.unreachable", "cmux Cloud didn't answer. Try again in a moment.")
        case "device_blocked":
            ControlStrings.text("control.authToken.deviceBlocked", "This Mac can't use free cmux models without an account. Sign in to cmux to keep using them.")
        case "anon_declined":
            ControlStrings.text("control.authToken.anonDeclined", "Particle-1 runs without an account only after you agree to its terms. Send again and choose Agree and Use, or sign in to cmux.")
        case "local_failure":
            ControlStrings.text("control.authToken.localFailure", "cmux on this Mac couldn't make a token. Run cmux auth token again.")
        default:
            ControlStrings.text("control.authToken.badReply", "cmux Cloud sent an answer cmux can't use. Run cmux auth token again.")
        }
        // What went wrong rides in the text too, as the system said it (a terminal prints only the message): the
        // probe's "answer cmux can't use" was a Keychain refusal no one could see (2026-11-15).
        // A forbidden refusal's owner code is already in its text (or is plain membership), so it is not repeated.
        let cause = refusal.code == "forbidden" || refusal.code == "client_too_old" ? nil : refusal.detail
        return ControlError(code: refusal.code == "bad_reply" ? "unavailable" : refusal.code,
                            message: cause.map { "\(message) (\($0))" } ?? message, data: detail)
    }
}
