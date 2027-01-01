// SPDX-License-Identifier: GPL-3.0-or-later
import CmuxRemoteWire
import Darwin
import Foundation
import os

/// How a worker is started; the host's own executable in another mode.
struct WorkerLaunch: Sendable {
    var executable: String
    var environment: [String: String]
    var logPath: String
    /// The persistent per-app-build directory and scope (the Screen Sharing worker's device lives there).
    var stateDirectory: String
    var scope: String
    let lifetime: RemoteChildLifetime

    func arguments(_ kind: RemoteWorkerKind, layout: RemoteHostLayout) -> [String] {
        ["worker", kind.rawValue, "--layout-dir", layout.directory, "--state-dir", stateDirectory, "--scope", scope]
    }

    func readAndWatch(
        _ child: ChildProcess,
        channel: LineChannel,
        readerName: String,
        handle: @escaping @Sendable ([String: Any]) -> Void,
        onExit: @escaping @Sendable (Int32, TimeInterval) -> Void
    ) {
        let started = Date()
        let reader = Thread {
            while let object = channel.readObject() { handle(object) }
            // This thread is the sole reader of the worker's stdout.
            close(child.stdout)
        }
        reader.name = readerName
        reader.start()
        lifetime.watch(child) { status in
            // Retire this child before its exit handler can spawn a replacement.
            if status >= 0 { lifetime.reaped(child) }
            onExit(status, Date().timeIntervalSince(started))
        }
    }
}

/// The restart delay after a crash: 200 ms doubling to 30 s, back to 200 ms
/// after a run of 30 s or more.
struct RestartBackoff: Sendable {
    private(set) var next: Double = 0.2
    static let maximum = 30.0
    static let healthyRun = 30.0

    mutating func delay(afterRunOf seconds: Double) -> Double {
        if seconds >= Self.healthyRun { next = 0.2 }
        defer { next = min(next * 2, Self.maximum) }
        return next
    }
}

/// The process and control requests, held under the owning supervisor's state lock.
struct WorkerProcess {
    var wanted = false
    private(set) var child: ChildProcess?
    var channel: LineChannel?
    private(set) var startedAt: Date?
    private(set) var generation = 0
    var startAfterExit = false
    var backoff = RestartBackoff()
    private(set) var restarts = 0
    fileprivate var pending: [Int: CheckedContinuation<WorkerReply, Never>] = [:]
    fileprivate var nextID = 1

    mutating func didStart(_ child: ChildProcess, channel: LineChannel) -> Int {
        self.child = child
        self.channel = channel
        startedAt = Date()
        generation += 1
        return generation
    }

    /// Returns whether a replacement should start, or nil for a stale exit.
    mutating func didExit(generation: Int) -> Bool? {
        guard self.generation == generation, child != nil else { return nil }
        child = nil
        channel = nil
        startedAt = nil
        defer { startAfterExit = false }
        return startAfterExit && wanted
    }

    fileprivate mutating func restartDelay(after seconds: TimeInterval) -> TimeInterval? {
        guard wanted else { return nil }
        restarts += 1
        return backoff.delay(afterRunOf: seconds)
    }
}

protocol WorkerSupervisorState: Sendable {
    var worker: WorkerProcess { get set }
    var requestChannel: LineChannel? { get }
}

extension OSAllocatedUnfairLock where State: WorkerSupervisorState {
    func sendWorkerRequest(
        _ continuation: CheckedContinuation<WorkerReply, Never>,
        unavailable: String,
        fields: (Int) -> [String: Any]
    ) {
        let target = withLockUnchecked { state -> (LineChannel, Int)? in
            guard let channel = state.requestChannel else { return nil }
            let id = state.worker.nextID
            state.worker.nextID += 1
            state.worker.pending[id] = continuation
            return (channel, id)
        }
        guard let (channel, id) = target else {
            continuation.resume(returning: .unavailable(unavailable))
            return
        }
        if !channel.write(RemoteWire.line(fields(id))) {
            finishWorkerRequest(id: id, reply: .unavailable("the worker stopped"))
        }
    }

    func finishWorkerRequest(id: Int, reply: WorkerReply) {
        let waiting = withLockUnchecked { $0.worker.pending.removeValue(forKey: id) }
        waiting?.resume(returning: reply)
    }

    func failWorkerRequests(_ message: String) {
        let waiting = withLockUnchecked { state -> [CheckedContinuation<WorkerReply, Never>] in
            defer { state.worker.pending.removeAll() }
            return Array(state.worker.pending.values)
        }
        for continuation in waiting {
            continuation.resume(returning: .unavailable(message))
        }
    }

    func scheduleWorkerRestart(after seconds: TimeInterval, start: @escaping @Sendable () -> Void) {
        guard let delay = withLock({ $0.worker.restartDelay(after: seconds) }) else { return }
        // A bounded restart delay after a crash (RestartBackoff), not a synchronization.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
            let shouldStart = self.withLock { $0.worker.wanted && $0.worker.child == nil }
            if shouldStart { start() }
        }
    }
}

/// One decoded JSON answer, handed from the reader thread to its waiter once.
struct WorkerReply: @unchecked Sendable { // crash-allow: the dictionary is built by one thread and only read by the one waiter after
    let value: [String: Any]
    init(_ value: [String: Any]) { self.value = value }

    static func unavailable(_ message: String) -> WorkerReply {
        WorkerReply(["ok": false, "error": ["code": "worker_unavailable", "message": message]])
    }
}
