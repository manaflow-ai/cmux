internal import CMUXAuthCore
import Foundation
#if canImport(OSLog)
import OSLog
#endif
import StackAuth

private let authLog = Logger(subsystem: "ai.manaflow.cmux", category: "auth")

extension AuthCoordinator {
    // MARK: - Priming

    /// The one-shot launch bootstrap ``AuthCoordinator/start()`` runs: on an
    /// auth-environment switch, drop the other Stack project's persisted
    /// tokens BEFORE the restore probe — stale foreign-project tokens must
    /// neither restore nor make `shouldStartAutoLogin` skip the DEBUG
    /// auto-login — then run the normal existing-session check.
    func bootstrapSession() async {
        if launch.shouldClearStoredSessionBeforePriming {
            await clearPersistedStackSession(cause: "auth_environment_switched")
        }
        await checkExistingSession()
    }

    func primeSessionState() {
        if launch.clearAuthRequested {
            clearAuthState(reason: "launch asked to clear auth")
            Task { await clearPersistedAuthForUITest() }
            return
        }

        // Auth-environment switch: drop the other Stack project's local
        // caches synchronously so no stale identity primes or flashes — but
        // unlike the UI-test clear above, do NOT return: normal priming
        // continues, so DEBUG auto-login credentials keep working on this
        // same launch. ``AuthCoordinator/start()`` clears the persisted
        // tokens (awaited) before the restore probe.
        if launch.shouldClearStoredSessionBeforePriming {
            clearAuthState(reason: "auth environment changed")
        }

        #if DEBUG
        if launch.mockDataEnabled {
            apply(.primed(
                clearAuthRequested: false,
                mockDataEnabled: true,
                fixtureUser: nil,
                autoLoginCredentials: nil,
                cachedUser: nil,
                hasTokens: false,
                mockUser: Self.uiTestMockUser
            ))
            return
        }

        if let fixtureUser {
            authLog.debug("Using auth fixture user")
            apply(.primed(
                clearAuthRequested: false,
                mockDataEnabled: false,
                fixtureUser: fixtureUser,
                autoLoginCredentials: nil,
                cachedUser: fixtureUser,
                hasTokens: true,
                mockUser: Self.uiTestMockUser
            ))
            return
        }
        #endif

        // After the DEBUG-only mock and fixture states, as before; a capture build (`environmentAutoLogin`) too.
        if launch.environmentAutoLogin, autoLoginCredentials != nil {
            authLog.debug("Auto-login credentials detected")
            apply(.primed(
                clearAuthRequested: false,
                mockDataEnabled: false,
                fixtureUser: nil,
                autoLoginCredentials: autoLoginCredentials,
                cachedUser: loadCachedUser(),
                hasTokens: sessionCache.hasTokens,
                mockUser: Self.uiTestMockUser
            ))
            return
        }

        apply(.primed(
            clearAuthRequested: false,
            mockDataEnabled: false,
            fixtureUser: nil,
            autoLoginCredentials: nil,
            cachedUser: loadCachedUser(),
            hasTokens: sessionCache.hasTokens,
            mockUser: Self.uiTestMockUser
        ))
    }

    func checkExistingSession(retryOnStorageAvailable: Bool = true) async {
        if launch.clearAuthRequested { return }
        // Join overlapping runs so every foreground caller observes the same
        // completed auth verdict before starting dependent network work.
        if isRevalidatingSession {
            await withCheckedContinuation { continuation in
                guard isRevalidatingSession else {
                    continuation.resume()
                    return
                }
                sessionRevalidationWaiters.append(continuation)
            }
            return
        }
        isRevalidatingSession = true
        defer { completeSessionRevalidation() }
        // A 429 on the user fetch or team load is reported, with the backoff
        // it sets, by noteTeamScopeFailure as a session check.
        await StackAuthRateLimitReporting.$callerReports.withValue(true) {
            await checkExistingSessionBody(
                retryOnStorageAvailable: retryOnStorageAvailable,
                failedReadRetries: 0
            )
        }
    }

