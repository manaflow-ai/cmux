#if canImport(Darwin)
public import Foundation
import Darwin
import Dispatch

/// Runs a child process off the main actor (`@concurrent`: a main-actor caller's
/// launch, stdin and waits never run on the main thread) with a deadline on an injected
/// clock. Output goes through pipes drained on their own threads (``PipeOutput``): a chatty child cannot fill a
/// pipe and deadlock, a grandchild that keeps the descriptor (an agent started from a shell rc file) cannot hold
/// the wait open past ``PipeOutput/exitGrace`` after the child's exit, and no temp file (a new path fseventsd
/// records) is made per child.
///
/// `progressIdle`: the child also fails when both its stdout and its stderr stay silent that
/// long. A child that reports progress on either stream (`server ensure --restore-progress`
/// on stdout, the cloud move CLI on stderr) is bounded by its own progress, not by a fixed
/// timeout shorter than the work. `timeout` stays the hard cap when supplied; nil selects an
/// idle-only deadline when `progressIdle` is set. With neither, wait for the child's exit or
/// caller cancellation, including while a live child is starved of CPU.
public struct ChildProcessRunner {
    public init() {}
    @concurrent public static func run(
        executable: URL,
        arguments: [String],
        environment: [String: String]?,
        stdin: Data? = nil,
        timeout: Duration?,
        progressIdle: Duration? = nil,
        // Opt-in diagnostic/reply retention, independent of the child's upload/file size. Both
        // streams are bounded; nil preserves the complete-output contract for existing callers.
        outputTailBytes: Int? = nil,
        // Each stderr line as the child writes it (a CLI's progress lines), on a queue of its own;
        // the last one once the child exits. Nil reads stderr only after exit, as before.
        stderrLine: (@Sendable (String) -> Void)? = nil,
        // Each stdout write while `progressIdle` watches it (a restore progress event), on the watch's queue.
        // Stderr writes still hold the idle bound but are not reported here: a refused replace's JSON
        // error on stderr read as the new owner's restore (ReplaceHealthTests, after #55157).
        progressed: (@Sendable () -> Void)? = nil,
        // Each stdout line the same way (`server ensure --restore-progress`'s progress lines). The
        // reply is still in the result's `stdout`; the progress count above is unchanged.
        stdoutLine: (@Sendable (String) -> Void)? = nil,
        clock: any Clock<Duration>
    ) async throws -> ProcessResult {
        if let outputTailBytes, outputTailBytes <= 0 { throw ProcessRunnerError.launchFailed("output tail must be positive") }
        // A caller cancelled before the child starts gets no child (its `onCancel` runs at once,
        // before anything launched).
        try Task.checkCancellation()
        // Each stdout or stderr read is a progress event for `progressIdle`.
        let progress: ProgressCount? = progressIdle == nil ? nil : ProgressCount(onWrite: progressed)
        let noteStdout: (@Sendable () -> Void)? = progress.map { counter in { @Sendable in counter.note(reported: true) } }
        let noteStderr: (@Sendable () -> Void)? = progress.map { counter in { @Sendable in counter.note(reported: false) } }
        let stdoutPipe = try PipeOutput(tailBytes: outputTailBytes, label: "cmux.process.stdout", onLine: stdoutLine,
                                        onWrite: noteStdout)
        let stderrPipe = try PipeOutput(tailBytes: outputTailBytes, label: "cmux.process.stderr", onLine: stderrLine,
                                        onWrite: noteStderr)
        let readCount: (@Sendable () -> Int)? = progress.map { counter in { @Sendable in counter.count } }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let environment { process.environment = environment }
        // `stdin` (the install key) goes through a pipe, never argv or env. It is
        // fed after launch on the feed's own queue (``PipeFeed``), never written here:
        // even a few bytes can wait in `write` (the kernel's pipe memory used up), and
        // this ran on the main thread for 391 s (NIGHTLY, 2026-11-09).
        let input = stdin.map { _ in Pipe() }
        if let input {
            // Close-on-exec on both ends: no other child this app starts
            // inherits a readable copy (Process dup2s the read end into the
            // child's stdin, which clears the flag there only).
            _ = fcntl(input.fileHandleForReading.fileDescriptor, F_SETFD, FD_CLOEXEC)
            _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
            process.standardInput = input
        } else {
            process.standardInput = FileHandle.nullDevice
        }
        let feed = input.map { PipeFeed($0.fileHandleForWriting) }
        // No child (a cancel first, a failed launch): the queued close still ends the write end.
        defer { feed?.close() }
        defer { try? input?.fileHandleForReading.close() }
        process.standardOutput = stdoutPipe.writer
        process.standardError = stderrPipe.writer
        // No child (a cancel first, a failed launch): nothing drains, so the pipes close here.
        var started = false
        defer { if !started { stdoutPipe.abandon(); stderrPipe.abandon() } }

        let box = ProcessBox(process)
        // A cancelled caller kills the child, so the waiter below ends now
        // instead of at the child's own exit or the deadline.
        let status: Int32 = try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Int32?.self) { group in
                group.addTask {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Int32?, Never>) in
                        box.setTerminationHandler { process in
                            stdoutPipe.exited()
                            stderrPipe.exited()
                            continuation.resume(returning: process.terminationStatus)
                        }
                        do {
                            // Launch and cancel exclude each other: a cancel that lands first means no child.
                            guard try box.launch() else {
                                box.setTerminationHandler(nil)
                                continuation.resume(returning: nil)
                                return
                            }
                            stdoutPipe.launched()
                            stderrPipe.launched()
                            if let feed, let stdin {
                                // The child holds its own read end now: drop ours, so a child that
                                // ends without reading fails the feed's write (EPIPE) instead of
                                // leaving it waiting. Then the bytes, then end of file.
                                try? input?.fileHandleForReading.close()
                                feed.write(stdin)
                                feed.close()
                            }
                            if Task.isCancelled { box.kill() }
                        } catch {
                            box.setTerminationHandler(nil)
                            continuation.resume(returning: nil)
                        }
                    }
                }
                if timeout != nil || progressIdle != nil {
                    group.addTask {
                        try await waitForDeadline(timeout: timeout, progressIdle: progressIdle, clock: clock,
                                                  progress: readCount)
                        return Int32.min
                    }
                }
                defer { group.cancelAll() }
                guard let first = try await group.next() else { return Int32.min }
                guard let status = first else {
                    try Task.checkCancellation()
                    throw ProcessRunnerError.launchFailed("could not start \(executable.path)")
                }
                if status == Int32.min {
                    // Interactive shells ignore SIGTERM, so kill outright; the
                    // waiter task resumes once the child is reaped.
                    box.kill()
                    throw ProcessRunnerError.timedOut("\(executable.lastPathComponent) \(arguments.joined(separator: " "))")
                }
                return status
            }
        } onCancel: {
            box.cancel()
        }
        started = true
        return ProcessResult(status: status, stdout: await stdoutPipe.contents(), stderr: await stderrPipe.contents())
    }

    /// The production watchdog, shared with deterministic clock/progress regressions. Returning
    /// means the caller must stop/reap its child; cancellation removes the pending clock sleep.
    package static func waitForDeadline(timeout: Duration?, progressIdle: Duration?, clock: any Clock<Duration>,
                                progress: (@Sendable () -> Int)?) async throws {
        guard let progressIdle, let progress else {
            guard let timeout else { throw ProcessRunnerError.launchFailed("process requires an elapsed or idle deadline") }
            // wakeup-allow: one-shot deadline, cancelled when the child exits or its caller cancels.
            try await clock.sleep(for: timeout)
            return
        }
        var seen = progress()
        var waited = Duration.zero
        while timeout.map({ waited < $0 }) ?? true {
            let window = timeout.map { min(progressIdle, $0 - waited) } ?? progressIdle
            // wakeup-allow: one idle window, stopped on child exit/cancel; progress permits the next window.
            try await clock.sleep(for: window)
            waited += window
            let now = progress()
            if now == seen { return }
            seen = now
        }
    }

}

