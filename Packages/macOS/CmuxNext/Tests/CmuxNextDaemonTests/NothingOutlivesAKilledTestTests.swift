import CmuxNextTestSupport
import Darwin
import Foundation
import Testing
@testable import CmuxNextDaemon

/// A test process killed halfway (SIGKILL: a cancelled job, a time limit, a crash) leaves nothing of its daemon after
/// 5 s: not the owner, not the terminal holder, not the shell. Each child here is a real test process that starts an
/// owner the way every suite does, without asking for anything.
@Suite(.enabled(if: RealBinary.isBranchBuild, "needs the same-tree cmux-tui (scripts/cmux-next/pin-cmux-tui.sh fetch)"),
       .timeLimit(.minutes(2)), .liveDaemon)
struct NothingOutlivesAKilledTestTests {
    @Test func aKilledTestLeavesNoDaemonHolderOrShell() async throws {
        await #expect(processExitsWith: .signal(SIGKILL)) {
            try await KilledTest.startADaemonAndDie("running", stopped: false)
        }
        try await KilledTest.expectNothingLeft("running")
    }

    /// The daemon is stopped (SIGSTOP) when its test dies, so it cannot see that by itself.
    @Test func aTestKilledWhileItsDaemonIsStoppedLeavesNothingEither() async throws {
        await #expect(processExitsWith: .signal(SIGKILL)) {
            try await KilledTest.startADaemonAndDie("stopped", stopped: true)
        }
        try await KilledTest.expectNothingLeft("stopped")
    }
}

/// The other side: without a test owner, as the shipped app starts it, an owner outlives the process that started it.
@Suite(.enabled(if: RealBinary.isBranchBuild, "needs the same-tree cmux-tui (scripts/cmux-next/pin-cmux-tui.sh fetch)"),
       .timeLimit(.minutes(2)), .liveDaemon)
struct AnAppsDaemonOutlivesItTests {
    @Test func anOwnerWithNoTestOwnerGoesOn() async throws {
        await #expect(processExitsWith: .signal(SIGKILL)) {
            try await KilledTest.startADaemonAndDie("app", stopped: false, outlives: true)
        }
        try await KilledTest.expectTheOwnerGoesOn("app")
    }
}

/// What the exit-test children run. An exit test captures nothing, so the child finds its folder by its parent's pid.
private enum KilledTest {
    static func root(_ name: String, parent: pid_t) -> URL { URL(fileURLWithPath: "/tmp/cnd-kt-\(parent)-\(name)") }

    /// Starts an owner with one terminal, writes the pids of the owner, its children and theirs, and dies.
    static func startADaemonAndDie(_ name: String, stopped: Bool, outlives: Bool = false) async throws {
        let binary = try #require(RealBinary.url)
        let root = Self.root(name, parent: getppid())
        let environment = LoginEnvironment.shared.daemonEnvironment(login: nil, base: ProcessInfo.processInfo.environment,
                                                                    overrides: [:])
        var configuration = DaemonLauncher.Configuration(binary: binary, session: "cnd-kt-\(getppid())-\(name)",
                                                         stateDirectory: root.appendingPathComponent("state"))
        configuration.outlivesTestProcess = outlives
        let launcher = DaemonLauncher(configuration: configuration, environment: { environment })
        _ = try await launcher.ensure()
        let connection = DaemonConnection(configuration: BranchDaemonHarness.configuration(),
                                          endpointProvider: launcher.endpointProvider)
        let owner = try await connection.start().pid
        let workspace = try await connection.createWorkspace(name: "killed")
        _ = try await connection.createTerminal(in: workspace.key, cwd: root.path, size: CellSize(cols: 80, rows: 24))
        let direct = Self.children(of: [owner])
        let pids = [owner] + direct.union(Self.children(of: direct)).subtracting([owner])
        try pids.map(String.init).joined(separator: " ")
            .write(to: root.appendingPathComponent("pids"), atomically: true, encoding: .utf8)
        if stopped { try #require(stopUntilResumed(owner) == 0) }
        kill(getpid(), SIGKILL)
    }

    static func expectNothingLeft(_ name: String) async throws {
        let root = Self.root(name, parent: getpid())
        defer { try? FileManager.default.removeItem(at: root) }
        let pids = try Set(started(in: root))
        #expect(pids.count >= 3, "the child had no owner, holder and shell to leave: \(pids)")
        let left = await TerminalHosts.awaitExit(pids, hangGuard: .seconds(5))
        #expect(left.isEmpty, "still running 5 s after their test was killed: \(left) of \(pids)")
        for pid in left { kill(pid, SIGKILL) }
    }

    static func expectTheOwnerGoesOn(_ name: String) async throws {
        let root = Self.root(name, parent: getpid())
        defer { try? FileManager.default.removeItem(at: root) }
        let pids = try started(in: root)
        let owner = try #require(pids.first)
        let left = await TerminalHosts.awaitExit([owner], hangGuard: .seconds(5))
        #expect(left == [owner], "an owner with no test owner ended with the process that started it")
        for pid in await TerminalHosts.awaitExit(Set(pids), hangGuard: .zero) { kill(pid, SIGKILL) }
    }

    /// What the child wrote, the owner first.
    private static func started(in root: URL) throws -> [Int32] {
        try String(contentsOf: root.appendingPathComponent("pids"), encoding: .utf8)
            .split(separator: " ").compactMap { Int32($0) }
    }

    private static func children(of parents: Set<Int32>) -> Set<Int32> {
        guard !parents.isEmpty else { return [] }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-P", parents.map(String.init).joined(separator: ",")]
        let pipe = Pipe()
        process.standardOutput = pipe
        guard (try? process.run()) != nil else { return [] }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Set(String(decoding: output, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { Int32($0) })
    }
}
