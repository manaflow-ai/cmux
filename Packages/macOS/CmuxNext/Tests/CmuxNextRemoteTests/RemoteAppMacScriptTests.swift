import CmuxNextRemote
import Foundation
import Testing

/// The terminals, chats and agents of a Mac that runs the cmux app live in that app's own daemons.
/// The install and restart scripts another Mac sends there over ssh replace nothing it has, and stop
/// or restart nothing. They run here with a stand-in `ps` and `uname`.
@Suite(.serialized)
struct RemoteAppMacScriptTests {
    private nonisolated static let app = "/Applications/cmux.app/Contents/MacOS/cmux"
    private nonisolated static let appDaemon = "/Applications/cmux.app/Contents/Resources/bin/cmux-tui"

    /// What `ps` answers on the machine: its processes' executables and command lines, or a failure.
    nonisolated struct Processes: Sendable, CustomTestStringConvertible {
        var name: String
        var executables: [String] = []
        var commands: [String] = []
        var fails = false
        var testDescription: String { name }
    }

    nonisolated static let appRuns: [Processes] = [
        Processes(name: "the app", executables: ["/bin/zsh", app]),
        Processes(name: "a development build", executables: ["/tmp/x/cmux DEV tag.app/Contents/MacOS/cmux DEV tag"]),
        Processes(name: "the app's daemon with the app closed", executables: [appDaemon]),
        Processes(name: "the app's agent daemon", executables: ["/Applications/cmux NIGHTLY.app/Contents/Resources/bin/acpmux"]),
        Processes(name: "a daemon of the app's session from elsewhere", executables: ["/tmp/build/cmux-tui"],
                  commands: ["/tmp/build/cmux-tui --headless --session cmux-app-dev --socket /tmp/a.sock"]),
        Processes(name: "a process list that cannot be read", fails: true),
    ]

    private struct Machine {
        let root: URL
        let binary: URL
        let plan: RemoteInstallPlan
        let log: URL

        func run(_ script: String) throws -> (output: String, status: Int32) {
            let shell = Process()
            shell.executableURL = URL(fileURLWithPath: "/bin/sh")
            shell.arguments = ["-c", script]
            shell.environment = ["PATH": root.appendingPathComponent("tools").path + ":/usr/bin:/bin:/usr/sbin:/sbin", "HOME": root.path]
            let pipe = Pipe()
            shell.standardOutput = pipe
            shell.standardError = pipe
            try shell.run()
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            shell.waitUntilExit()
            return (output, shell.terminationStatus)
        }

        /// A stand-in for a tool there.
        func tool(_ name: String, _ text: String) throws {
            let file = root.appendingPathComponent("tools").appendingPathComponent(name)
            try text.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }

        /// The calls the installed cmux-tui got.
        var calls: String { (try? String(contentsOf: log, encoding: .utf8)) ?? "" }
        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    private static let oldBuild = "old"