    private func checkExistingSessionBody(
        retryOnStorageAvailable: Bool,
        failedReadRetries: Int
    ) async {
        let generation = sessionGeneration
        let storeWriteHighWater = tokenStoreWriteHighWater

        var cachedUser = loadCachedUser()
        // The keychain token store (AfterFirstUnlock protection) becomes
        // readable exactly once per boot, at the first unlock, and never
        // regresses while this process lives; an unavailable report can only
        // under-state readability. Snapshot before token reads so a first
        // unlock that lands while the token probe is suspended cannot make a
        // nil locked read look like a definitive empty store. The same
        // snapshot holds the store's failed-read count, so a read that fails
        // with a keychain error is told apart from an empty store.
        let readBaseline = await tokenReadBaseline()
        let tokenStorageWasAvailable = readBaseline.storageWasAvailable
        guard generation == sessionGeneration else { return }
        // accessToken() may refresh over the network; a sign-out can land
        // while these reads are parked, so bound the probe and re-check the
        // generation after. A timeout preserves the cached identity instead of
        // leaving launch behind "Restoring session".
        let hasStoredTokens: Bool
        let storedAccessToken: String?
        do {
            let client = self.client
            (hasStoredTokens, storedAccessToken) = try await runPhase(.validateSession, timeout: timeouts.sessionRestore) {
                let accessToken = await client.accessToken()
                let hasRefreshToken = await client.refreshToken() != nil
                return (accessToken != nil || hasRefreshToken, accessToken)
            }
        } catch {
            guard generation == sessionGeneration else { return }
            authLog.error("Session token probe failed: \(error.localizedDescription, privacy: .private)")
            preserveCachedSessionAfterValidationFailure()
            return
        }
        guard generation == sessionGeneration else { return }

        #if DEBUG
        if launch.mockDataEnabled { return }

        if let fixtureUser {
            authLog.debug("Applying auth fixture user")
            saveCachedUser(fixtureUser)
            sessionCache.setHasTokens(true)
            currentUser = fixtureUser
            isAuthenticated = true
            publishAuthenticatedSessionIdentity()
            // Only launches that ask for fixture teams load membership, so
            // other fixture UI tests never wait on a live team lookup.
            if launch.environment["CMUX_UITEST_AUTH_FIXTURE_TEAMS"] != nil {
                await refreshTeams(generation: generation)
            }
            return
        }
        #endif

        if launch.environmentAutoLogin,
           let credentials = autoLoginCredentials,
           AuthLaunchOptions.shouldStartAutoLogin(
               hasCredentials: true,
               hasStoredTokens: hasStoredTokens
           ),
           credentials.email.isEmpty == false {
            authLog.info("Starting auto-login")
            await performAutoLogin(credentials, generation: generation, storeWriteHighWater: storeWriteHighWater)
            return
        }

        if hasStoredTokens {
            sessionCache.setHasTokens(true)
            if let cached = cachedUser, dropCachedUserNotNamedBy(accessToken: storedAccessToken, cached: cached) {
                cachedUser = nil
            }
            if currentUser == nil, let cachedUser {
                currentUser = cachedUser
            }
            await validateCachedSession(generation: generation, storeWriteHighWater: storeWriteHighWater)
            return
        }

        if !tokenStorageWasAvailable {
            authLog.info("Token storage unavailable during session restore; preserving cached session")
            preserveCachedSessionAfterValidationFailure()
            if retryOnStorageAvailable {
                let tokenStorageIsAvailable = await isTokenStorageAvailable()
                guard generation == sessionGeneration else { return }
                if tokenStorageIsAvailable {
                    // A protected-data notification can coalesce into this
                    // in-flight restore. Retry exactly once when storage came
                    // online mid-restore; tests may script oscillating
                    // availability, while real protected data unlocks at most
                    // once per process.
                    await checkExistingSessionBody(
                        retryOnStorageAvailable: false,
                        failedReadRetries: failedReadRetries
                    )
                }
            }
            return
        }

        // Both reads came back empty from readable storage. When a read
        // failed with a keychain error (refused, interaction not allowed)
        // the store did not say "not found", so a signed-in person is not
        // signed out on it: retry a few times with a short backoff, then keep
        // the cached session; the next auth use reads again
        // (``emptyTokenReadError(since:)`` keeps it retryable). Only a
        // definite "not found" clears. (manaflow-ai/cmuxterm-hq#8831: NIGHTLY
        // came up signed out after a keychain miss at launch.)
        let hasCachedSession = cachedUser != nil || sessionCache.hasTokens
        if hasCachedSession, await tokenReadFailed(since: readBaseline) {
            guard generation == sessionGeneration else { return }
            if failedReadRetries < Self.failedTokenReadRetryDelays.count {
                let delay = Self.failedTokenReadRetryDelays[failedReadRetries]
                authLog.error(
                    "Session token read failed with a storage error; retry \(failedReadRetries + 1, privacy: .public) of \(Self.failedTokenReadRetryDelays.count, privacy: .public)"
                )
                do {
                    try await clock.sleep(for: delay, tolerance: nil)
                } catch {
                    // Cancelled mid-backoff: settle on the cached session
                    // rather than leave the restore unfinished.
                    if generation == sessionGeneration {
                        preserveCachedSessionAfterValidationFailure()
                    }
                    return
                }
                guard generation == sessionGeneration else { return }
                await checkExistingSessionBody(
                    retryOnStorageAvailable: retryOnStorageAvailable,
                    failedReadRetries: failedReadRetries + 1
                )
                return
            }
            authLog.error(
                "Session token read kept failing with a storage error; keeping the cached session, the next auth use retries"
            )
            preserveCachedSessionAfterValidationFailure()
            return
        }

        if launch.includesDevAuth, let creds = debugCredentials {
            authLog.debug("Auto-login with persisted debug credentials")
            await performAutoLogin(creds, generation: generation, storeWriteHighWater: storeWriteHighWater)
            return
        }

        clearAuthState(
            reason: hasCachedSession
                ? "launch restore found no stored tokens in readable storage"
                : "launch restore found no session",
            // What the restore found: the token store (Keychain, then its file fallback) answered with no access
            // and no refresh token, and whether this app's defaults still named a user or said it held tokens.
            detail: "tokens=none cachedUser=\(cachedUser != nil) hasTokensFlag=\(sessionCache.hasTokens)",
            preservePendingCode: true
        )
    }

