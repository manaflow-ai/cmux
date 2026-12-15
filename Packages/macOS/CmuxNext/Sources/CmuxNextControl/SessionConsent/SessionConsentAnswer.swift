import Foundation

/// What a signed-out build's `auth.session.request` to cmux NIGHTLY came back with (``SessionConsentClient``).
/// Only ``session(accessToken:refreshToken:)`` holds tokens, and ``description`` never prints them.
public enum SessionConsentAnswer: Sendable, Equatable, CustomStringConvertible {
    /// NIGHTLY minted a NEW session for this build after the person chose Sign In.
    case session(accessToken: String?, refreshToken: String)
    /// NIGHTLY refused, with its code (`forbidden` for a Don't Allow or no answer, `not_found`, `busy`,
    /// `backend_mismatch`, `unauthorized`, `mint_failed`, ...) and its message.
    case refused(code: String, message: String)
    /// No answer from NIGHTLY, and why. `asked`: the request reached a NIGHTLY this client checked, so the person
    /// may have seen its alert; false when there was no NIGHTLY to ask (none listening, or not cmux's NIGHTLY).
    case failed(reason: String, asked: Bool)

    /// One line for the log: the refusal's code and message, or the failure's reason.
    public var description: String {
        switch self {
        case .session(let access, _): "a new session (\(access == nil ? "refresh token only" : "access and refresh tokens"))"
        case .refused(let code, let message): "\(code) (\(message))"
        case .failed(let reason, _): reason
        }
    }

    /// The line a signed-out build logs for this answer (`auth`), never a token.
    public var logLine: String {
        switch self {
        case .session: "NIGHTLY sent a new session for this build: \(description)"
        case .refused: "NIGHTLY refused the session request: \(description)"
        case .failed(_, let asked): asked ? "NIGHTLY did not answer the session request: \(description)"
            : "No session request sent: \(description)"
        }
    }

    /// Why NIGHTLY did not sign this build in, for the person (Settings > Accounts); nil for a session, and for no
    /// NIGHTLY to ask, which is the log's alone: a build launched with no NIGHTLY running asked nobody anything.
    public var failureForPerson: String? {
        switch self {
        case .session: nil
        case .refused(_, let message): message
        case .failed(let reason, let asked): asked ? reason : nil
        }
    }
}
