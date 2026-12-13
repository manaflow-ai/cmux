import Foundation
import Testing
import CmuxAuthRuntime
@testable import CmuxNextCloud

/// ``CloudAuth/launchSignIn(configuration:environment:)``: which launches sign in from the credentials they were given.
struct CloudAuthLaunchSignInTests {
    private let file = ["CMUX_AUTH_CREDENTIALS_FILE": "/Users/me/.secrets/cmuxterm-dev.env"]

    private func resolve(_ bundleID: String?, debug: Bool, backend: String? = nil) -> CloudConfiguration {
        var configuration = CloudConfiguration.resolve(bundleID: bundleID, bundled: [:], process: [:], isDebugBuild: debug)
        if let backend, var selection = configuration.runtimeSelection {
            selection.name = backend
            configuration = CloudConfiguration.from(selection: selection, bundleID: bundleID, bundled: [:], process: [:], isDebugBuild: debug)
        }
        return configuration
    }

    /// The launch rules are Rust's (cmux-cloud-config `auth::launch_sign_in`, with their cases); this checks the
    /// app gets their answer, and that a memory-only launch keeps its session out of the Keychain.
    @Test func signedNightlySignsInFromAnExplicitFileInMemoryOnly() {
        let nightly = resolve("com.cmuxterm.app.nightly", debug: false)
        #expect(nightly.isProductionAuth)
        #expect(CloudAuth.launchSignIn(configuration: nightly, environment: file).signIn
            == .init(devAuth: false, autoLogin: true, replacesSession: false, memoryOnly: true))
        #expect(CloudAuth.launchSignIn(configuration: nightly, environment: [:]).signIn == .noSignIn)
        #expect(CloudAuth.tokenStore(configuration: nightly, memoryOnly: true) is MemoryStackTokenStore)
        #expect(!(CloudAuth.tokenStore(configuration: nightly) is MemoryStackTokenStore))
    }

    /// A debug build reads the ambient account files; a signed build only the explicit one.
    @Test func theFilesReadFollowTheLaunch() {
        let staging = resolve("com.cmuxterm.app.debug.mytag", debug: true)
        let ambient = CloudAuth.launchSignIn(configuration: staging, environment: [:], home: "/h")
        #expect(ambient.signIn == .init(devAuth: true, autoLogin: true, replacesSession: false))
        #expect(ambient.paths == ["/h/.config/cmux-next/dev-account", "/h/.secrets/cmuxterm-dev.env", "/h/.secrets/cmux.env"])
        let dev = resolve("com.cmuxterm.app.debug.next", debug: false)
        #expect(CloudAuth.launchSignIn(configuration: dev, environment: file, home: "/h").paths == [file["CMUX_AUTH_CREDENTIALS_FILE"]])
        // A file that is not this user's 0600 regular file is never read for its account.
        let login = CloudAuth.launchLogin(.init(devAuth: false, autoLogin: true, replacesSession: false),
                                          paths: ["/dev/null"], environment: ["CMUX_AUTH_CREDENTIALS_FILE": "/dev/null"], home: "/h")
        #expect(login?.credentials == nil)
        #expect(login?.allowsEnvironmentAutoLogin == false)
    }

    /// A 0600 credentials file with a session and no password hands the launch that session (Rust's `LaunchSession`).
    @Test func anExplicitFileCanCarryASessionInsteadOfAPassword() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("launch-session-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("agent.env").path
        let text = "CMUX_DEV_AUTH_PROFILE=agent\nCMUX_UITEST_STACK_REFRESH_TOKEN=r1\nCMUX_UITEST_STACK_ACCESS_TOKEN=a1\n"
        #expect(FileManager.default.createFile(atPath: path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]))
        let login = CloudAuth.launchLogin(.init(devAuth: false, autoLogin: true, replacesSession: true),
                                          paths: [path], environment: ["CMUX_AUTH_CREDENTIALS_FILE": path], home: "/h")
        #expect(login?.credentials == nil)
        #expect(login?.session?.refreshToken == "r1")
        #expect(login?.session?.accessToken == "a1")
        #expect(login?.replaceSession == false)
        #expect(login?.allowsEnvironmentAutoLogin == false)
        // Readable by others: never read.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        let open = CloudAuth.launchLogin(.init(devAuth: false, autoLogin: true, replacesSession: true),
                                         paths: [path], environment: ["CMUX_AUTH_CREDENTIALS_FILE": path], home: "/h")
        #expect(open?.session == nil)
    }

    /// The launch's store adopts the session before any read when it holds none; a stored session is kept.
    @Test func theLaunchStoreAdoptsTheSessionOnlyWhenEmpty() async {
        let empty = MemoryStackTokenStore()
        let seeded = CloudAuth.launchSessionStore(empty, session: .init(accessToken: nil, refreshToken: "r1"))
        #expect(await seeded.getStoredRefreshToken() == "r1")
        #expect(await seeded.getStoredAccessToken() == nil)

        let stored = MemoryStackTokenStore()
        await stored.setTokens(accessToken: "a0", refreshToken: "r0")
        let kept = CloudAuth.launchSessionStore(stored, session: .init(accessToken: "a1", refreshToken: "r1"))
        #expect(await kept.getStoredRefreshToken() == "r0")

        let fresh = CloudAuth.launchSessionStore(MemoryStackTokenStore(), session: .init(accessToken: "a1", refreshToken: "r1"))
        #expect(await fresh.getStoredAccessToken() == "a1")
        #expect(CloudAuth.launchSessionStore(empty, session: nil) as? MemoryStackTokenStore === empty)
        #expect(CloudAuth.launchSessionStore(empty, session: .init(accessToken: "a1", refreshToken: "")) as? MemoryStackTokenStore === empty)
    }

    /// A launch file's session was minted elsewhere: a sign-out of it, in this launch or a later one, never
    /// revokes it on the server (I29: a copy's sign-out must leave the original signed in).
    @Test func theLaunchFileSessionIsACopyInEveryLaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("launch-copy-\(UUID().uuidString)")
        let first = CloudAuth.launchSessionStore(FileStackTokenStore(directory: directory),
                                                 session: .init(accessToken: nil, refreshToken: "r1"),
                                                 ledger: SharedSessionLedger(directory: directory))
        #expect(await first.getStoredRefreshToken() == "r1")
        let importing = try #require(first as? ImportingTokenStore)
        #expect(await importing.isShared(refreshToken: "r1"))
        // A later launch whose store already holds it imports nothing and still treats it as a copy.
        let later = try #require(CloudAuth.launchSessionStore(FileStackTokenStore(directory: directory),
                                                              session: .init(accessToken: nil, refreshToken: "r1"),
                                                              ledger: SharedSessionLedger(directory: directory)) as? ImportingTokenStore)
        #expect(await later.getStoredRefreshToken() == "r1")
        #expect(await later.isShared(refreshToken: "r1"))
        #expect(await !later.isShared(refreshToken: "minted-here"))
    }

    /// A copy's later launch has no launch file, so nothing wraps its store; its sign-out still reads the ledger
    /// and leaves the session it was copied from alive (I29: on a fleet Mac that sign-out revoked it).
    @Test func aLaterLaunchWithNoLaunchFileStillKeepsTheCopiedSession() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("launch-copy-\(UUID().uuidString)")
        let first = CloudAuth.launchSessionStore(FileStackTokenStore(directory: directory),
                                                 session: .init(accessToken: nil, refreshToken: "r1"),
                                                 ledger: SharedSessionLedger(directory: directory))
        #expect(await first.getStoredRefreshToken() == "r1")

        let later = CloudAuth.launchSessionStore(FileStackTokenStore(directory: directory), session: nil,
                                                 ledger: SharedSessionLedger(directory: directory))
        #expect(later is FileStackTokenStore)
        #expect(await later.getStoredRefreshToken() == "r1")
        let keeps = CloudAuth.keepsServerSession(later as? any KeepsSharedSessions,
                                                 ledger: SharedSessionLedger(directory: directory))
        #expect(await keeps("r1"))
        #expect(await !keeps("minted-here"))

        // An app that never adopted a session revokes its own on sign-out, as before.
        let own = CloudAuth.keepsServerSession(nil, ledger: SharedSessionLedger(directory: directory.appendingPathComponent("none")))
        #expect(await !own("r1"))
    }

    /// The memory-only caches keep what was set for the life of the process, and never touch the app's defaults.
    @Test func memoryOnlyCachesRoundTrip() {
        let store = MemoryAuthKeyValueStore()
        store.set(true, forKey: "flag")
        store.set(Data([1, 2]), forKey: "data")
        store.set("text", forKey: "text")
        #expect(store.bool(forKey: "flag"))
        #expect(store.data(forKey: "data") == Data([1, 2]))
        #expect(store.string(forKey: "text") == "text")
        #expect(store.string(forKey: "flag") == nil)
        store.removeObject(forKey: "text")
        #expect(store.string(forKey: "text") == nil)
        #expect(UserDefaults.standard.object(forKey: "flag") == nil)
    }
}
