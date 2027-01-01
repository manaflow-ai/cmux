import CmuxNextCompat
import Darwin
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// Customer report (cmux 2.0.0 build 117): cmux had Full Disk Access, yet after every relaunch or
/// update the agents of a chat in `~/Documents` failed "getcwd: Operation not permitted". macOS
/// charges a process's protected-folder reads to its responsible process, a pid inherited at spawn.
/// The acpmux daemon outlives the app; once the app that started it exits, the daemon (and every
/// agent it starts) reads as its own responsible process, which has no grant. The relaunched app
/// kept that daemon (same build), and an update's daemon was the old daemon's own child (its
/// executable swap). A lookup now hands such a daemon off and starts one this app is responsible for.
@Suite struct AcpmuxResponsibilityHandoffTests {
    private typealias Responsibility = AcpmuxVersionHandoff.Responsibility

    /// The app's pid in these tests, and the pid the daemon's status names.
    private static let app: Int32 = 46_327
    private static let daemon: Int32 = 46_559

    private static func environment() -> AcpmuxEnvironment {
        let home = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("arh-\(UUID().uuidString.prefix(8))", isDirectory: true)
        return AcpmuxEnvironment(executable: URL(fileURLWithPath: "/usr/bin/false"), home: home,
                                 socketPath: home.appendingPathComponent("acpmux.sock").path,
                                 daemonArguments: [], childEnvironment: [:])
    }

    /// The bundled build, same launch policy, from daemon `pid`, owned by app launch `owner` if any.
    private static func status(pid: Int32 = daemon, agentHosts: Bool = true, store: String = "local",
                               owner: [String: Any]? = nil) -> AcpmuxStatus {
        var result: [String: Any] = ["build": "abc", "pid": NSNumber(value: pid), "agentHosts": agentHosts,
                                     "store": ["mode": store], "agentLaunch": "allow"]
        if let owner { result["supervisor"] = ["ownerApp": owner] }
        return AcpmuxStatus(result)
    }

    /// An app launch that is its own responsible process, whose daemon reads as `daemonResponsible`.
    private static func responsibility(daemonResponsible: Int32?, appResponsible: Int32 = app,
                                       judges: Bool = true) -> Responsibility {
        Responsibility(responsibleFor: { pid in pid == app ? appResponsible : daemonResponsible },
                       app: { app }, judges: { judges })
    }

    @Test func aDaemonWhoseAppExitedReadsAsItsOwnAndIsMisattributed() {
        // The kernel's answer once the responsible app is gone: the daemon itself.
        #expect(Self.responsibility(daemonResponsible: Self.daemon).misattributed(Self.status()))
    }

    @Test func aDaemonThisAppStartedIsNot() {
        #expect(!Self.responsibility(daemonResponsible: Self.app).misattributed(Self.status()))
    }

    @Test func aShellsDaemonIsMisattributed() {
        // `acpmux daemon run` restarted from a terminal: charged to that terminal's shell.
        #expect(Self.responsibility(daemonResponsible: 67_756).misattributed(Self.status()))
    }