/// `Process` is not Sendable; all accesses are synchronized through `Mutex`.
package final class ProcessBox: Sendable {
    private struct State {
        let process: Process
        var cancelled = false
    }

    private let state: Mutex<State>
    /// Sends a signal (tests record it instead).
    private let signal: @Sendable (pid_t, Int32) -> Void

    package init(_ process: sending Process, signal: @escaping @Sendable (pid_t, Int32) -> Void = { _ = Darwin.kill($0, $1) }) {
        self.state = Mutex(State(process: process))
        self.signal = signal
    }

    func setTerminationHandler(_ handler: (@Sendable (Process) -> Void)?) {
        state.withLock { $0.process.terminationHandler = handler }
    }

    /// Starts the child unless `cancel()` already ran; false when it did (the child never starts).
    package func launch() throws -> Bool {
        try state.withLock { state in
            if state.cancelled { return false }
            OpenDescriptors.noteBudgetSoon(launching: state.process)  // every child launch: a leak shows in the log as it passes the bound
            try state.process.run()
            return true
        }
    }

    /// A cancelled caller: no child starts after this, and one that already started is killed.
    package func cancel() {
        let pid: pid_t? = state.withLock { state in
            state.cancelled = true
            return Self.runningPID(of: state.process)
        }
        if let pid { signal(pid, SIGKILL) }
    }

    /// SIGKILL to this child only, and only while it runs: never before launch
    /// (`processIdentifier` of a process that has not launched raises, and a pid of 0
    /// would be our own process group) and never after exit (the pid may belong to
    /// another process by then).
    package func kill() {
        let pid: pid_t? = state.withLock { Self.runningPID(of: $0.process) }
        if let pid { signal(pid, SIGKILL) }
    }

    package var isRunning: Bool { state.withLock { $0.process.isRunning } }
    package var processIdentifier: pid_t { state.withLock { $0.process.processIdentifier } }

    private static func runningPID(of process: Process) -> pid_t? {
        guard process.isRunning else { return nil }
        let pid = process.processIdentifier
        return pid > 0 ? pid : nil
    }
}

/// Counts reads of a child's stdout and stderr (`ProcessRunner.run(progressIdle:)`): each is a progress event.
final class ProgressCount: Sendable {
    private let writes = Mutex<Int>(0)
    private let onWrite: (@Sendable () -> Void)?

    init(onWrite: (@Sendable () -> Void)? = nil) { self.onWrite = onWrite }

    /// One read. `reported`: stdout's reads reach `onWrite` (a restore progress event); stderr's only hold the idle
    /// bound (a refused replace's JSON error on stderr read as the new owner's restore, ReplaceHealthTests).
    func note(reported: Bool) {
        writes.withLock { $0 += 1 }
        if reported { onWrite?() }
    }

    var count: Int { writes.withLock { $0 } }
}
#endif
