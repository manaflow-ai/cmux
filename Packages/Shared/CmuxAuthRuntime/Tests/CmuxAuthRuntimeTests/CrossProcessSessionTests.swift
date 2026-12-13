#if canImport(Network)
import Foundation
import Testing
@testable import CmuxAuthRuntime

/// One session held by several processes of one app (an update's overlapping instance, a helper CLI), and by
/// copies of it in other apps, against the production Stack client and a real HTTP server.
///
/// Two stores over one folder, each with its own ``SessionRefreshLock`` over the same lock file, are two
/// processes: `flock` locks belong to an open file description, so two opens contend exactly as two
/// processes do (``SessionRefreshLockTests/anotherProcessHoldingTheLockIsWaitedFor()`` proves it with a
/// real second process).
@Suite(.serialized)
struct CrossProcessSessionTests {
    private static let tokenPath = "/api/v1/auth/oauth/token"
    private static let revokePath = "/api/v1/auth/sessions/current"

    private struct Process {
        let store: FileStackTokenStore
        let client: StackAuthClient
    }

    private static func process(_ directory: URL, server: LocalStackHTTPServer, locked: Bool = true,
                                wrap: ((FileStackTokenStore) -> any StackAuthTokenStoreProtocol)? = nil) -> Process {
        let store = FileStackTokenStore(directory: directory)
        let lock = locked ? SessionRefreshLock(url: directory.appendingPathComponent("refresh.lock")) : nil
        let fenced = CaptureFencedTokenStore(base: wrap?(store) ?? store, refreshLock: lock)
        let client = StackAuthClient(config: .test, tokenStore: .custom(fenced), baseURL: server.baseURL,
                                     noAutomaticPrefetch: true)
        return Process(store: store, client: client)
    }

