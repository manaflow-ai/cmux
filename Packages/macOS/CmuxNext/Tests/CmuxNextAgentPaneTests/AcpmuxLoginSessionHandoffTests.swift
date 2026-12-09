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
    /// executable exists, so it is not a replaced bundle's daemon), in GUI login `gui` (none: an
    /// ssh login's daemon, or one from before `guiSession`).
    private static func status(agentHosts: Bool = true, store: String = "local",
                               gui: UInt32? = 100_024) -> AcpmuxStatus {
        var result: [String: Any] = ["build": "abc", "pid": NSNumber(value: getpid()), "agentHosts": agentHosts,
                                     "store": ["mode": store], "agentLaunch": "allow"]
        if let gui { result["guiSession"] = NSNumber(value: gui) }
        return AcpmuxStatus(result)
    }

    /// The app in login `app`.
    private static func sessions(app: UInt32?) -> Sessions {
        Sessions(app: { app })
    }

    @Test func theStatusReadsTheDaemonsGuiLogin() {
        #expect(Self.status(gui: 100_024).guiSession == 100_024)
        #expect(Self.status(gui: nil).guiSession == nil)
        #expect(AcpmuxStatus(["guiSession": NSNull()]).guiSession == nil, "null: an ssh login's daemon")
    }

    @Test func aDaemonInAnotherGuiLoginOutlivedItsLogin() {
        #expect(Self.sessions(app: 103_876).outlived(Self.status(gui: 100_024)))
    }

    @Test func theSameLoginOrAnUnreadOneIsNotOutlived() {
        #expect(!Self.sessions(app: 103_876).outlived(Self.status(gui: 103_876)))
        #expect(!Self.sessions(app: nil).outlived(Self.status(gui: 100_024)),
                "an app outside a graphic login (a test runner, a launch from ssh) never hands a daemon off")
        #expect(!Self.sessions(app: 103_876).outlived(Self.status(gui: nil)),
                "a daemon an ssh login started, or one from before guiSession, is kept")
    }

    @Test func aLookupHandsOffTheSameBuildsDaemonFromAnEndedLogin() {
        let handoff = AcpmuxVersionHandoff.handsOff(Self.status(), environment: Self.environment(), bundled: "abc",
                                                    sessions: Self.sessions(app: 103_876))
        #expect(handoff.handsOff)
        #expect(!handoff.replaced)
    }

    @Test func aLookupKeepsTheSameBuildsDaemonInThisLogin() {
        let handoff = AcpmuxVersionHandoff.handsOff(Self.status(gui: 103_876), environment: Self.environment(),
                                                    bundled: "abc", sessions: Self.sessions(app: 103_876))
        #expect(!handoff.handsOff)
    }

    /// The session trigger adds to the others: another build in this login still hands off.
    @Test func anotherBuildStillHandsOffInThisLogin() {
        let handoff = AcpmuxVersionHandoff.handsOff(Self.status(gui: 103_876), environment: Self.environment(),
                                                    bundled: "def", sessions: Self.sessions(app: 103_876))
        #expect(handoff.handsOff)
    }

    /// A daemon whose chats a restart would lose (a memory store without agent hosts) keeps running,
    /// whatever its session.
    @Test func aDaemonThatWouldLoseItsChatsIsKeptInAnEndedLogin() {
        let handoff = AcpmuxVersionHandoff.handsOff(Self.status(agentHosts: false, store: "memory"),
                                                    environment: Self.environment(), bundled: "abc",
                                                    sessions: Self.sessions(app: 103_876))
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

    // MARK: The live reader

    /// The app's session id from `SessionGetInfo` is the audit session id in its audit token: the
    /// id the daemon reports from the same call. Without a graphic login (a headless runner) the app
    /// reads none and hands no daemon off for its session.
    @Test func theAppsSessionIsItsAuditSession() throws {
        let own = try #require(AcpmuxDaemonStop.auditToken(pid: getpid())).val.6
        if let app = Sessions.appSession() {
            #expect(app == own)
            #expect(!Sessions.live.outlived(Self.status(gui: app)))
            #expect(Sessions.live.outlived(Self.status(gui: app &+ 1)))
        } else {
            #expect(!Sessions.live.outlived(Self.status(gui: own &+ 1)))
        }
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
                                              "store": ["mode": "local"], "agentLaunch": "allow",
                                              "guiSession": NSNumber(value: 100_024)])

    @Test func aDaemonFromAnEndedLoginIsAskedToStop() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let environment = Self.environment(home)
        let daemon = try FakeDaemon(socketPath: environment.socketPath)
        defer { daemon.stop() }
        let ended = AcpmuxVersionHandoff.LoginSessions(app: { 103_876 })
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
        let same = AcpmuxVersionHandoff.LoginSessions(app: { 100_024 })
        let stopped = await AcpmuxVersionHandoff.handOffIfStale(Self.status, environment: environment,
                                                                daemons: AcpmuxLocalDaemons(), sessions: same)
        #expect(!stopped)
        #expect(!daemon.calls.joined().contains("_acpmux/shutdown"), "\(daemon.calls)")
    }
}
