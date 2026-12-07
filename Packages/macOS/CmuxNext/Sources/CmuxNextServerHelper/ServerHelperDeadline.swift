import Foundation
import CmuxNextCompat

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
        let race = DeadlineRace<T>()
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
}

/// One allowlisted child process, killable from the deadline.
final nonisolated class FixChild: @unchecked Sendable {
    private let process = Process()
    private let pipe = Pipe()

    init(_ executable: URL, _ arguments: [String]) {
        process.executableURL = executable
        process.arguments = arguments
        process.environment = [:]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
    }

    func start() async throws -> FixRunResult {
        let pipe = pipe
        return try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { finished in
                // concurrency-allow: Process.terminationHandler runs on a background queue, never the main thread; pmset -g custom prints about 1 KiB, far below the pipe buffer, so it never blocks the child before exit
                let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
                continuation.resume(returning: FixRunResult(status: finished.terminationStatus, output: String(decoding: data.prefix(65_536), as: UTF8.self)))
            }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    /// Kills only this child (the process the helper started).
    func kill() {
        guard process.isRunning else { return }
        Darwin.kill(process.processIdentifier, SIGKILL)
    }
}
