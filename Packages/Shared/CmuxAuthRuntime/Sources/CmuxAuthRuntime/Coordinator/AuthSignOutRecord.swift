public import Foundation

/// One local sign-out: how the session ended and why (``AuthCoordinator/lastSignOut``).
///
/// A session that ended on its own (its refresh token was rejected: revoked on the server or expired)
/// is the one case the person did not cause, so the app says so and asks them to sign in again instead
/// of going quiet (I29, 2026-12-03: a Mac signed out silently and every phone showed it "last seen").
///
/// ```swift
/// if coordinator.lastSignOut?.ending == .sessionEnded { showSignedOutPrompt() }
/// ```
public struct AuthSignOutRecord: Equatable, Sendable {
    /// How the session ended.
    public enum Ending: String, Equatable, Sendable {
        /// The person signed out.
        case deliberate
        /// The server no longer accepts the session (a definitive refresh rejection, or a validation
        /// that found no session and no refresh token left): revoked or expired.
        case sessionEnded = "session_ended"
        /// Anything else: a launch that asked to clear auth, a changed auth environment, a race inside
        /// another sign-out or sign-in.
        case other
    }

    public let ending: Ending
    /// The logged reason (no token, no account detail).
    public let reason: String
    public let at: Date

    public init(ending: Ending, reason: String, at: Date) {
        self.ending = ending
        self.reason = reason
        self.at = at
    }
}
