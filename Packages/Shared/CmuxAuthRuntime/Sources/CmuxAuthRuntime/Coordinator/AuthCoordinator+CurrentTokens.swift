import Foundation

extension AuthCoordinator {
    /// Resolves a coherent backend credential pair within one cancellable
    /// network deadline, including launch restore. Session changes reject the
    /// capture; transient refresh failures preserve the existing session.
    /// - Returns: The current access and refresh tokens.
    /// - Throws: Cancellation on cancellation or session replacement, timedOut
    ///   at the deadline, networkError on a recoverable failure, or unauthorized
    ///   when available storage has no recoverable session (which also signs the
    ///   app out, as ``accessToken()`` does).
    public func currentTokens() async throws -> (accessToken: String, refreshToken: String) {
        try Task.checkCancellation()
        let deadline = clock.authTokenDeadline(after: timeouts.network)
        // Bootstrap owns sign-in, which joins existing token work. Waiting for
        // bootstrap is read-only and must stay outside that ownership registry.
        try await withAuthPhaseTimeout(
            .accessToken, duration: timeouts.network, clock: clock, log: log,
            registry: phaseTimeoutRegistry,
            blocksRetriesWhileTimedOutOperationActive: false,
            deadline: deadline
        ) {
            await self.awaitBootstrapped()
        }
        try Task.checkCancellation()
        guard !deadline.hasExpired() else { throw AuthError.timedOut }
        let generation = sessionGeneration
        do {
            return try await runTokenTouchingPhase(
                .accessToken,
                timeout: deadline.remaining(),
                deadline: deadline
            ) {
                return try await self.captureCloudTokens()
            }
        } catch AuthError.unauthorized {
            throw await endSessionTheStoreLost(readUnder: generation)
        }
    }

    /// This read backs every Cloud request and the iPhone host. When it finds the session gone (the auth service
    /// definitively rejected the refresh token and the store was cleared), the app signs out the way
    /// ``accessToken()`` does: the Mac says it is signed out and the iPhone host stops. Before this, the app stayed
    /// "signed in" with an empty store and said nothing (I29 path f). Only the session the read began under, only
    /// while it is still signed in, and never while a sign-in or sign-out owns the store. A mock-data launch keeps
    /// its mock account, and a dev-auth launch signs in again first (``accessToken()`` does both too).
    /// - Returns: The error the caller throws: `unauthorized`, or `networkError` after a dev-auth sign-in.
    private func endSessionTheStoreLost(readUnder generation: UInt64) async -> AuthError {
        func stillTheSessionThatEnded() -> Bool {
            isAuthenticated && sessionGeneration == generation && !sessionTokenTransitionIsActive
        }
        guard stillTheSessionThatEnded() else { return .unauthorized }
        #if DEBUG
        if launch.mockDataEnabled { return .unauthorized }
        #endif
        if await devAuthAccessTokenFallback() != nil { return .networkError }
        guard stillTheSessionThatEnded() else { return .unauthorized }
        clearAuthState(reason: "cloud token read failed and no refresh token survives", ending: .sessionEnded,
                       preservePendingCode: true)
        return .unauthorized
    }

    private func captureCloudTokens() async throws -> (accessToken: String, refreshToken: String) {
        try Task.checkCancellation()
        guard activeSignInFlows.isEmpty, !isCapturingSignOutCredentials else { throw AuthError.networkError }
        let generation = sessionGeneration
        let pair = try await coherentTokenPairWithoutStateClear()
        try Task.checkCancellation()
        guard sessionGeneration == generation else { throw CancellationError() }
        guard activeSignInFlows.isEmpty, !isCapturingSignOutCredentials else { throw AuthError.networkError }
        return pair
    }
}
