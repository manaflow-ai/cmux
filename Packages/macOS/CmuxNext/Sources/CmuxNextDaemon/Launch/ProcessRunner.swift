public import Foundation
import CmuxNextCompat
import Darwin
import Dispatch

public struct ProcessResult: Sendable {
    public var status: Int32
    public var stdout: Data
    public var stderr: Data
}

/// Runs a child process off the main actor (`@concurrent`: a main-actor caller's
/// launch, stdin and waits never run on the main thread) with a deadline on an injected
/// clock. Output goes to unlinked temp files rather than pipes: a chatty
/// child cannot fill a pipe and deadlock, and a grandchild that keeps the
/// descriptor (an agent started from a shell rc file) cannot hold an EOF wait
/// open forever.
///
/// `progressIdle`: the child also fails when both its stdout and its stderr stay silent that
/// long. A child that reports progress on either stream (`server ensure --restore-progress`
/// on stdout, the cloud move CLI on stderr) is bounded by its own progress, not by a fixed
/// timeout shorter than the work. `timeout` stays the hard cap when supplied; nil selects an
/// idle-only deadline when `progressIdle` is set. With neither, wait for the child's exit or
/// caller cancellation, including while a live child is starved of CPU.
public struct ProcessRunner {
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
        if let outputTailBytes, outputTailBytes <= 0 { throw DaemonError.launchFailed("output tail must be positive") }
        // A caller cancelled before the child starts gets no child (its `onCancel` runs at once,
        // before anything launched).
        try Task.checkCancellation()
        let stdoutFile = try TempOutput()
        let stderrFile = try TempOutput()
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
        process.standardOutput = stdoutFile.handle
        process.standardError = stderrFile.handle
        // Each stdout or stderr write is a progress event (a vnode event on the temp
        // file; the child's writes land on the same file).
        let progress = progressIdle.map { _ in
            StdoutProgress(watching: [stdoutFile.handle.fileDescriptor, stderrFile.handle.fileDescriptor], onWrite: progressed)
        }
        defer { progress?.cancel() }
        // Stops at the child's exit (`finish`, below) or when this throws (`cancel`).
        let lines = stderrLine.map { StderrLines(watching: stderrFile.handle.fileDescriptor, onLine: $0) }
        defer { lines?.cancel() }
        let outLines = stdoutLine.map { StderrLines(watching: stdoutFile.handle.fileDescriptor, onLine: $0) }
        defer { outLines?.cancel() }

        let box = ProcessBox(process)
        // A cancelled caller kills the child, so the waiter below ends now
        // instead of at the child's own exit or the deadline.
        let status: Int32 = try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Int32?.self) { group in
                group.addTask {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Int32?, Never>) in
                        box.process.terminationHandler = { process in
                            continuation.resume(returning: process.terminationStatus)
                        }
                        do {
                            // Launch and cancel exclude each other: a cancel that lands first means no child.
                            guard try box.launch() else {
                                box.process.terminationHandler = nil
                                continuation.resume(returning: nil)
                                return
                            }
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
                            box.process.terminationHandler = nil
                            continuation.resume(returning: nil)
                        }
                    }
                }
                if timeout != nil || progressIdle != nil {
                    group.addTask {
                        try await waitForDeadline(timeout: timeout, progressIdle: progressIdle, clock: clock,
                                                  progress: progress.map { counter in { @Sendable in counter.count } })
                        return Int32.min
                    }
                }
                defer { group.cancelAll() }
                guard let first = try await group.next() else { return Int32.min }
                guard let status = first else {
                    try Task.checkCancellation()
                    throw DaemonError.launchFailed("could not start \(executable.path)")
                }
                if status == Int32.min {
                    // Interactive shells ignore SIGTERM, so kill outright; the
                    // waiter task resumes once the child is reaped.
                    box.kill()
                    throw DaemonError.timedOut("\(executable.lastPathComponent) \(arguments.joined(separator: " "))")
                }
                return status
            }
        } onCancel: {
            box.cancel()
        }
        lines?.finish()
        outLines?.finish()
        return ProcessResult(status: status, stdout: stdoutFile.contents(tailBytes: outputTailBytes), stderr: stderrFile.contents(tailBytes: outputTailBytes))
    }

    /// The production watchdog, shared with deterministic clock/progress regressions. Returning
    /// means the caller must stop/reap its child; cancellation removes the pending clock sleep.
    static func waitForDeadline(timeout: Duration?, progressIdle: Duration?, clock: any Clock<Duration>,
                                progress: (@Sendable () -> Int)?) async throws {
        guard let progressIdle, let progress else {
            guard let timeout else { throw DaemonError.launchFailed("process requires an elapsed or idle deadline") }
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

/// `Process` is not Sendable; it is only touched from the group tasks above.
final class ProcessBox: @unchecked Sendable {
    let process: Process
    /// Sends a signal (tests record it instead).
    private let signal: @Sendable (pid_t, Int32) -> Void

    init(_ process: Process, signal: @escaping @Sendable (pid_t, Int32) -> Void = { _ = Darwin.kill($0, $1) }) {
        self.process = process
        self.signal = signal
    }

    /// Set under the lock by `cancel()`; `launch()` reads it under the same lock.
    private let cancelled = Mutex<Bool>(false)

    /// Starts the child unless `cancel()` already ran; false when it did (the child never starts).
    func launch() throws -> Bool {
        try cancelled.withLock { cancelled in
            if cancelled { return false }
            OpenDescriptors.noteBudgetSoon(launching: process)  // every child launch: a leak shows in the log as it passes the bound
            try process.run()
            return true
        }
    }

    /// A cancelled caller: no child starts after this, and one that already started is killed.
    func cancel() {
        cancelled.withLock { cancelled in
            cancelled = true
            kill()
        }
    }

    /// SIGKILL to this child only, and only while it runs: never before launch
    /// (`processIdentifier` of a process that has not launched raises, and a pid of 0
    /// would be our own process group) and never after exit (the pid may belong to
    /// another process by then).
    func kill() {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        guard pid > 0 else { return }
        signal(pid, SIGKILL)
    }
}

/// Counts writes to a child's stdout and stderr files (`ProcessRunner.run(progressIdle:)`).
/// The watch has its own duplicate of the descriptor, closed by the cancel
/// handler, so the caller may close its file at any time.
final class StdoutProgress: Sendable {
    private let writes = Mutex<Int>(0)
    private let sources = Mutex<[any DispatchSourceFileSystemObject]>([])
    private let queue = DispatchQueue(label: "com.cmuxterm.next.process-progress")

    init(watching fds: [Int32], onWrite: (@Sendable () -> Void)? = nil) {
        for (index, fd) in fds.enumerated() {
            // `onWrite` hears the first descriptor (stdout) only; every one counts toward the idle bound.
            let reports = index == 0 ? onWrite : nil
            let watched = fcntl(fd, F_DUPFD_CLOEXEC, 0)
            guard watched >= 0 else { continue }
            let watch = DispatchSource.makeFileSystemObjectSource(fileDescriptor: watched, eventMask: [.write, .extend],
                                                                  queue: queue)
            watch.setEventHandler { [weak self] in
                self?.writes.withLock { $0 += 1 }
                reports?()
            }
            watch.setCancelHandler { close(watched) }
            watch.activate()
            sources.withLock { $0.append(watch) }
        }
    }

    var count: Int { writes.withLock { $0 } }

    func cancel() { sources.withLock { $0.forEach { $0.cancel() } } }
}
