import CmuxNextCompat
import CmuxNextWakeups
import CmuxRemoteLayerWire
import Dispatch
import Foundation

nonisolated final class RemoteLayerHelperDoctorProbe: Sendable {
    private let inbox = Inbox()
    private let channel: RemoteLayerChannel

    init(handle: RemoteLayerHelperHandle) {
        let messageInbox = inbox
        channel = RemoteLayerChannel(fd: handle.fd, queue: DispatchQueue(label: "cmux.remote-layer.doctor"),
                                     onMessage: { [messageInbox] message in messageInbox.append(message) }, onClose: { _ in })
    }

    var messages: [RemoteLayerMessage] { inbox.messages }
    var messageCount: Int { inbox.messages.count }

    var readyDetails: String {
        guard let ready = readyMessage else { return "no ready" }
        return ready.fenceInbox == nil ? "ready" : "ready with fence inbox"
    }

    var readyFenceInbox: String? { readyMessage?.fenceInbox }

    private var readyMessage: RemoteLayerMessage.Ready? {
        messages.compactMap { message -> RemoteLayerMessage.Ready? in
            if case .ready(let value) = message { return value }
            return nil
        }.first
    }

    @discardableResult func send(_ message: RemoteLayerMessage) -> Bool { channel.send(message) }

    func wait(_ predicate: @escaping @Sendable (RemoteLayerMessage) -> Bool, timeout: Duration, after: Int = 0) async -> Bool {
        // concurrency-allow: Inbox.wait is a checked-continuation event wait with a DemandTimer, and callers run from the @concurrent doctor task.
        await inbox.wait({ $0.dropFirst(after).contains(where: predicate) }, timeout: timeout)
    }

    func handshake(timeout: Duration) async -> (ready: Bool, context: Bool) {
        _ = await inbox.wait({ messages in
            var ready = false
            var context = false
            for message in messages {
                if case .ready = message { ready = true }
                if case .context(let value) = message, value.id != 0 { context = true }
            }
            return ready && context
        }, timeout: timeout)
        let current = messages
        return (
            current.contains { if case .ready = $0 { return true }; return false },
            current.contains { if case .context(let value) = $0 { return value.id != 0 }; return false }
        )
    }

    func roundTrip(_ message: RemoteLayerMessage, sequence: UInt64, timeout: Duration) async -> Bool {
        let before = messageCount
        guard send(message) else { return false }
        return await wait({ message in
            if case .ack(let ack) = message { return ack.seq >= sequence }
            return false
        }, timeout: timeout, after: before)
    }

    func close() { channel.close() }

    private final class Inbox: Sendable {
        private struct State { var messages: [RemoteLayerMessage] = []; var waiters: [UUID: Waiter] = [:] }
        private final class Waiter: Sendable {
            let id = UUID()
            let predicate: @Sendable ([RemoteLayerMessage]) -> Bool
            let continuation: CheckedContinuation<Bool, Never>
            let timer = DemandTimer(owner: "cmux.remote-layer.doctor.response")

            init(predicate: @escaping @Sendable ([RemoteLayerMessage]) -> Bool,
                 continuation: CheckedContinuation<Bool, Never>) {
                self.predicate = predicate
                self.continuation = continuation
            }
        }

        private let state = Mutex(State())

        var messages: [RemoteLayerMessage] { state.withLock { $0.messages } }

        func append(_ message: RemoteLayerMessage) {
            let ready = state.withLock { state -> [Waiter] in
                state.messages.append(message)
                let matched = state.waiters.values.filter { $0.predicate(state.messages) }
                matched.forEach { state.waiters[$0.id] = nil }
                return Array(matched)
            }
            ready.forEach { waiter in
                waiter.timer.cancel()
                waiter.continuation.resume(returning: true)
            }
        }

        func wait(_ predicate: @escaping @Sendable ([RemoteLayerMessage]) -> Bool, timeout: Duration) async -> Bool {
            await withCheckedContinuation { continuation in
                let waiter = Waiter(predicate: predicate, continuation: continuation)
                let immediate = state.withLock { state -> Bool in
                    if predicate(state.messages) { return true }
                    state.waiters[waiter.id] = waiter
                    return false
                }
                if immediate {
                    continuation.resume(returning: true)
                    return
                }
                waiter.timer.schedule(after: timeout) { [weak self, weak waiter] in
                    guard let self, let waiter else { return }
                    let pending = self.state.withLock { $0.waiters.removeValue(forKey: waiter.id) }
                    pending?.continuation.resume(returning: false)
                }
            }
        }
    }
}

nonisolated final class RemoteLayerHelperDoctorDeadline: Sendable {
    private let timer: DemandTimer

    init(owner: String) { timer = DemandTimer(owner: owner) }

    func wait(_ duration: Duration) async {
        await withCheckedContinuation { continuation in
            timer.schedule(after: duration) { continuation.resume() }
        }
    }
}

nonisolated final class RemoteLayerHelperDoctorExitWaiter: Sendable {
    private struct State {
        var exit: RemoteLayerHelperExit?
        var pending: Pending?
    }

    private final class Pending: Sendable {
        let id = UUID()
        let continuation: CheckedContinuation<RemoteLayerHelperExit?, Never>
        let timer = DemandTimer(owner: "cmux.remote-layer.doctor.quit")

        init(_ continuation: CheckedContinuation<RemoteLayerHelperExit?, Never>) {
            self.continuation = continuation
        }
    }

    private let state = Mutex(State())

    init(launcher: RemoteLayerHelperLauncher, pid: pid_t) {
        launcher.watchExit(of: pid) { [state] exit in
            let pending = state.withLock { state -> Pending? in
                state.exit = exit
                let pending = state.pending
                state.pending = nil
                return pending
            }
            pending?.timer.cancel()
            pending?.continuation.resume(returning: exit)
        }
    }

    func wait(timeout: Duration) async -> RemoteLayerHelperExit? {
        await withCheckedContinuation { continuation in
            let pending = Pending(continuation)
            let immediate = state.withLock { state -> RemoteLayerHelperExit? in
                if let exit = state.exit { return exit }
                state.pending = pending
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
                return
            }
            pending.timer.schedule(after: timeout) { [weak self, weak pending] in
                guard let self, let pending else { return }
                let timedOut = self.state.withLock { state -> Pending? in
                    guard state.pending?.id == pending.id else { return nil }
                    let pending = state.pending
                    state.pending = nil
                    return pending
                }
                timedOut?.continuation.resume(returning: nil)
            }
        }
    }

    func cancel() {
        let pending = state.withLock { state -> Pending? in
            let pending = state.pending
            state.pending = nil
            return pending
        }
        pending?.timer.cancel()
        pending?.continuation.resume(returning: nil)
    }
}
