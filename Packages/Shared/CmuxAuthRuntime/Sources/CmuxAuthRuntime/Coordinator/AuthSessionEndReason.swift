/// Why the last signed-in session ended (``AuthCoordinator/sessionEndReason``), so the app can
/// tell the person when it ended by itself instead of signing them out with no word.
public enum AuthSessionEndReason: String, Equatable, Sendable {
    /// The person signed out (``AuthCoordinator/signOut(onSignedOut:teardownTimeout:)``):
    /// nothing to tell them.
    case signedOut
    /// The session's credentials died: the refresh token was refused and dropped, or no token
    /// survives in readable storage.
    case expired
    /// The server refused the session while its refresh token was still stored: it was revoked
    /// or signed out elsewhere.
    case remote

    /// Whether the session ended by itself, so the person is asked to sign in again.
    public var endedBySelf: Bool { self != .signedOut }
}

#if DEBUG || CMUX_BENCH_HOOKS || CMUX_DEV_AUTH
extension AuthCoordinator {
    /// Tagged DEV builds only (`debug.cloud.end_session`, the GUI proof of the "session expired"
    /// and offline notices): ends a live session the way the runtime does when it ends by itself
    /// (`.expired`, `.remote`: the same ``clearAuthState(reason:preservePendingCode:sessionTransitionAlreadyAnnounced:ending:)``),
    /// or, with nil, keeps it as an offline launch keeps it, unverified.
    public func debugEndSession(_ ending: AuthSessionEndReason?) {
        guard let ending else { isSessionUnverified = currentUser != nil; return }
        clearAuthState(reason: "debug.cloud.end_session", ending: ending)
    }
}
#endif
