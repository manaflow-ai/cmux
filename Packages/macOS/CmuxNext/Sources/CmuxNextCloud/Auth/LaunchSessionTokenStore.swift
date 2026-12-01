import CmuxAuthRuntime
import Foundation

/// The launch's token store with the explicit credentials file's session seeded into it before its first use
/// (``CloudAuth/LaunchLogin/Session``, Rust's `LaunchSession`): every read and write waits for the seed, so the
/// coordinator's restore finds it and validates it like any stored session. A session already stored is kept
/// unless the launch replaces it (`replacesStored`, the password's `CMUX_DEV_AUTH_REPLACE_SESSION` rule).
/// The seeded session is this launch's own: a sign-out revokes it. The tokens are never logged.
actor LaunchSessionTokenStore: StackAuthTokenStoreProtocol, KeepsSharedSessions {
    nonisolated let base: any StackAuthTokenStoreProtocol
    private let session: CloudAuth.LaunchLogin.Session
    private var seeding: Task<Void, Never>?
    private let log = AuthDebugLog()

    init(base: any StackAuthTokenStoreProtocol, session: CloudAuth.LaunchLogin.Session) {
        self.base = base
        self.session = session
    }

    /// Seeds the session once per process; every later call waits for it.
    private func settle() async {
        if seeding == nil {
            let base = base, session = session, log = log
            seeding = Task {
                if !session.replacesStored, let stored = await base.getStoredRefreshToken(), !stored.isEmpty {
                    log.log("launch.session: kept the stored session")
                    return
                }
                let access = session.accessToken.flatMap { $0.isEmpty ? nil : $0 }
                await base.setTokens(accessToken: access, refreshToken: session.refreshToken)
                log.log("launch.session: seeded hasAccess=\(access != nil) replaced=\(session.replacesStored)")
            }
        }
        await seeding?.value
    }

    func isShared(refreshToken: String) async -> Bool {
        guard refreshToken != session.refreshToken, let sharing = base as? any KeepsSharedSessions else { return false }
        return await sharing.isShared(refreshToken: refreshToken)
    }

    func tokenReadFailureCount() async -> UInt64 { await base.tokenReadFailureCount() }
    func captureAwaitIdle() async { await base.captureAwaitIdle() }

    func getStoredAccessToken() async -> String? {
        await settle()
        return await base.getStoredAccessToken()
    }

    func getStoredRefreshToken() async -> String? {
        await settle()
        return await base.getStoredRefreshToken()
    }

    func setTokens(accessToken: String?, refreshToken: String?) async {
        await settle()
        await base.setTokens(accessToken: accessToken, refreshToken: refreshToken)
    }

    func clearTokens() async {
        await settle()
        await base.clearTokens()
    }

    @discardableResult
    func clearTokensIfCurrent(accessToken: String?, refreshToken: String?) async -> Bool {
        await settle()
        return await base.clearTokensIfCurrent(accessToken: accessToken, refreshToken: refreshToken)
    }

    func compareAndSet(compareRefreshToken: String, newRefreshToken: String?, newAccessToken: String?) async {
        await settle()
        await base.compareAndSet(compareRefreshToken: compareRefreshToken, newRefreshToken: newRefreshToken,
                                 newAccessToken: newAccessToken)
    }
}