    private func machine(_ processes: Processes, system: String = "Darwin", installed: Bool = true, stageOnly: Bool = false,
                         appStartsAtProbe: Bool = false) throws -> Machine {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("ram-\(UUID().uuidString.prefix(8))")
        for name in ["bin", "tools"] { try files.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true) }
        func tool(_ path: String, _ text: String) throws {
            let file = root.appendingPathComponent(path)
            try text.write(to: file, atomically: true, encoding: .utf8)
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        let log = root.appendingPathComponent("calls")
        if installed { try tool("bin/cmux-tui", "#!/bin/sh\n# \(Self.oldBuild)\necho \"$*\" >> '\(log.path)'\n") }
        try tool("tools/uname", "#!/bin/sh\necho \(system)\n")
        try tool("tools/ps", """
        #!/bin/sh
        case " $* " in
          *" -p "*) exec /bin/ps "$@" ;;
        esac
        \(processes.fails ? "exit 1" : "")
        case " $* " in
          *comm=*) cat <<'LIST'
        \((["/sbin/launchd"] + processes.executables).joined(separator: "\n"))
        LIST
          [ ! -e '\(root.path)/app-started' ] || echo '\(Self.app)'
          ;;
          *) cat <<'LIST'
        \((["/sbin/launchd"] + processes.commands).joined(separator: "\n"))
        LIST
          ;;
        esac
        """)
        let binary = root.appendingPathComponent("bin/cmux-tui")
        let newBuild = root.appendingPathComponent("new-build")
        try "#!/bin/sh\n\(appStartsAtProbe ? "touch '\(root.path)/app-started'" : ":")\necho '{\"app\":\"cmux-tui\"}'\n".write(to: newBuild, atomically: true, encoding: .utf8)
        let commit = String(repeating: "b", count: 40)
        let manifest = try CmuxTUIManifest.decode(Data(#"{"sourceCommit":"\#(commit)","binaries":{"cmux-tui-test":"\#(SHA256File.hex(of: newBuild))"}}"#.utf8))
        var plan = try RemoteInstallPlan(commit: commit, artifact: "cmux-tui-test", manifest: manifest, remoteBinary: binary.path)
        plan.stageOnly = stageOnly
        try files.moveItem(at: newBuild, to: URL(fileURLWithPath: plan.stagePath))
        return Machine(root: root, binary: binary, plan: plan, log: log)
    }

    private func isOld(_ machine: Machine) throws -> Bool {
        try String(contentsOf: machine.binary, encoding: .utf8).contains("# \(Self.oldBuild)")
    }

    @Test(arguments: appRuns, [false, true])
    func anInstallReplacesNothing(_ processes: Processes, stageOnly: Bool) throws {
        let machine = try machine(processes, stageOnly: stageOnly)
        defer { machine.remove() }
        let result = try machine.run(machine.plan.uploadScript)
        #expect(result.status != 0, "\(result.output)")
        #expect(try isOld(machine))
        #expect(!FileManager.default.fileExists(atPath: machine.binary.path + ".staged"))
        #expect(!FileManager.default.fileExists(atPath: machine.root.appendingPathComponent("bin/.cmux-tui-install.lock").path))
    }

    @Test(arguments: appRuns)
    func aRestartStopsNothing(_ processes: Processes) throws {
        let machine = try machine(processes)
        defer { machine.remove() }
        // The daemon the link reached: a process whose command line reads as the session's cmux-tui.
        let host = try SSHHost(destination: SSHDestination(parsing: "drill"), remoteBinary: machine.binary.path)
        let daemon = try Self.daemon(of: host)
        defer { if daemon.isRunning { daemon.terminate() } }
        let result = try machine.run(RemoteInstallPlan.restartScript(host: host, daemonPID: daemon.processIdentifier))
        #expect(result.status == 0, "\(result.output)")
        #expect(machine.calls.isEmpty, "the installed cmux-tui was asked: \(machine.calls)")
        #expect(Self.keepsRunning(daemon), "the daemon was signalled")
    }

    private static func daemon(of host: SSHHost) throws -> Process {
        let daemon = Process()
        daemon.executableURL = URL(fileURLWithPath: "/bin/bash")
        daemon.arguments = ["-c", "while :; do read -r -t 5 _ < <(:); done", "cmux-tui", "--headless", "--session", host.session]
        try daemon.run()
        return daemon
    }

    private static func keepsRunning(_ daemon: Process) -> Bool {
        let deadline = Date().addingTimeInterval(1)
        while daemon.isRunning, Date() < deadline { usleep(50_000) } // test harness poll, bounded
        return daemon.isRunning
    }

    /// The restart of the agent daemon before a new chat, or after an install.
    @Test(arguments: appRuns)
    func anAgentDaemonRestartWithNoClickStopsNothing(_ processes: Processes) throws {
        let machine = try machine(processes)
        defer { machine.remove() }
        let shutdown = RemoteAgentDaemonStatus.shutdownKeepingAgents(binary: machine.binary.path)
        #expect(try machine.run(RemoteAppMac.unlessAppRuns(shutdown)).status == 0)
        #expect(machine.calls.isEmpty, "the agent daemon was asked to stop: \(machine.calls)")
        // The person's own click on Restart asks no more.
        #expect(try machine.run(shutdown).status == 0)
        #expect(machine.calls.contains("acp daemon shutdown --keep-agents --restart"))
    }

    /// The app starts after the script's first look: `probe`, while the new build proves it runs; `swap`, between a
    /// stage-only install's staging and its swap; `restart`, while the restart script stops the sidecar.
    @Test(arguments: [false, true])
    func anAppThatStartsDuringAnInstallIsLeftAlone(_ stageOnly: Bool) throws {
        let machine = try machine(Processes(name: "none yet"), stageOnly: stageOnly, appStartsAtProbe: true)
        defer { machine.remove() }
        let result = try machine.run(machine.plan.uploadScript)
        #expect(result.status == 20, "\(result.output)")
        #expect(try isOld(machine))
        #expect(!FileManager.default.fileExists(atPath: machine.binary.path + ".staged"))
        #expect(!FileManager.default.fileExists(atPath: machine.plan.stagePath))
    }

    /// The same between the staging and the swap: the app's start is what the busy check's `lsof` runs into.
    @Test func anAppThatStartsBeforeTheSwapIsLeftAlone() throws {
        let machine = try machine(Processes(name: "none yet"), stageOnly: true)
        defer { machine.remove() }
        try machine.tool("lsof", "#!/bin/sh\ntouch '\(machine.root.path)/app-started'\nexit 1\n")
        let result = try machine.run(machine.plan.uploadScript)
        #expect(result.status == 20, "\(result.output)")
        #expect(try isOld(machine))
        #expect(!FileManager.default.fileExists(atPath: machine.binary.path + ".staged"))
    }

    @Test func anAppThatStartsDuringARestartKeepsItsDaemon() throws {
        let machine = try machine(Processes(name: "none yet"))
        defer { machine.remove() }
        try "#!/bin/sh\ntouch '\(machine.root.path)/app-started'\n".write(to: machine.binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: machine.binary.path)
        let host = try SSHHost(destination: SSHDestination(parsing: "drill"), remoteBinary: machine.binary.path)
        let daemon = try Self.daemon(of: host)
        defer { if daemon.isRunning { daemon.terminate() } }
        let result = try machine.run(RemoteInstallPlan.restartScript(host: host, daemonPID: daemon.processIdentifier))
        #expect(result.output.contains("cmux-restart-skipped"), "\(result.output)")
        #expect(Self.keepsRunning(daemon), "the daemon was signalled")
    }

    /// The first cmux-tui there replaces nothing.
    @Test func aMacWithTheAppAndNoCmuxTUIGetsOne() throws {
        let machine = try machine(Self.appRuns[0], installed: false)
        defer { machine.remove() }
        let result = try machine.run(machine.plan.uploadScript)
        #expect(result.status == 0, "\(result.output)")
        #expect(FileManager.default.fileExists(atPath: machine.binary.path))
    }

    /// Another process that only names the app or its session does not hold a machine back.
    @Test(arguments: [
        ("Darwin", Processes(name: "no app", executables: ["/opt/tools/.local/bin/cmux-tui"],
                             commands: ["/opt/tools/.local/bin/cmux-tui --headless --session main", "cmux-tui remote-link --stdio --session cmux-app",
                                        "vim /Applications/cmux.app/Contents/MacOS/cmux"])),
        ("Linux", Processes(name: "no process list", fails: true)),
        ("Linux", Processes(name: "a daemon of a session named as the app's", executables: ["/opt/tools/.local/bin/cmux-tui"],
                            commands: ["/opt/tools/.local/bin/cmux-tui --headless --session cmux-app", "cmux-tui --headless --session cmux-app-dev"])),
    ])
    func aMachineWithoutTheAppIsUpdated(_ system: String, _ processes: Processes) throws {
        let machine = try machine(processes, system: system)
        defer { machine.remove() }
        let result = try machine.run(machine.plan.uploadScript)
        #expect(result.status == 0, "\(result.output)")
        #expect(try !isOld(machine))
        let host = try SSHHost(destination: SSHDestination(parsing: "drill"), remoteBinary: machine.root.appendingPathComponent("absent").path)
        #expect(try machine.run(RemoteInstallPlan.restartScript(host: host, daemonPID: nil)).output.contains("cmux-restart-ok"))
    }
}

/// For a script test that is about a machine without the app, on a Mac that may run it: a directory
/// for the front of PATH whose `ps` lists no app (it answers for one process as the real one does).
enum RemoteNoAppTools {
    static func directory() throws -> String {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rna-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ps = directory.appendingPathComponent("ps")
        try "#!/bin/sh\ncase \" $* \" in *\" -U \"*) echo /sbin/launchd ;; *) exec /bin/ps \"$@\" ;; esac\n".write(to: ps, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ps.path)
        return directory.path
    }
}
