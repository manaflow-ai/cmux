import Foundation

extension AuthCoordinator {
    /// Resolves a coherent backend credential pair within one cancellable
    /// network deadline, including launch restore. Session changes reject the
    /// capture; transient refresh failures preserve the existing session.
    /// - Returns: The current access and refresh tokens.
    /// - Throws: Cancellation on cancellation or session replacement, timedOut
    ///   at the deadline, networkError on a recoverable failure, or unauthorized
    ///   when available storage has no recoverable session. A definitive failure
    ///   of the current signed-in session clears its published auth state.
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
            // Only the winning read may publish a sign-out. A late read must
            // never clear a newer session or a transition-owned token store.
            try Task.checkCancellation()
            guard sessionGeneration == generation else { throw CancellationError() }
            guard !sessionTokenTransitionIsActive else { throw AuthError.networkError }
            if isAuthenticated && !launch.mockDataEnabled {
                clearAuthState(reason: "cloud token read failed and no refresh token survives", preservePendingCode: true)
            }
            throw AuthError.unauthorized
        }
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