    /// Drops the cached user, and the published one primed from it, when the stored access token was issued
    /// to another account (its `sub` claim, read locally without trusting the signature: it only decides
    /// whether to discard the cache). The token store and the user cache are written apart, so another
    /// sign-in can leave B's tokens beside A's cached user; an install bound to A with B's token is refused as
    /// "the cmux API answered for another user". Validation then publishes the token's real user, and a
    /// validation that fails keeps no stale identity (``preserveCachedSessionAfterValidationFailure()``).
    /// The tokens stay: they are the session. True when it dropped.
    func dropCachedUserNotNamedBy(accessToken: String?, cached: CMUXAuthUser) -> Bool {
        guard let subject = AccessTokenClaims.subject(accessToken), subject != cached.id else { return false }
        authLog.error("Cached user does not match the stored access token's account; dropping the cached user")
        userCache.clear()
        if currentUser?.id == cached.id {
            currentUser = nil
            isAuthenticated = false
            publishAuthenticatedSessionIdentity()
        }
        return true
    }

    /// Backoff before each retry of a launch token read that failed with a
    /// storage error; after the last one the cached session is kept.
    static let failedTokenReadRetryDelays: [Duration] = [
        .milliseconds(100), .milliseconds(300), .milliseconds(900),
    ]

    private func completeSessionRevalidation() {
        // Retire recovery only after validation and its side effects finish.
        // Cancelling inside refreshTeams would cancel an owning recovery task
        // before its post-sign-in hook runs. An in-flight fetch is not success.
        if authenticatedTeamsSessionGeneration == sessionGeneration {
            cancelTeamScopeRecovery()
        }
        isRevalidatingSession = false
        let waiters = sessionRevalidationWaiters
        sessionRevalidationWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters { waiter.resume() }
    }

