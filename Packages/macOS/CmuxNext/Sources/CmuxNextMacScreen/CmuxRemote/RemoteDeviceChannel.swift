import CmuxNextCompat
import CmuxNextDevices
import CmuxNextWakeups
import Darwin
import Foundation

/// One channel to the Screen Sharing worker: requests with ids, answers matched by id, and
/// `push` events for a subscription. A dedicated thread reads it until it ends. Answers cross
/// threads as raw JSON lines (`Data`) and are parsed by their waiter.
nonisolated final class RemoteDeviceChannel: Sendable {
    typealias Waiter = @Sendable (Result<Data, any Error>) -> Void

    let socket: Int32
    private let state = Mutex(ChannelState())
    private let writeLock = Mutex(())
    static let timeout: TimeInterval = 10
    static let timeoutDuration: Duration = .seconds(10)
    /// The most hub pushes kept for a reader that has not asked yet.
    static let pushLimit = 256

    private struct ChannelState: Sendable {
        var open = true
        var nextID = 1
        var waiting: [Int: Waiter] = [:]
        /// Hub pushes not read yet, and the one reader waiting for the next.
        var pushes: [String] = []
        var pushReader: CheckedContinuation<String?, Never>?
    }

    init(socket: Int32) {
        self.socket = socket
        let thread = Thread { [self] in readLoop() }
        thread.name = "cmux-remote-device"
        thread.start()
    }

    var isOpen: Bool { state.withLock { $0.open } }

    /// The next hub push, in order; nil once the channel ends. One reader at a time.
    func nextPush() async -> String? {
        await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            let ready = state.withLock { state -> String?? in
                if !state.pushes.isEmpty { return .some(state.pushes.removeFirst()) }
                guard state.open else { return .some(nil) }
                state.pushReader = continuation
                return .none
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    private func deliver(_ text: String) {
        let reader = state.withLock { state -> CheckedContinuation<String?, Never>? in
            if let reader = state.pushReader {
                state.pushReader = nil
                return reader
            }
            if state.pushes.count >= Self.pushLimit { state.pushes.removeFirst() }
            state.pushes.append(text)
            return nil
        }
        reader?.resume(returning: text)
    }

    private func readLoop() {
        var pending = Data()
        var bytes = [UInt8](repeating: 0, count: 64 * 1024)
        // wakeup-allow: blocking read(2) on a dedicated thread; EOF ends it.
        while true {
            // concurrency-allow: a dedicated reader thread, never the main actor.
            let count = Darwin.read(socket, &bytes, bytes.count)
            if count < 0, errno == EINTR { continue }
            if count <= 0 { break }
            pending.append(contentsOf: bytes[0..<count])
            while let newline = pending.firstIndex(of: 0x0A) {
                let line = Data(pending[pending.startIndex..<newline])
                pending.removeSubrange(pending.startIndex...newline)
                guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
                if let id = object["id"] as? Int {
                    let done = state.withLock { $0.waiting.removeValue(forKey: id) }
                    done?(.success(line))
                } else if object["event"] as? String == "push", let text = object["text"] as? String {
                    deliver(text)
                } else if object["event"] as? String == "online" {
                    // The acpmux daemon's `device.watch` channel: the event line itself.
                    deliver(String(decoding: line, as: UTF8.self))
                }
            }
        }
        let (waiting, reader) = state.withLock { state -> ([Waiter], CheckedContinuation<String?, Never>?) in
            state.open = false
            defer {
                state.waiting.removeAll()
                state.pushReader = nil
            }
            return (Array(state.waiting.values), state.pushReader)
        }
        for done in waiting { done(.failure(DeviceHubError.transport("cmux Remote's channel closed"))) }
        reader?.resume(returning: nil)
        Darwin.close(socket)
    }

    private final class PendingCall: Sendable {
        struct State: Sendable {
            var id: Int?
            var cancelled = false
            var finished = false
        }

        let state = Mutex(State())
    }

    /// Sends one request line (`params` already encoded as a JSON object); `done` gets its answer line.
    /// Returns the request id when registered and written, or nil when `done` was already failed synchronously.
    @discardableResult
    private func send(_ method: String, _ params: Data, done: @escaping Waiter) -> Int? {
        let id = state.withLock { state -> Int? in
            guard state.open else { return nil }
            let id = state.nextID
            state.nextID += 1
            state.waiting[id] = done
            return id
        }
        guard let id else {
            done(.failure(DeviceHubError.transport("cmux Remote's channel closed")))
            return nil
        }
        var line = Data(#"{"id":\#(id),"method":"#.utf8)
        line.append((try? JSONSerialization.data(withJSONObject: method, options: .fragmentsAllowed)) ?? Data(#""""#.utf8))
        line.append(Data(#","params":"#.utf8))
        line.append(params)
        line.append(Data("}\n".utf8))
        let written = writeLock.withLock { _ in RemoteSocket.writeAll(socket, line) }
        if !written {
            if let done = state.withLock({ $0.waiting.removeValue(forKey: id) }) {
                done(.failure(DeviceHubError.transport("cmux Remote's channel closed")))
            }
            return nil
        }
        return id
    }

    private func failWaiter(_ id: Int, error: any Error) {
        let done = state.withLock { $0.waiting.removeValue(forKey: id) }
        done?(.failure(error))
    }

    /// An answer line's `result`, or its error (service.answerResult).
    static func result(_ line: Data) throws -> [String: Any] {
        let answer = RdUI.call("service.answerResult", ["line": String(data: line, encoding: .utf8) ?? NSNull()]) as? [String: Any] ?? [:]
        if let result = answer["result"] as? [String: Any] { return result }
        let message = answer["message"] as? String ?? "cmux Remote's answer is not JSON"
        throw answer["error"] as? String == "identity" ? DeviceHubError.identity(message) : DeviceHubError.transport(message)
    }

    static func encode(_ params: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: params)) ?? Data("{}".utf8)
    }

    func call(_ method: String, _ params: [String: Any] = [:], timeout: Duration? = nil) async throws -> [String: Any] {
        if let timeout, timeout <= .zero {
            throw DeviceHubError.transport("cmux Remote did not answer \(method)")
        }
        try Task.checkCancellation()
        let encoded = Self.encode(params)
        let timer = timeout.map { _ in DemandTimer(owner: "RemoteDeviceChannel.call") }
        defer { timer?.cancel() }
        let pending = PendingCall()
        let line: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let id = send(method, encoded) { result in
                    pending.state.withLock { $0.finished = true }
                    timer?.cancel()
                    continuation.resume(with: result)
                }
                guard let id else { return }
                let (cancelled, finished) = pending.state.withLock { state -> (Bool, Bool) in
                    state.id = id
                    return (state.cancelled, state.finished)
                }
                if finished { return }
                if cancelled {
                    failWaiter(id, error: CancellationError())
                } else if let timeout, let timer {
                    timer.schedule(after: timeout) { [weak self] in
                        self?.failWaiter(id, error: DeviceHubError.transport("cmux Remote did not answer \(method)"))
                    }
                }
            }
        } onCancel: {
            timer?.cancel()
            let id = pending.state.withLock { state -> Int? in
                state.cancelled = true
                return state.id
            }
            if let id { failWaiter(id, error: CancellationError()) }
        }
        return try Self.result(line)
    }

    func blockingCall(_ method: String, _ params: [String: Any]) throws -> [String: Any] {
        // concurrency-allow: the one-shot signal for blockingCall's bounded wait below (never on the main thread).
        let semaphore = DispatchSemaphore(value: 0)
        let box = Mutex<Result<Data, any Error>?>(nil)
        let id = send(method, Self.encode(params)) { result in
            box.withLock { $0 = result }
            semaphore.signal()
        }
        // concurrency-allow: DeviceKeyMaterial is synchronous; hub requests sign on the client's actor and ticket signaling on its own tasks, never the main thread; the wait is bounded by `timeout`.
        guard semaphore.blockingWait(timeout: .now() + Self.timeout) == .success, let result = box.withLock({ $0 }) else {
            if let id { _ = state.withLock { $0.waiting.removeValue(forKey: id) } }
            throw DeviceHubError.transport("cmux Remote did not answer \(method)")
        }
        return try Self.result(result.get())
    }

    func close() {
        _ = shutdown(socket, SHUT_RDWR)
    }
}
