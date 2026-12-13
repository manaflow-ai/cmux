import Foundation
public import StackAuth

/// A process-local write fence used by protected capture cleanup. The wrapped
/// Stack store remains the owner of persistence; once frozen, late callbacks
/// and refresh writes are rejected before they reach that owner.
public actor CaptureFencedTokenStore: StackAuthTokenStoreProtocol {
    public nonisolated let base: any StackAuthTokenStoreProtocol
    private var frozen = false
    private var freezing = false
    private var activeWriters = 0
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private var freezeWaiters: [CheckedContinuation<Void, Never>] = []
    private let admissionClosed: (@Sendable () -> Void)?
    /// The cross-process lock every process holding this session takes around a refresh exchange; nil for a
    /// store no other process reads (memory, a capture).
    private let refreshLock: SessionRefreshLock?

    /// - Parameters:
    ///   - base: The store that owns persistence.
    ///   - refreshLock: Shared with every other process that reads `base`'s backing (``SessionRefreshLock``).
    public init(base: any StackAuthTokenStoreProtocol, refreshLock: SessionRefreshLock? = nil) {
        self.base = base
        self.refreshLock = refreshLock
        admissionClosed = nil
    }

    /// An internal lifecycle observation seam: the callback fires only after
    /// new operations are refused and before the existing operations drain.
    init(base: any StackAuthTokenStoreProtocol, admissionClosed: @escaping @Sendable () -> Void) {
        self.base = base
        self.refreshLock = nil
        self.admissionClosed = admissionClosed
    }
    public func getStoredAccessToken() async -> String? {
        guard beginWrite() else { return nil }
        defer { endWrite() }
        return await base.getStoredAccessToken()
    }
    public func getStoredRefreshToken() async -> String? {
        guard beginWrite() else { return nil }
        defer { endWrite() }
        return await base.getStoredRefreshToken()
    }
    public func setTokens(accessToken: String?, refreshToken: String?) async {
        guard beginWrite() else { return }
        defer { endWrite() }
        await base.setTokens(accessToken: accessToken, refreshToken: refreshToken)
    }
    public func clearTokens() async {
        guard beginWrite() else { return }
        defer { endWrite() }
        await base.clearTokens()
    }
    public func compareAndSet(compareRefreshToken: String, newRefreshToken: String?, newAccessToken: String?) async {
        guard beginWrite() else { return }
        defer { endWrite() }
        await base.compareAndSet(compareRefreshToken: compareRefreshToken, newRefreshToken: newRefreshToken,
                                 newAccessToken: newAccessToken)
    }
    @discardableResult
    public func clearTokensIfCurrent(accessToken: String?, refreshToken: String?) async -> Bool {
        guard beginWrite() else { return false }
        defer { endWrite() }
        return await base.clearTokensIfCurrent(accessToken: accessToken, refreshToken: refreshToken)
    }
    /// The wrapped store's failed reads, so a keychain miss behind the fence
    /// is still a retry and never a sign-out.
    public func tokenReadFailureCount() async -> UInt64 {
        await base.tokenReadFailureCount()
    }
    public func reloadFromBacking() async {
        await base.reloadFromBacking()
    }
    public func freezeForCapture() async {
        if frozen { return }
        if freezing {
            await withCheckedContinuation { freezeWaiters.append($0) }
            return
        }
        freezing = true
        admissionClosed?()
        await waitForWriters()
        await base.captureAwaitIdle()
        frozen = true
        freezing = false
        let waiters = freezeWaiters
        freezeWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
    public func captureAwaitIdle() async {
        await waitForWriters()
        await base.captureAwaitIdle()
    }

    private func beginWrite() -> Bool {
        guard !frozen, !freezing else { return false }
        activeWriters += 1
        return true
    }

    private func endWrite() {
        activeWriters -= 1
        guard activeWriters == 0 else { return }
        let waiters = idleWaiters
        idleWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func waitForWriters() async {
        guard activeWriters > 0 else { return }
        await withCheckedContinuation { idleWaiters.append($0) }
    }
}

extension CaptureFencedTokenStore: CrossProcessRefreshingTokenStore {
    /// One process refreshes this session at a time (``SessionRefreshLock``); the store re-reads its backing
    /// first, so the exchange sees a token another process stored while this one waited.
    public func withCrossProcessRefreshLock(
        _ exchange: @escaping @Sendable () async -> CrossProcessRefreshOutcome
    ) async -> CrossProcessRefreshOutcome {
        guard let refreshLock else { return await exchange() }
        let base = base
        return await refreshLock.withLock {
            await base.reloadFromBacking()
            return await exchange()
        }
    }
}