    /// Run the launch/dev auto-login, capturing the same staleness context as
    /// the validation flows (`generation` / `storeWriteHighWater` from the
    /// caller's entry) so its failure cleanup cannot wipe a session
    /// established after the auto-login began.
    func performAutoLogin(
        _ credentials: CMUXAuthAutoLoginCredentials,
        generation: UInt64,
        storeWriteHighWater: UInt64
    ) async {
        do {
            try await signInWithPassword(
                email: credentials.email,
                password: credentials.password,
                setLoading: false
            )
        } catch {
            // A cancellation means a competing session transition won:
            // sign-out cancelled this auto-login's exchange, or a newer
            // sign-in/clear bumped the epoch and the completion dropped
            // itself. The winner owns all session state; clearing here would
            // wipe the NEWER session, not the failed auto-login.
            if error is CancellationError || (error as? AuthError) == .cancelled {
                authLog.info("Auto-login superseded by a newer session transition; leaving state untouched")
                return
            }
            // The kind (type, domain, code) is public: a launch that never signed in from its credentials
            // file says which step refused it, while the message, which can name the account, stays private.
            let kind = error as NSError
            authLog.error("Auto-login failed (\(String(describing: type(of: error)), privacy: .public) \(kind.domain, privacy: .public) \(kind.code, privacy: .public)): \(error.localizedDescription, privacy: .private)")
            // No expected refresh token: auto-login only starts against an
            // empty token store, so there is no dead session's token to
            // compare against; the staleness guards inside cover the rest.
            await clearStaleSessionState(
                generation: generation,
                storeWriteHighWater: storeWriteHighWater,
                expectedRefreshToken: nil,
                reason: "auto-login failed"
            )
        }
    }

    func validateCachedSession(generation: UInt64, storeWriteHighWater: UInt64) async {
        // A token read that fails during validation (a keychain refusal) is never "no refresh token survives":
        // every clear below first checks that no read failed since here.
        let readBaseline = await tokenReadBaseline()
        do {
            let client = self.client
            let user = try await runPhase(.validateSession, timeout: timeouts.sessionRestore) {
                try await client.currentUser(throwOnMissing: true)
            }
            // A sign-out landed while the fetch was in flight: the user's
            // later intent wins. Drop the stale result instead of
            // republishing a session whose local tokens are already gone.
            guard generation == sessionGeneration else { return }
            if let user {
                await applySignedInUser(user, publication: .revalidation)
                return
            }
            // Stack answers a nil user for every `/users/me` failure, a dropped
            // or timed-out request included, so a nil user alone is not a dead
            // session. The live token store decides, as in the catch below: the
            // SDK deletes the refresh token only when Stack definitively rejects
            // it, so a surviving one means this was a transient failure and the
            // cached session stays. Clearing here signed users out on a network
            // blip during launch restore.
            let survivingRefreshToken = try await runPhase(.validateSession, timeout: timeouts.sessionRestore) {
                await client.refreshToken()
            }
            guard generation == sessionGeneration else { return }
            if survivingRefreshToken == nil, await tokenReadFailed(since: readBaseline) {
                authLog.error("Cached session validation could not read the stored tokens; preserving cached session")
                preserveCachedSessionAfterValidationFailure()
                return
            }
            if survivingRefreshToken != nil {
                authLog.error(
                    "Cached session validation returned no current user but a refresh token survives; preserving cached session"
                )
                preserveCachedSessionAfterValidationFailure()
                return
            }
            authLog.error(
                "Cached session validation returned no current user and no refresh token survives; routing to login"
            )
            await clearStaleSessionState(
                generation: generation,
                storeWriteHighWater: storeWriteHighWater,
                expectedRefreshToken: nil,
                reason: "validation returned no current user and no refresh token survives"
            )
        } catch {
            // Same staleness rule for the failure paths: a stale clear here
            // could wipe a session established after this flow began.
            guard generation == sessionGeneration else { return }
            if error is CancellationError || (error as? AuthError) == .cancelled {
                authLog.info("Cached session validation superseded by a newer session transition; leaving state untouched")
                return
            }
            // Drive the clear-vs-preserve decision from LIVE session validity, not
            // the error code alone. The SDK throws the same `UserNotSignedInError`
            // ("USER_NOT_SIGNED_IN") for two opposite situations: a genuine
            // definitive rejection (the refresh token was 400/401'd and the SDK
            // deleted it from the store) and a transient `/users/me` failure (the
            // SDK's getUser swallows network/server errors into the same "no user"
            // path). The error code cannot tell them apart, so the code-based
            // decision would preserve a session whose tokens are already
            // gone — exactly the stale "signed in" shell that then fails at connect
            // time with a confusing host-side message. The live token store is the
            // ground truth: if no refresh token survives, the session is genuinely
            // gone and the user must see the sign-in page.
            if (error as? AuthError) == .timedOut {
                authLog.error("Session validation timed out; preserving cached session")
                preserveCachedSessionAfterValidationFailure()
                return
            }
            let survivingRefreshToken: String?
            do {
                let client = self.client
                survivingRefreshToken = try await runPhase(.validateSession, timeout: timeouts.sessionRestore) {
                    await client.refreshToken()
                }
            } catch {
                authLog.error("Session refresh-token check failed: \(error.localizedDescription, privacy: .private)")
                preserveCachedSessionAfterValidationFailure()
                return
            }
            guard generation == sessionGeneration else { return }
            if survivingRefreshToken == nil, await tokenReadFailed(since: readBaseline) {
                authLog.error("Session validation could not read the stored tokens; preserving cached session")
                preserveCachedSessionAfterValidationFailure()
                return
            }
            if survivingRefreshToken == nil {
                authLog.error(
                    "Session validation failed and no refresh token survives; routing to login error=\(error.localizedDescription, privacy: .private)"
                )
                await clearStaleSessionState(
                    generation: generation,
                    storeWriteHighWater: storeWriteHighWater,
                    expectedRefreshToken: nil,
                    reason: "validation failed and no refresh token survives"
                )
                return
            }
            noteTeamScopeFailure(error)
            let action = AuthError(displaySafe: error)?.cachedSessionValidationFailureAction
                ?? .preserveCachedSession
            authLog.error(
                "Session validation failed action=\(action.rawValue, privacy: .public) error=\(error.localizedDescription, privacy: .private)"
            )
            switch action {
            case .clearSession:
                await clearStaleSessionState(
                    generation: generation,
                    storeWriteHighWater: storeWriteHighWater,
                    expectedRefreshToken: survivingRefreshToken,
                    reason: "validation failed with a session-clearing error"
                )
            case .preserveCachedSession:
                preserveCachedSessionAfterValidationFailure()
            }
        }
    }

