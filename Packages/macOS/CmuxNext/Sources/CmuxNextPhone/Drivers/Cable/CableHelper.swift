import CmuxNextCompat
import CmuxNextWakeups
public import Foundation
import os

private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "phone.cable")

/// How the Cable driver reaches `cmux-iphone-cable`, the helper that loads Xcode's CoreDevice and sends touches,
/// buttons and keys (`Native/IPhoneCoreDevice`). One JSON object in, one out; tests pass a fake.
public protocol CableHelping: Sendable {
    /// Sends `request` (`{"op": ...}`) and returns the helper's answer object. Throws ``CableHelperError`` when there
    /// is no helper, it ended, or it did not answer within `deadline`.
    func call(_ request: Data, deadline: Duration) async throws -> Data
}

/// Why a helper call has no answer.
public enum CableHelperError: Error, Sendable, Hashable {
    /// This build carries no helper (or it would not launch).
    case missing
    /// The helper ended before it answered.
    case ended
    /// No answer within the deadline (the helper is stopped; the next call starts it again).
    case timedOut
}

/// The bundled `cmux-iphone-cable` (`Contents/Resources/bin`), or `CMUX_IPHONE_CABLE_HELPER` in development, as one
/// long-lived child process spoken to in JSON lines (requests carry an `id`; answers come back in order). Started on
/// the first call and again after it ends; it ends with this app (its stdin closes). One process for every phone: it
/// keeps each phone's CoreDevice session open, so a phone's first-send cost is paid once. The phone service owns the
/// app's one (``PhoneService/cableHelper``); the Cable driver and Cable's checklist share it.
public final class CableHelperProcess: CableHelping, Sendable {
    private struct Running {
        let process: Process
        let feed: PipeFeed
        let stopReading: @Sendable () -> Void
    }

    private struct State {
        var running: Running?
        var nextID = 1
        var pending: [Int: CheckedContinuation<Data, any Error>] = [:]
        var buffer = Data()
    }

    private let binary: URL?
    private let state = Mutex(State())

    public init(binary: URL? = CableHelperProcess.bundled) {
        self.binary = binary
    }

    /// The helper this build carries; nil without one.
    public static var bundled: URL? {
        if let path = ProcessInfo.processInfo.environment["CMUX_IPHONE_CABLE_HELPER"], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        return Bundle.main.resourceURL?.appendingPathComponent("bin/cmux-iphone-cable")
    }

    public func call(_ request: Data, deadline: Duration) async throws -> Data {
        guard var object = (try? JSONSerialization.jsonObject(with: request)) as? [String: Any] else {
            throw CableHelperError.ended
        }
        let feed = try start()
        let id = state.withLock { state -> Int in
            defer { state.nextID += 1 }
            return state.nextID
        }
        object["id"] = id
        guard var line = try? JSONSerialization.data(withJSONObject: object) else { throw CableHelperError.ended }
        line.append(UInt8(ascii: "\n"))
        let timer = DemandTimer(owner: "phone.cable.helper-call")
        defer { timer.cancel() }
        timer.schedule(after: deadline) { [weak self] in self?.timedOut(id) }
        return try await withCheckedThrowingContinuation { continuation in
            let running = state.withLock { state -> Bool in
                guard state.running != nil else { return false }
                state.pending[id] = continuation
                return true
            }
            guard running else { return continuation.resume(throwing: CableHelperError.ended) }
            feed.write(line)
        }
    }

    /// The running helper's stdin, started now when none runs.
    private func start() throws -> PipeFeed {
        if let feed = state.withLock({ $0.running?.feed }) { return feed }
        guard let binary else { throw CableHelperError.missing }
        let process = Process()
        process.executableURL = binary
        process.arguments = ["serve"]
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        let (chunks, stopReading) = stdout.fileHandleForReading.readyChunks()
        process.terminationHandler = { [weak self] finished in
            logger.info("cable helper ended (\(finished.terminationStatus, privacy: .public))")
            self?.ended(finished)
        }
        do {
            OpenDescriptors.noteBudgetSoon(launching: process)  // every child launch: a leak shows in the log as it passes the bound
            try process.run()
        } catch {
            process.terminationHandler = nil
            stopReading()
            logger.info("cable helper did not launch: \(String(describing: error), privacy: .public)")
            throw CableHelperError.missing
        }
        try? stdin.fileHandleForReading.close()
        let feed = PipeFeed(stdin.fileHandleForWriting)
        let won = state.withLock { state -> PipeFeed? in
            if let other = state.running { return other.feed }
            state.running = Running(process: process, feed: feed, stopReading: stopReading)
            state.buffer = Data()
            return nil
        }
        if let won {
            // Another call started one first: use it, end this one.
            feed.close()
            stopReading()
            return won
        }
        // task-owner: reads the helper's stdout until its end of file (the helper ended, or stopReading on its end).
        // An input waits on these answers (a tap's run), so the reader runs as a person waits.
        Task.detached(priority: WorkPriority.userVisible.taskPriority) { [weak self] in
            for await chunk in chunks { self?.received(chunk) }
        }
        return feed
    }

    /// Splits stdout into lines and answers each line's call by its `id`.
    private func received(_ chunk: Data) {
        let answers = state.withLock { state -> [(CheckedContinuation<Data, any Error>, Data)] in
            state.buffer.append(chunk)
            var out: [(CheckedContinuation<Data, any Error>, Data)] = []
            while let newline = state.buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = Data(state.buffer[state.buffer.startIndex..<newline])
                state.buffer.removeSubrange(state.buffer.startIndex...newline)
                guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                      let id = object["id"] as? Int, let waiter = state.pending.removeValue(forKey: id) else { continue }
                out.append((waiter, line))
            }
            return out
        }
        for (waiter, line) in answers { waiter.resume(returning: line) }
    }

    private func ended(_ process: Process) {
        let waiters = state.withLock { state -> [CheckedContinuation<Data, any Error>] in
            guard state.running?.process === process else { return [] }
            state.running?.stopReading()
            state.running = nil
            defer { state.pending = [:] }
            return Array(state.pending.values)
        }
        for waiter in waiters { waiter.resume(throwing: CableHelperError.ended) }
    }

    /// A call past its deadline: it fails, and the helper (stuck in CoreDevice) is stopped so the next call starts a
    /// fresh one.
    private func timedOut(_ id: Int) {
        let (waiter, process) = state.withLock { state in (state.pending.removeValue(forKey: id), state.running?.process) }
        guard let waiter else { return }
        logger.info("cable helper call \(id, privacy: .public) timed out; stopping the helper")
        waiter.resume(throwing: CableHelperError.timedOut)
        if let process, process.isRunning { process.terminate() }
    }
}
