import CmuxNextCompat
import Dispatch
import Foundation

/// A helper call or a `pmset` run took longer than its limit.
public nonisolated struct ServerHelperTimedOut: Error, Equatable {
    public nonisolated init() {}
}

/// Bounds a helper operation with an injected clock, without waiting for the
/// loser (the ControlDeadline pattern): the first of {result, deadline}
/// resumes the caller. On the deadline it runs `onTimeout` (kill the child,
/// invalidate the connection) and throws `ServerHelperTimedOut`; the
/// operation's late result is dropped.
public struct ServerHelperDeadline {
    public nonisolated init() {}
    public nonisolated func run<T: Sendable>(
        limit: Duration,
        clock: any Clock<Duration>,
        operation: @escaping @Sendable () async throws -> T,
        onTimeout: @escaping @Sendable () -> Void
    ) async throws -> T {
        let race = Race<T>()
        return try await withCheckedThrowingContinuation { continuation in
            race.begin(continuation)
            let work = Task {
                do {
                    race.finish(.success(try await operation()))
                } catch {
                    race.finish(.failure(error))
                }
            }
            let timer = Task {
                // wakeup-allow: one-shot deadline of one helper request, cancelled when the request answers
                do { try await clock.sleep(for: limit) } catch { return }
                if race.finish(.failure(ServerHelperTimedOut())) {
                    onTimeout()
                    work.cancel()
                }
            }
            race.onFinish { timer.cancel() }
        }
    }

    private final class Race<T: Sendable>: Sendable {
        private struct State {
            var continuation: CheckedContinuation<T, any Error>?
            var done = false
            var cleanup: (@Sendable () -> Void)?
        }

        private let state = Mutex(State())

        func begin(_ continuation: CheckedContinuation<T, any Error>) {
            state.withLock { $0.continuation = continuation }
        }

        /// Registers cleanup; runs it now if the race already ended.
        func onFinish(_ cleanup: @escaping @Sendable () -> Void) {
            let runNow = state.withLock { state -> Bool in
                if state.done { return true }
                state.cleanup = cleanup
                return false
            }
            if runNow { cleanup() }
        }

        /// True for the first caller, which resumes the waiter.
        @discardableResult
        func finish(_ result: Result<T, any Error>) -> Bool {
            let (continuation, cleanup) = state.withLock { state -> (CheckedContinuation<T, any Error>?, (@Sendable () -> Void)?) in
                guard !state.done else { return (nil, nil) }
                state.done = true
                defer {
                    state.continuation = nil
                    state.cleanup = nil
                }
                return (state.continuation, state.cleanup)
            }
            guard let continuation else { return false }
            continuation.resume(with: result)
            cleanup?()
            return true
        }
    }
}

/// One allowlisted child process, killable from the deadline.
final nonisolated class FixChild: @unchecked Sendable {
    private struct State {
        var cancelled = false
        var terminated = false
        var pid: pid_t?
    }

    private let process = Process()
    private let pipe = Pipe()
    private let state = Mutex(State())

    init(_ executable: URL, _ arguments: [String]) {
        process.executableURL = executable
        process.arguments = arguments
        process.environment = [:]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
    }

    @concurrent func start() async throws -> FixRunResult {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { self.runOnQueue(continuation) }
        }
    }

    private func runOnQueue(_ continuation: CheckedContinuation<FixRunResult, any Error>) {
        guard !state.withLock({ $0.cancelled }) else {
            continuation.resume(throwing: ServerHelperTimedOut())
            return
        }
        let pipe = pipe
        process.terminationHandler = { finished in
                self.state.withLock {
                    $0.terminated = true
                    $0.pid = nil
                }
                // concurrency-allow: Process.terminationHandler runs on a background queue, never the main thread; pmset -g custom prints about 1 KiB, far below the pipe buffer, so it never blocks the child before exit
                let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
                continuation.resume(returning: FixRunResult(status: finished.terminationStatus, output: String(decoding: data.prefix(65_536), as: UTF8.self)))
        }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            continuation.resume(throwing: error)
            return
        }
        let pid = process.processIdentifier
        let shouldKill = state.withLock { state -> Bool in
            guard !state.terminated, pid > 0 else { return false }
            if state.cancelled { return true }
            state.pid = pid
            return false
        }
        if shouldKill { Darwin.kill(pid, SIGKILL) }
    }

    /// Kills only this child (the process the helper started).
    func kill() {
        let pid = state.withLock { state -> pid_t? in
            state.cancelled = true
            guard !state.terminated else { return nil }
            let pid = state.pid
            state.pid = nil
            return pid
        }
        if let pid, pid > 0 { Darwin.kill(pid, SIGKILL) }
    }
}
