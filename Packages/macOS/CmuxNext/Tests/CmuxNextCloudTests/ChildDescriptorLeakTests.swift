@testable import CmuxNextCloud
import CmuxNextCompat
import CmuxNextDaemon
import Darwin
import Foundation
import Testing

/// 200 children through each runner leave none of their pipes open in the app (cmuxterm-hq#8747: NIGHTLY held about
/// 2,000 open pipes, 452 of them full, when its main thread waited 391 s in a pipe write). Each child here leaves a
/// grandchild holding its stdin, stdout and stderr, as ssh's ControlPersist master does under `remote connect`: an
/// owner that closes its read ends only at end of file keeps two pipes per child open for the grandchild's whole life.
///
/// Only the pipes of these children count. The grandchild still holds the far end of each, and the kernel names both
/// ends of a pipe the same in every process (``ends(of:in:)``), so other suites' pipes never matter and one pipe left
/// open is seen.
@Suite(.serialized) struct ChildDescriptorLeakTests {
    static let children = 200
    /// A child that exits once it has read a line. The grandchild it leaves holds its three pipes, and adds its own
    /// process id to the file named by the next argument.
    static let leavesAGrandchild = #"exec 3<&0; read a; sleep 120 <&3 & echo $! >> "$0"; echo ready"#

    @Test func childProcessClosesItsPipesAfterTheChildExitsEvenWhenAGrandchildHoldsThem() async throws {
        let left = try await Self.pipesLeftOpen { arguments in
            for _ in 0..<Self.children {
                let child = ChildProcess(executable: URL(fileURLWithPath: "/bin/sh"), arguments: arguments,
                                         environment: [:], input: Data("secret\n".utf8))
                try child.start()
                #expect(await child.waitForExit() == 0)
            }
        }
        #expect(left == 0, "ChildProcess left \(left) pipes open after \(Self.children) children")
    }

    @Test func childProcessHoldingInputClosesItsPipes() async throws {
        let left = try await Self.pipesLeftOpen { arguments in
            for _ in 0..<Self.children {
                let child = ChildProcess(executable: URL(fileURLWithPath: "/bin/sh"), arguments: arguments, environment: [:])
                try child.startHoldingInput()
                #expect(child.writeInput(line: "go"))
                #expect(await child.waitForExit() == 0)
            }
        }
        #expect(left == 0, "ChildProcess (held input) left \(left) pipes open after \(Self.children) children")
    }

    @Test func processRunnerLeavesNoPipeOpen() async throws {
        let left = try await Self.pipesLeftOpen { arguments in
            // Each run waits about a second for the grandchild that holds its output: one after another that is over
            // three minutes, so twenty run at a time.
            try await withThrowingTaskGroup(of: Int32.self) { group in
                for index in 0..<Self.children {
                    if index >= 20 { #expect(try await group.next() == 0) }
                    group.addTask {
                        try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sh"), arguments: arguments,
                                                    environment: [:], stdin: Data("token\n".utf8), timeout: .seconds(30),
                                                    clock: ContinuousClock()).status
                    }
                }
                for try await status in group { #expect(status == 0) }
            }
        }
        #expect(left == 0, "ProcessRunner left \(left) pipes open after \(Self.children) children")
    }

    /// The check itself: of one child's three pipes, one stays open here, and it is counted.
    @Test func onePipeLeftOpenIsSeen() async throws {
        let input = Pipe(), output = Pipe(), errors = Pipe()
        let left = try await Self.pipesLeftOpen(children: 1, wait: .milliseconds(500)) { arguments in
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/bin/sh")
            child.arguments = arguments
            child.standardInput = input
            child.standardOutput = output
            child.standardError = errors
            try await withCheckedThrowingContinuation { (exited: CheckedContinuation<Void, any Error>) in
                child.terminationHandler = { _ in exited.resume() }
                do {
                    try child.run()
                    try input.fileHandleForWriting.write(contentsOf: Data("go\n".utf8))
                } catch {
                    child.terminationHandler = nil
                    exited.resume(throwing: error)
                }
            }
            for end in [input.fileHandleForReading, input.fileHandleForWriting, output.fileHandleForReading,
                        output.fileHandleForWriting, errors.fileHandleForWriting] { try? end.close() }
        }
        #expect(left == 1)
        try errors.fileHandleForReading.close()
    }

    @Test func theCountSeesPipesAndTheBudgetNotesACrossing() throws {
        let before = try #require(OpenDescriptors.current())
        let pipes = (0..<10).map { _ in Pipe() }
        let during = try #require(OpenDescriptors.current())
        #expect(during.pipes - before.pipes >= 20)
        #expect(during.total - before.total >= 20)
        withExtendedLifetime(pipes) {}
        #expect(OpenDescriptors.noteBudget(OpenDescriptors(total: 10, pipes: OpenDescriptors.pipeBudget + 1)))
        #expect(!OpenDescriptors.noteBudget(OpenDescriptors(total: 10, pipes: 3)))
    }

    /// How many ends of the children's pipes this process still holds after `run`, which starts `children` children
    /// with the arguments it is given. Waits until none is left, for at most `wait`: the runners close a drain's grace
    /// (``ChildOutputEnds/drainGrace``) after the exit.
    static func pipesLeftOpen(children: Int = Self.children, wait: Duration = .seconds(10),
                              after run: ([String]) async throws -> Void) async throws -> Int {
        let list = FileManager.default.temporaryDirectory.appendingPathComponent("child-pipes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: list) }
        try await run(["-c", leavesAGrandchild, list.path])
        let grandchildren = try String(contentsOf: list, encoding: .utf8).split(separator: "\n").compactMap { pid_t($0) }
        defer { for pid in grandchildren { kill(pid, SIGKILL) } }
        let held = Set(grandchildren.flatMap { pid in (0...2).compactMap { ends(of: $0, in: pid)?.own } })
        // Fewer would mean a pipe nobody looks for.
        try #require(held.count == 3 * children, "\(grandchildren.count) grandchildren hold \(held.count) pipes")
        let deadline = ContinuousClock.now + wait
        while true {
            let left = try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").compactMap { Int32($0) }
                .count { descriptor in
                    guard let pipe = ends(of: descriptor, in: getpid()) else { return false }
                    return held.contains(pipe.own) || held.contains(pipe.other)
                }
            if left == 0 || ContinuousClock.now >= deadline { return left }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// The kernel's names for the end of a pipe behind `descriptor` and for its far end; nil for anything else.
    static func ends(of descriptor: Int32, in process: pid_t) -> (own: UInt64, other: UInt64)? {
        var info = pipe_fdinfo()
        let size = Int32(MemoryLayout<pipe_fdinfo>.size)
        guard proc_pidfdinfo(process, descriptor, PROC_PIDFDPIPEINFO, &info, size) == size else { return nil }
        return (info.pipeinfo.pipe_handle, info.pipeinfo.pipe_peerhandle)
    }
}
