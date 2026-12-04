import Darwin
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// 2026-12-03: WindowServer crashed, the login ended and the person logged in again. The app came
/// back in the new login session, but the NIGHTLY daemon from before the crash kept running in the
/// ended one, and the app kept using it: every Claude chat failed "Not logged in" and Codex failed
/// "Failed to synchronize managed preferences", because that session no longer reaches the login
/// keychain or the user's preferences. A lookup now hands off a daemon from another login session,
/// as it hands off another build's.
@Suite struct AcpmuxLoginSessionHandoffTests {
    private typealias Sessions = AcpmuxVersionHandoff.LoginSessions

    /// A home and socket of its own per test, so no test's handoff mark reaches another.
    private static func environment() -> AcpmuxEnvironment {
        let home = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("als-\(UUID().uuidString.prefix(8))", isDirectory: true)
        return AcpmuxEnvironment(executable: URL(fileURLWithPath: "/usr/bin/false"), home: home,
                                 socketPath: home.appendingPathComponent("acpmux.sock").path,
                                 daemonArguments: [], childEnvironment: [:])
    }

    /// The bundled build, same launch policy, answering from this test process's pid (its
    /// executable exists, so it is not a replaced bundle's daemon).
    private static func status(agentHosts: Bool = true, store: String = "local") -> AcpmuxStatus {
        AcpmuxStatus(["build": "abc", "pid": NSNumber(value: getpid()), "agentHosts": agentHosts,
                      "store": ["mode": store], "agentLaunch": "allow"])
    }

    /// The app in login `app`, every process in login `daemon`.
    private static func sessions(app: UInt32?, daemon: UInt32?) -> Sessions {
        Sessions(app: { app }, process: { _ in daemon })
    }

    @Test func aDaemonInAnotherLoginSessionOutlivedItsLogin() {
        #expect(Self.sessions(app: 103_876, daemon: 100_024).outlived(pid: getpid()))
    }

    @Test func theSameSessionOrAnUnreadOneIsNotOutlived() {
        #expect(!Self.sessions(app: 103_876, daemon: 103_876).outlived(pid: getpid()))
        #expect(!Self.sessions(app: nil, daemon: 100_024).outlived(pid: getpid()),
                "an app outside a graphic login (a test runner, a launch from ssh) never hands a daemon off")
        #expect(!Self.sessions(app: 103_876, daemon: nil).outlived(pid: getpid()),
                "a daemon whose session cannot be read is kept")
    }

    @Test func aLookupHandsOffTheSameBuildsDaemonFromAnEndedLogin() {
        let handoff = AcpmuxVersionHandoff.handsOff(Self.status(), environment: Self.environment(), bundled: "abc",
                                                    sessions: Self.sessions(app: 103_876, daemon: 100_024))
        #expect(handoff.handsOff)
        #expect(!handoff.replaced)
    }

    @Test func aLookupKeepsTheSameBuildsDaemonInThisLogin() {
        let handoff = AcpmuxVersionHandoff.handsOff(Self.status(), environment: Self.environment(), bundled: "abc",
                                                    sessions: Self.sessions(app: 103_876, daemon: 103_876))
        #expect(!handoff.handsOff)
    }

    /// The session trigger adds to the others: another build in this login still hands off.
    @Test func anotherBuildStillHandsOffInThisLogin() {
        let handoff = AcpmuxVersionHandoff.handsOff(Self.status(), environment: Self.environment(), bundled: "def",
                                                    sessions: Self.sessions(app: 103_876, daemon: 103_876))
        #expect(handoff.handsOff)
    }

    /// A daemon whose chats a restart would lose (a memory store without agent hosts) keeps running,
    /// whatever its session.
    @Test func aDaemonThatWouldLoseItsChatsIsKeptInAnEndedLogin() {
        let handoff = AcpmuxVersionHandoff.handsOff(Self.status(agentHosts: false, store: "memory"),
                                                    environment: Self.environment(), bundled: "abc",
                                                    sessions: Self.sessions(app: 103_876, daemon: 100_024))
        #expect(!handoff.handsOff)
    }

    /// A daemon with agent hosts or chats on disk keeps its chats, so the session trigger applies.
    @Test func restartsNeedsChatsThatSurvive() {
        let hosted = Self.status(agentHosts: true, store: "memory")
        let onDisk = Self.status(agentHosts: false, store: "local")
        let neither = Self.status(agentHosts: false, store: "memory")
        for status in [hosted, onDisk] {
            #expect(AcpmuxVersionHandoff.restarts(status, bundled: "abc", replaced: false, policyDiffers: false,
                                                  outlivedLogin: true))
        }
        #expect(!AcpmuxVersionHandoff.restarts(neither, bundled: "abc", replaced: false, policyDiffers: false,
                                               outlivedLogin: true))
        #expect(!AcpmuxVersionHandoff.restarts(hosted, bundled: "abc", replaced: false, policyDiffers: false),
                "the default is no session trigger, as before")
    }

    // MARK: The live readers

    /// A process this test starts is in this process's session: a daemon the app starts itself is
    /// never taken for one from another login.
    @Test func aChildProcessSharesThisProcesssSession() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer { child.terminate(); child.waitUntilExit() }
        let own = try #require(Sessions.processSession(pid: getpid()))
        #expect(Sessions.processSession(pid: child.processIdentifier) == own)
        #expect(!Sessions.live.outlived(pid: child.processIdentifier))
    }

    /// The app's session id from `SessionGetInfo` is the audit session id in its audit token, the
    /// one read for the daemon. Without a graphic login (a headless runner) the app reads none.
    @Test func theAppsSessionIsItsAuditSession() throws {
        let own = try #require(Sessions.processSession(pid: getpid()))
        if let app = Sessions.appSession() {
            #expect(app == own)
        }
        #expect(!Sessions.live.outlived(pid: getpid()))
    }

    @Test func aProcessThatIsGoneHasNoSession() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try child.run()
        child.waitUntilExit()
        #expect(Sessions.processSession(pid: child.processIdentifier) == nil)
        #expect(!Sessions.live.outlived(pid: child.processIdentifier))
    }
}