    /// Clear the persisted token store and published auth state on behalf of
    /// a validation flow that captured `generation` and `storeWriteHighWater`
    /// at entry, re-checking staleness around the suspension points.
    ///
    /// When a newer sign-in exchange has written the store since the flow
    /// began, the store has a new in-flight owner and the failed validation
    /// of the OLD session must touch nothing at all: clearing the store
    /// would wipe the new owner's tokens, and clearing the published state
    /// would bump the epoch and spuriously cancel the in-flight sign-in
    /// while leaving its tokens orphaned for the next launch restore. The
    /// published-state clear also re-checks both markers after the awaited
    /// store clear, so a session transition landing inside that suspension
    /// is not unpublished by the stale failure.
    ///
    /// The store clear itself is a compare-and-clear against
    /// `expectedRefreshToken` (the dead session's refresh token, snapshotted
    /// by the caller right before this call), atomic at the token store: the
    /// high-water check above can only see writes that have already advanced
    /// the mark, so a fresh sign-in writing while this clear is suspended
    /// in flight would otherwise be wiped underneath its own publish. With
    /// the compare, a store that changed owners after the cleanup decision
    /// is left alone. `nil` means the dead session had no refresh token to
    /// compare against; the clear falls back to unconditional, where the
    /// only exposure is a refresh-less store racing a sign-in's write
    /// (anomalous: the SDK always persists a refresh token with a session).
    ///
    /// `reason` is logged at error level when the clear goes ahead, so every
    /// sign-out this triggers leaves a record of why.
    func clearStaleSessionState(
        generation: UInt64,
        storeWriteHighWater: UInt64,
        expectedRefreshToken: String?,
        reason: String = "unspecified"
    ) async {
        guard tokenStoreWriteHighWater == storeWriteHighWater else { return }
        authLog.error(
            "Clearing stale session state reason=\(reason, privacy: .public) compareAndClear=\(expectedRefreshToken != nil, privacy: .public)"
        )
        if let expectedRefreshToken {
            await client.clearLocalSession(ifRefreshTokenMatches: expectedRefreshToken)
        } else {
            await clearPersistedStackSession(cause: "stale_session")
        }
        guard generation == sessionGeneration,
              tokenStoreWriteHighWater == storeWriteHighWater else { return }
        clearAuthState(reason: reason, preservePendingCode: true)
    }
}
