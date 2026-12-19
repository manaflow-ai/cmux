// SPDX-License-Identifier: GPL-3.0-or-later
import CmuxRemoteWire
import Darwin
import Foundation
import os

private let logger = Logger(subsystem: "com.cmuxterm.remote", category: "workers")

/// The Screen Sharing worker: one long-lived process while sharing is on.
/// Its stdin and stdout are the host's control lines (requests, answers,
/// `status` events); its own socket serves the app's channels. A crash
/// restarts it after `RestartBackoff`; `restart()` (a grant that the running
/// worker started without) waits for its session to end unless `force`.
final class ScreenWorkerSupervisor: Sendable {
    private let launchBox: OSAllocatedUnfairLock<WorkerLaunch>
    var launch: WorkerLaunch { launchBox.withLock { $0 } }
    let layout: RemoteHostLayout
    /// The latest status the worker reported (or nil while none runs).
    var status: [String: Any]? { state.withLockUnchecked { $0.status } }
    var pid: pid_t? { state.withLock { $0.worker.child?.pid } }
    var startedAt: Date? { state.withLock { $0.worker.startedAt } }
    var restarts: Int { state.withLock { $0.worker.restarts } }
    var busy: Bool { (status?["session"] as? [String: Any]) != nil }
    /// Called (any thread) when the worker's status changes or it stops.
    let onChange: @Sendable () -> Void

    private let state = OSAllocatedUnfairLock(initialState: State())
    /// Signalled by the running worker's first `status` (its socket listens by then).
    private let readyCondition = NSCondition()

    private struct State: WorkerSupervisorState, @unchecked Sendable { // crash-allow: every field is read and written under the lock
        var worker = WorkerProcess()
        var requestChannel: LineChannel? { worker.channel }
        var status: [String: Any]?
        /// A restart that waits for the current session to end.
        var restartWhenIdle = false
    }

    init(launch: WorkerLaunch, layout: RemoteHostLayout, onChange: @escaping @Sendable () -> Void) {
        launchBox = OSAllocatedUnfairLock(initialState: launch)
        self.layout = layout
        self.onChange = onChange
    }

    /// Sets one variable of the next start's environment; true when it changed.
    func setEnvironment(_ name: String, _ value: String) -> Bool {
        launchBox.withLock { launch in
            guard launch.environment[name] != value else { return false }
            launch.environment[name] = value
            return true
        }
    }

    /// On: start the worker when none runs. Off: stop it.
    func setWanted(_ wanted: Bool) {
        let start = state.withLock { state -> Bool in
            state.worker.wanted = wanted
            if !wanted { state.worker.startAfterExit = false }
            return wanted && state.worker.child == nil
        }
        if start { self.start() } else if !wanted { stop() }
    }

    /// Restarts the worker (a new process sees new grants). A worker with a
    /// session restarts after it unless `force`.
    func restart(force: Bool) {
        let now = state.withLock { state -> Bool in
            guard state.worker.child != nil else { return false }
            if !force, (state.status?["session"] as? [String: Any]) != nil {
                state.restartWhenIdle = true
                return false
            }
            return true
        }
        if now {
            // The next worker starts once this one has exited (one device socket at a time).
            state.withLock { $0.worker.startAfterExit = true }
            stop()
        }
    }

    /// One request to the worker; `{"ok":false,...}` shaped when it does not run or stops first.
    func request(_ method: String, _ params: [String: Any] = [:]) async -> [String: Any] {
        await withCheckedContinuation { (continuation: CheckedContinuation<WorkerReply, Never>) in
            nonisolated(unsafe) let params = params
            state.sendWorkerRequest(continuation, unavailable: "the Screen Sharing worker is not running") { id in
                ["id": id, "method": method, "params": params]
            }
        }.value
    }

    /// Waits (on the caller's thread, never the main thread) until a running worker has
    /// reported its first status, so its socket listens; false when none runs by `deadline`.
    func waitReady(until deadline: Date) -> Bool {
        readyCondition.lock()
        defer { readyCondition.unlock() }
        while state.withLockUnchecked({ $0.status == nil }) {
            guard state.withLock({ $0.worker.wanted }), readyCondition.wait(until: deadline) else {
                return state.withLockUnchecked { $0.status != nil }
            }
        }
        return true
    }

    private func start() {
        let child: ChildProcess
        do {
            child = try launch.lifetime.spawn(executable: launch.executable,
                                           arguments: launch.arguments(.screenSharing, layout: layout),
                                           environment: launch.environment, logPath: launch.logPath)
        } catch {
            logger.error("Screen Sharing worker did not start: \(String(describing: error), privacy: .public)")
            state.scheduleWorkerRestart(after: 0) { [self] in start() }
            return
        }
        let channel = LineChannel(read: child.stdout, write: child.stdin)
        let generation = state.withLock { $0.worker.didStart(child, channel: channel) }
        logger.notice("Screen Sharing worker started pid=\(child.pid, privacy: .public)")
        launch.readAndWatch(child, channel: channel, readerName: "remote-screen-worker-read") { [self] object in
            handle(object)
        } onExit: { [self] status, seconds in
            exited(generation: generation, status: status, ranFor: seconds, channel: channel)
        }
        onChange()
    }

    private func handle(_ object: [String: Any]) {
        if let id = object["id"] as? Int {
            state.finishWorkerRequest(id: id, reply: WorkerReply(object))
            return
        }
        guard object["type"] as? String == "event" else { return }
        if object["event"] as? String == "status", let status = object["status"] as? [String: Any] {
            readyCondition.lock()
            readyCondition.broadcast()
            readyCondition.unlock()
            let restartNow = state.withLockUnchecked { state -> Bool in
                state.status = status
                guard state.restartWhenIdle, status["session"] == nil else { return false }
                state.restartWhenIdle = false
                return true
            }
            onChange()
            if restartNow { restart(force: true) }
        }
    }

    private func stop() {
        let stopped = state.withLockUnchecked { state -> LineChannel? in
            guard state.worker.child != nil else { return nil }
            defer {
                state.worker.channel = nil
                state.status = nil
                state.restartWhenIdle = false
            }
            return state.worker.channel
        }
        guard let channel = stopped else { return }
        // EOF on its stdin is the worker's stop signal; it ends its session, then exits
        // (`exited` frees the rest and starts the next one when asked).
        channel.closeWrite()
        state.failWorkerRequests("the worker stopped")
        onChange()
    }

    private func exited(generation: Int, status: Int32, ranFor seconds: Double, channel: LineChannel) {
        channel.closeWrite()
        let startNow = state.withLockUnchecked { state -> Bool? in
            guard let startNow = state.worker.didExit(generation: generation) else { return nil }
            state.status = nil
            return startNow
        }
        guard let startNow else { return }
        state.failWorkerRequests("the worker exited")
        onChange()
        if startNow {
            logger.notice("Screen Sharing worker stopped for a restart; starting the next one")
            return start()
        }
        logger.error("Screen Sharing worker exited status=\(status, privacy: .public) after \(Int(seconds), privacy: .public) s")
        state.scheduleWorkerRestart(after: seconds) { [self] in start() }
    }
}