    /// Two processes refreshing the same expiring session at the same moment make one exchange; the one that
    /// waited reads the token the other stored.
    @Test func twoProcessesRacingARefreshMakeOneExchange() async throws {
        let server = try LocalStackHTTPServer()
        try await server.start()
        defer { server.stop() }
        let minted = testAccessJWT(issuedSecondsAgo: 0, expiresInSeconds: 600)
        server.script("POST", Self.tokenPath, [.json(200, #"{"access_token":"\#(minted)"}"#)])
        let directory = try makeBoundaryTestDirectory()
        let expiring = testAccessJWT(issuedSecondsAgo: 590, expiresInSeconds: 10)
        await FileStackTokenStore(directory: directory).seed(accessToken: expiring, refreshToken: "refresh-1")
        let app = Self.process(directory, server: server)
        let helper = Self.process(directory, server: server)

        async let fromApp = app.client.resolvedAccessToken(forceRefresh: false)
        async let fromHelper = helper.client.resolvedAccessToken(forceRefresh: false)
        let tokens = try await [fromApp, fromHelper]

        #expect(tokens == [minted, minted])
        #expect(server.requestCount("POST", Self.tokenPath) == 1)
        #expect(await app.store.getStoredRefreshToken() == "refresh-1")
        #expect(await helper.store.getStoredAccessToken() == minted)
    }

    /// Forced refreshes (both hosts rejected the old token) race the same way: one exchange.
    @Test func twoProcessesForcingARefreshMakeOneExchange() async throws {
        let server = try LocalStackHTTPServer()
        try await server.start()
        defer { server.stop() }
        let minted = testAccessJWT(issuedSecondsAgo: 0, expiresInSeconds: 600)
        server.script("POST", Self.tokenPath, [.json(200, #"{"access_token":"\#(minted)"}"#)])
        let directory = try makeBoundaryTestDirectory()
        await FileStackTokenStore(directory: directory)
            .seed(accessToken: testAccessJWT(issuedSecondsAgo: 60, expiresInSeconds: 540), refreshToken: "refresh-1")
        let app = Self.process(directory, server: server)
        let helper = Self.process(directory, server: server)
        // A third holder keeps the lock until both have read the rejected token and wait for it.
        let gate = TestContinuationBlocker()
        let holder = Task {
            await SessionRefreshLock(url: directory.appendingPathComponent("refresh.lock")).withLock { await gate.wait() }
        }
        try await Task.sleep(for: .milliseconds(50))
        async let fromApp = app.client.resolvedAccessToken(forceRefresh: true)
        async let fromHelper = helper.client.resolvedAccessToken(forceRefresh: true)
        try await Task.sleep(for: .milliseconds(200))
        #expect(server.requestCount("POST", Self.tokenPath) == 0)
        await gate.release()
        await holder.value
        let tokens = try await [fromApp, fromHelper]

        #expect(tokens == [minted, minted])
        #expect(server.requestCount("POST", Self.tokenPath) == 1)
    }

    /// A process whose old session is rejected, while another process already stored a newer one, retries
    /// with the newer one and stays signed in; nothing clears the newer session.
    @Test(arguments: [true, false])
    func aRejectionRetriesWithTheNewestStoredSession(locked: Bool) async throws {
        let server = try LocalStackHTTPServer()
        try await server.start()
        defer { server.stop() }
        server.script("POST", Self.tokenPath, [.json(401, #"{"error":"invalid_grant"}"#)])
        let directory = try makeBoundaryTestDirectory()
        await FileStackTokenStore(directory: directory)
            .seed(accessToken: testAccessJWT(issuedSecondsAgo: 60, expiresInSeconds: 540), refreshToken: "refresh-old")
        // While this process's exchange of the old session is in flight, another process (a new instance
        // after an update) signs in and stores a new session: it lands before the rejection is applied.
        let newAccess = testAccessJWT(issuedSecondsAgo: 0, expiresInSeconds: 600)
        let stale = Self.process(directory, server: server, locked: locked) {
            RacingWriterStore(base: $0, directory: directory, access: newAccess, refresh: "refresh-new")
        }
        #expect(await stale.store.getStoredRefreshToken() == "refresh-old")

        let token = try await stale.client.resolvedAccessToken(forceRefresh: true)

        #expect(token == newAccess)
        #expect(await FileStackTokenStore(directory: directory).getStoredRefreshToken() == "refresh-new")
    }

    /// With no newer session anywhere, a definitive rejection still ends the session: the retry never keeps
    /// a dead one alive.
    @Test func aRejectionWithNoNewerSessionStillSignsOut() async throws {
        let server = try LocalStackHTTPServer()
        try await server.start()
        defer { server.stop() }
        server.script("POST", Self.tokenPath, [.json(401, #"{"error":"invalid_grant"}"#)])
        let directory = try makeBoundaryTestDirectory()
        await FileStackTokenStore(directory: directory)
            .seed(accessToken: testAccessJWT(issuedSecondsAgo: 60, expiresInSeconds: 540), refreshToken: "refresh-1")
        let app = Self.process(directory, server: server)

        let token = try await app.client.resolvedAccessToken(forceRefresh: true)

        #expect(token == nil)
        #expect(await FileStackTokenStore(directory: directory).getStoredRefreshToken() == nil)
        #expect(server.requestCount("POST", Self.tokenPath) == 1)
    }

    /// A copy of a session (adopted from another app or a launch credentials file) signed out in a LATER
    /// launch leaves the original's server session alive: no revoke reaches the server.
    @Test func aCopiedSessionSignOutLeavesTheOriginalSignedIn() async throws {
        let server = try LocalStackHTTPServer()
        try await server.start()
        defer { server.stop() }
        let originalAccess = testAccessJWT(issuedSecondsAgo: 0, expiresInSeconds: 600)
        let copyDirectory = try makeBoundaryTestDirectory()

        // Launch 1 of the copy: adopts the original's session.
        let firstLaunch = ImportingTokenStore(
            primary: FileStackTokenStore(directory: copyDirectory),
            sources: [{ ImportedTokenPair(accessToken: originalAccess, refreshToken: "original-refresh") }],
            ledger: SharedSessionLedger(directory: copyDirectory))
        #expect(await firstLaunch.getStoredRefreshToken() == "original-refresh")

        // Launch 2: the session is already in its own store, so nothing is imported this launch.
        let secondLaunch = ImportingTokenStore(
            primary: FileStackTokenStore(directory: copyDirectory), sources: [],
            ledger: SharedSessionLedger(directory: copyDirectory))
        #expect(await secondLaunch.getStoredRefreshToken() == "original-refresh")
        #expect(await secondLaunch.isShared(refreshToken: "original-refresh"))
        let client = StackAuthClient(config: .test, tokenStore: .custom(secondLaunch), baseURL: server.baseURL,
                                     noAutomaticPrefetch: true,
                                     keepsServerSession: { await secondLaunch.isShared(refreshToken: $0) })

        try await client.revokeSession(accessToken: originalAccess, refreshToken: "original-refresh")
        await secondLaunch.clearTokens()

        #expect(server.requestCount("DELETE", Self.revokePath) == 0)
        #expect(await secondLaunch.getStoredRefreshToken() == nil)
        // The ledger holds digests only, never the token.
        let ledgerText = try String(contentsOf: copyDirectory.appendingPathComponent("adopted-sessions"), encoding: .utf8)
        #expect(!ledgerText.contains("original-refresh"))
    }

    /// An app's own session (not adopted) is still revoked on sign-out.
    @Test func anOwnSessionSignOutRevokesIt() async throws {
        let server = try LocalStackHTTPServer()
        try await server.start()
        defer { server.stop() }
        server.script("DELETE", Self.revokePath, [.json(200, "{}")])
        let directory = try makeBoundaryTestDirectory()
        let store = ImportingTokenStore(primary: FileStackTokenStore(directory: directory), sources: [],
                                        ledger: SharedSessionLedger(directory: directory))
        await store.setTokens(accessToken: testAccessJWT(issuedSecondsAgo: 0, expiresInSeconds: 600),
                              refreshToken: "own-refresh")
        let client = StackAuthClient(config: .test, tokenStore: .custom(store), baseURL: server.baseURL,
                                     noAutomaticPrefetch: true,
                                     keepsServerSession: { await store.isShared(refreshToken: $0) })

        try await client.revokeSession(accessToken: await store.getStoredAccessToken(), refreshToken: "own-refresh")

        #expect(server.requestCount("DELETE", Self.revokePath) == 1)
    }

    /// The file store's definitive-rejection clear compares against the disk: a session another process
    /// wrote after this one read survives a stale clear.
    @Test func aStaleClearNeverDeletesAnotherProcesssSession() async throws {
        let directory = try makeBoundaryTestDirectory()
        let first = FileStackTokenStore(directory: directory)
        await first.seed(accessToken: "access-a", refreshToken: "refresh-a")
        #expect(await first.getStoredRefreshToken() == "refresh-a")
        let second = FileStackTokenStore(directory: directory)
        try await Task.sleep(for: .milliseconds(20))
        await second.seed(accessToken: "access-b", refreshToken: "refresh-b")

        await first.compareAndSet(compareRefreshToken: "refresh-a", newRefreshToken: nil, newAccessToken: nil)

        #expect(await FileStackTokenStore(directory: directory).getStoredRefreshToken() == "refresh-b")
        // And the first process reads the newer session without a restart.
        #expect(await first.getStoredRefreshToken() == "refresh-b")
    }
}

/// ``SessionRefreshLock`` against a real second process.
@Suite(.serialized)
struct SessionRefreshLockTests {
    /// A lock another process holds is waited for, and taken once it is let go.
    @Test func anotherProcessHoldingTheLockIsWaitedFor() async throws {
        let directory = try makeBoundaryTestDirectory()
        let url = directory.appendingPathComponent("refresh.lock")
        let holder = Foundation.Process()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        holder.arguments = ["-e", #"use Fcntl qw(:flock); open(F, ">>", $ARGV[0]) or die; flock(F, LOCK_EX) or die; print "locked\n"; $| = 1; select(undef, undef, undef, 1.0);"#, url.path]
        let output = Pipe()
        holder.standardOutput = output
        try holder.run()
        // Wait until the child holds the lock.
        _ = output.fileHandleForReading.availableData

        let lock = SessionRefreshLock(url: url, timeout: .seconds(10))
        let start = ContinuousClock.now
        await lock.withLock {}
        let waited = ContinuousClock.now - start

        holder.waitUntilExit()
        #expect(waited >= .milliseconds(700))
    }

    /// A holder that never lets go is waited for at most the timeout; the caller then runs unlocked.
    @Test func aHungHolderIsWaitedForAtMostTheTimeout() async throws {
        let directory = try makeBoundaryTestDirectory()
        let url = directory.appendingPathComponent("refresh.lock")
        let hung = SessionRefreshLock(url: url)
        let released = TestContinuationBlocker()
        let holding = Task { await hung.withLock { await released.wait() } }
        try await Task.sleep(for: .milliseconds(50))

        let start = ContinuousClock.now
        let ran = await SessionRefreshLock(url: url, timeout: .milliseconds(200)).withLock { true }
        #expect(ran)
        #expect(ContinuousClock.now - start < .seconds(5))
        await released.release()
        await holding.value
    }

    /// Callers in one process take turns.
    @Test func callersInOneProcessTakeTurns() async throws {
        let directory = try makeBoundaryTestDirectory()
        let lock = SessionRefreshLock(url: directory.appendingPathComponent("refresh.lock"))
        let counter = InsideCounter()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    await lock.withLock {
                        await counter.enter()
                        try? await Task.sleep(for: .milliseconds(5))
                        await counter.leave()
                    }
                }
            }
        }
        #expect(await counter.maxInside == 1)
    }
}

/// A store whose definitive-rejection clear is raced by another process: just before it is applied, a
/// second store over the same folder writes a new session.
private actor RacingWriterStore: StackAuthTokenStoreProtocol {
    let base: FileStackTokenStore
    let directory: URL
    let access: String
    let refresh: String

    init(base: FileStackTokenStore, directory: URL, access: String, refresh: String) {
        (self.base, self.directory, self.access, self.refresh) = (base, directory, access, refresh)
    }

    func getStoredAccessToken() async -> String? { await base.getStoredAccessToken() }
    func getStoredRefreshToken() async -> String? { await base.getStoredRefreshToken() }
    func setTokens(accessToken: String?, refreshToken: String?) async {
        await base.setTokens(accessToken: accessToken, refreshToken: refreshToken)
    }
    func clearTokens() async { await base.clearTokens() }
    func reloadFromBacking() async { await base.reloadFromBacking() }
    func compareAndSet(compareRefreshToken: String, newRefreshToken: String?, newAccessToken: String?) async {
        if newRefreshToken == nil, newAccessToken == nil {
            await FileStackTokenStore(directory: directory).seed(accessToken: access, refreshToken: refresh)
        }
        await base.compareAndSet(compareRefreshToken: compareRefreshToken, newRefreshToken: newRefreshToken,
                                 newAccessToken: newAccessToken)
    }
}

private actor InsideCounter {
    private(set) var maxInside = 0
    private var inside = 0
    func enter() { inside += 1; maxInside = max(maxInside, inside) }
    func leave() { inside -= 1 }
}
#endif