/// The handoff itself: a daemon from an ended login is asked to stop the way an update stops one
/// (`_acpmux/shutdown`, agents kept), so the lookup starts the bundled daemon in this login.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct AcpmuxLoginSessionHandoffShutdownTests {
    private static func home() throws -> URL {
        let home = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("alsh-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    private static func environment(_ home: URL) -> AcpmuxEnvironment {
        AcpmuxEnvironment(executable: URL(fileURLWithPath: "/usr/bin/false"), home: home,
                          socketPath: home.appendingPathComponent("acpmux.sock").path,
                          daemonArguments: [], childEnvironment: [:])
    }

    /// Same build as far as the app can tell (the bundled build reads as unknown here), same
    /// launch policy: only the session differs.
    private static let status = AcpmuxStatus(["build": "abc", "pid": NSNumber(value: getpid()), "agentHosts": true,
                                              "store": ["mode": "local"], "agentLaunch": "allow"])

    @Test func aDaemonFromAnEndedLoginIsAskedToStop() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let environment = Self.environment(home)
        let daemon = try FakeDaemon(socketPath: environment.socketPath)
        defer { daemon.stop() }
        let ended = AcpmuxVersionHandoff.LoginSessions(app: { 103_876 }, process: { _ in 100_024 })
        _ = await AcpmuxVersionHandoff.handOffIfStale(Self.status, environment: environment,
                                                      daemons: AcpmuxLocalDaemons(), sessions: ended)
        #expect(daemon.calls.joined().contains("_acpmux/shutdown"), "\(daemon.calls)")
    }

    @Test func aDaemonInThisLoginIsNotAskedToStop() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let environment = Self.environment(home)
        let daemon = try FakeDaemon(socketPath: environment.socketPath)
        defer { daemon.stop() }
        let same = AcpmuxVersionHandoff.LoginSessions(app: { 103_876 }, process: { _ in 103_876 })
        let stopped = await AcpmuxVersionHandoff.handOffIfStale(Self.status, environment: environment,
                                                                daemons: AcpmuxLocalDaemons(), sessions: same)
        #expect(!stopped)
        #expect(!daemon.calls.joined().contains("_acpmux/shutdown"), "\(daemon.calls)")
    }
}