    @Test func unreadableOrUnjudgedIsKept() {
        #expect(!Self.responsibility(daemonResponsible: nil).misattributed(Self.status()),
                "a responsible pid that cannot be read hands nothing off")
        #expect(!Self.responsibility(daemonResponsible: Self.daemon, judges: false).misattributed(Self.status()),
                "a test runner, a shell's binary or a DEV build under cmux Files never judges")
        #expect(!Self.responsibility(daemonResponsible: Self.daemon, appResponsible: 1_234).misattributed(Self.status()),
                "an app that is not its own responsible process has no grant of its own to pass on")
        #expect(!Self.responsibility(daemonResponsible: Self.daemon).misattributed(AcpmuxStatus(["build": "abc"])),
                "a status without a pid")
        #expect(!Responsibility.off.misattributed(Self.status()))
    }

    @Test func aDaemonANewerRunningLaunchOwnsIsKept() throws {
        // The owner is a running process that started after this "app" (pid 1, launchd, started first).
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer { child.terminate(); child.waitUntilExit() }
        let owner: [String: Any] = ["pid": NSNumber(value: child.processIdentifier), "gone": false]
        let old = Responsibility(responsibleFor: { pid in pid == 1 ? 1 : Self.daemon }, app: { 1 }, judges: { true })
        #expect(!old.misattributed(Self.status(owner: owner)))
        let gone: [String: Any] = ["pid": NSNumber(value: child.processIdentifier), "gone": true]
        #expect(old.misattributed(Self.status(owner: gone)), "an owner launch that exited keeps nothing")
    }

    @Test func aLookupHandsOffTheSameBuildsMisattributedDaemon() {
        let handoff = AcpmuxVersionHandoff.handsOff(Self.status(pid: getpid()), environment: Self.environment(),
                                                    bundled: "abc",
                                                    responsibility: Self.misattributedLive())
        #expect(handoff.handsOff)
        #expect(!handoff.replaced)
    }

    @Test func aLookupKeepsTheSameBuildsDaemonThisAppStarted() {
        let handoff = AcpmuxVersionHandoff.handsOff(Self.status(pid: getpid()), environment: Self.environment(),
                                                    bundled: "abc", responsibility: Self.responsibility(daemonResponsible: Self.app))
        #expect(!handoff.handsOff)
    }

    /// A daemon whose chats a restart would lose (a memory store without agent hosts) keeps running.
    @Test func aDaemonThatWouldLoseItsChatsIsKept() {
        let handoff = AcpmuxVersionHandoff.handsOff(Self.status(pid: getpid(), agentHosts: false, store: "memory"),
                                                    environment: Self.environment(), bundled: "abc",
                                                    responsibility: Self.misattributedLive())
        #expect(!handoff.handsOff)
        #expect(AcpmuxVersionHandoff.restarts(Self.status(), bundled: "abc", replaced: false, policyDiffers: false,
                                              misattributed: true))
        #expect(!AcpmuxVersionHandoff.restarts(Self.status(), bundled: "abc", replaced: false, policyDiffers: false),
                "the default is no responsibility trigger, as before")
    }

    /// The status's pid is this test process (its executable exists: no replaced bundle), charged to
    /// another responsible process than the app.
    private static func misattributedLive() -> Responsibility {
        let me = getpid()
        return Responsibility(responsibleFor: { pid in pid == app ? app : (pid == me ? me : nil) },
                              app: { app }, judges: { true })
    }

    // MARK: The live reader

    /// What the fix rests on, read from the kernel: a child is charged to its starter's responsible
    /// process, and once that process exits the child reads as its own. A shell spawned with
    /// responsibility disclaimed stands for the app (its own responsible process); the `sleep` it
    /// backgrounds stands for the daemon, which outlives it.
    @Test func aChildOutlivingItsResponsibleProcessReadsAsItsOwn() throws {
        guard Responsibility.responsiblePid(getpid()) != nil else { return }
        // A direct child of this process: charged as this process is.
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer { child.terminate(); child.waitUntilExit() }
        #expect(Responsibility.responsiblePid(child.processIdentifier) == Responsibility.responsiblePid(getpid()))

        var pipe: [Int32] = [-1, -1]
        #expect(Darwin.pipe(&pipe) == 0)
        let shell = try DisclaimedSpawn(executable: "/bin/sh",
                                        arguments: ["-c", "/bin/sleep 30 </dev/null >/dev/null 2>&1 & echo $!"],
                                        environment: [:], descriptors: [0: .nullInput, 1: .copy(pipe[1])]).spawn()
        Darwin.close(pipe[1])
        let line = FileHandle(fileDescriptor: pipe[0], closeOnDealloc: true).readDataToEndOfFile()
        var status: Int32 = 0
        _ = waitpid(shell, &status, 0)
        let orphan = try #require(Int32(String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        defer { kill(orphan, SIGKILL) }
        #expect(Responsibility.responsiblePid(orphan) == orphan, "its responsible shell exited: it reads as its own")
        #expect(Responsibility.responsiblePid(orphan) != Responsibility.responsiblePid(getpid()))
        let app = getpid()
        let live = Responsibility(responsibleFor: Responsibility.responsiblePid, app: { app }, judges: { true })
        if Responsibility.responsiblePid(app) == app {
            #expect(live.misattributed(AcpmuxStatus(["pid": NSNumber(value: orphan)])))
            #expect(!live.misattributed(AcpmuxStatus(["pid": NSNumber(value: child.processIdentifier)])))
        }
    }
}

/// The handoff itself: a misattributed daemon is asked to stop the way an update stops one
/// (`_acpmux/shutdown`, agents kept), so the lookup starts one this app is responsible for.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct AcpmuxResponsibilityHandoffShutdownTests {
    private static func home() throws -> URL {
        let home = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("arhs-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    private static func environment(_ home: URL) -> AcpmuxEnvironment {
        AcpmuxEnvironment(executable: URL(fileURLWithPath: "/usr/bin/false"), home: home,
                          socketPath: home.appendingPathComponent("acpmux.sock").path,
                          daemonArguments: [], childEnvironment: [:])
    }

    private static let status = AcpmuxStatus(["build": "abc", "pid": NSNumber(value: getpid()), "agentHosts": true,
                                              "store": ["mode": "local"], "agentLaunch": "allow"])

    private static func responsibility(daemonIsApps: Bool) -> AcpmuxVersionHandoff.Responsibility {
        let me = getpid()
        let app: Int32 = 46_327
        return .init(responsibleFor: { pid in pid == app ? app : (pid == me ? (daemonIsApps ? app : me) : nil) },
                     app: { app }, judges: { true })
    }

    @Test func aMisattributedDaemonIsAskedToStopKeepingItsAgents() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let environment = Self.environment(home)
        let daemon = try FakeDaemon(socketPath: environment.socketPath)
        defer { daemon.stop() }
        _ = await AcpmuxVersionHandoff.handOffIfStale(Self.status, environment: environment, daemons: AcpmuxLocalDaemons(),
                                                      sessions: .init(app: { nil }),
                                                      responsibility: Self.responsibility(daemonIsApps: false))
        #expect(daemon.calls.joined().contains("_acpmux/shutdown"), "\(daemon.calls)")
    }

    @Test func aDaemonThisAppStartedIsNotAskedToStop() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let environment = Self.environment(home)
        let daemon = try FakeDaemon(socketPath: environment.socketPath)
        defer { daemon.stop() }
        let stopped = await AcpmuxVersionHandoff.handOffIfStale(Self.status, environment: environment,
                                                                daemons: AcpmuxLocalDaemons(), sessions: .init(app: { nil }),
                                                                responsibility: Self.responsibility(daemonIsApps: true))
        #expect(!stopped)
        #expect(!daemon.calls.joined().contains("_acpmux/shutdown"), "\(daemon.calls)")
    }
}
