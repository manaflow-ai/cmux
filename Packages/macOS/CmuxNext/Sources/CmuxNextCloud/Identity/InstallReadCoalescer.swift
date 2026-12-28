import CmuxNextCompat
import Foundation

/// Singleflight coalescer for identical concurrent `v1/read` requests sent via ``InstallHTTPTransport``.
///
/// Only simultaneously in-flight `v1/read` calls share a `cmux cloud install-post` child process:
/// completed responses are never cached across calls, and mutations (`v1/ops`, `v1/auth/*`) bypass
/// this coalescer entirely. Cancelling one waiter cancels only that waiter unless it was the last
/// waiter on the flight.
nonisolated final class InstallReadCoalescer: Sendable {
    struct Reply: Sendable, Equatable {
        let status: Int
        let body: Data
        let resent: Bool
    }

    struct Header: Hashable, Sendable {
        let name: String
        let value: String
    }

    struct Key: Hashable, Sendable {
        let binaryPath: String
        let baseURL: String
        let path: String
        let json: Data
        let bearer: String?
        let headers: [Header]
        let attempt: Int

        init(binaryPath: String, baseURL: String, path: String, json: Data, bearer: String?, headers: [String: String], attempt: Int) {
            self.binaryPath = binaryPath
            self.baseURL = baseURL
            self.path = path
            self.json = json
            self.bearer = bearer
            self.headers = headers.keys.sorted().map { Header(name: $0, value: headers[$0] ?? "") }
            self.attempt = attempt
        }
    }

    private struct Flight: Sendable {
        let id: UInt64
        var waiters: [UInt64: CheckedContinuation<Reply, any Error>]
        var task: Task<Void, Never>?
    }

    private struct State: Sendable {
        var nextWaiterID: UInt64 = 0
        var nextFlightID: UInt64 = 0
        var inFlight: [Key: Flight] = [:]
        var waiterKeys: [UInt64: Key] = [:]
        var cancelledBeforeRegister: Set<UInt64> = []
    }

    private let state = Mutex(State())

    init() {}

    var waiterCount: Int { state.withLock { $0.waiterKeys.count } }

    func run(key: Key, operation: @escaping @Sendable () async throws -> Reply) async throws -> Reply {
        try Task.checkCancellation()
        let waiterID: UInt64 = state.withLock { state in
            state.nextWaiterID &+= 1
            return state.nextWaiterID
        }
        defer {
            state.withLock { _ = $0.cancelledBeforeRegister.remove(waiterID) }
        }
        enum Registration {
            case preCancelled
            case joined
            case start(UInt64)
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let action: Registration = state.withLock { state in
                    if state.cancelledBeforeRegister.remove(waiterID) != nil { return .preCancelled }
                    if var entry = state.inFlight[key] {
                        entry.waiters[waiterID] = continuation
                        state.inFlight[key] = entry
                        state.waiterKeys[waiterID] = key
                        return .joined
                    }
                    state.nextFlightID &+= 1
                    let flightID = state.nextFlightID
                    state.inFlight[key] = Flight(id: flightID, waiters: [waiterID: continuation], task: nil)
                    state.waiterKeys[waiterID] = key
                    return .start(flightID)
                }
                switch action {
                case .preCancelled:
                    continuation.resume(throwing: CancellationError())
                case .joined:
                    return
                case .start(let flightID):
                    // task-owner: singleflight `v1/read` request; ends when the child exits or every waiter cancels
                    let task = Task<Void, Never> { [self] in
                        let result: Result<Reply, any Error>
                        do {
                            result = .success(try await operation())
                        } catch {
                            result = .failure(error)
                        }
                        let waiters: [CheckedContinuation<Reply, any Error>] = self.state.withLock { state in
                            guard let current = state.inFlight[key], current.id == flightID else { return [] }
                            state.inFlight.removeValue(forKey: key)
                            for id in current.waiters.keys { state.waiterKeys.removeValue(forKey: id) }
                            return Array(current.waiters.values)
                        }
                        for waiter in waiters { waiter.resume(with: result) }
                    }
                    let cancelNow: Bool = state.withLock { state in
                        guard var current = state.inFlight[key], current.id == flightID else { return true }
                        current.task = task
                        state.inFlight[key] = current
                        return false
                    }
                    if cancelNow { task.cancel() }
                }
            }
        } onCancel: {
            let cancel: (CheckedContinuation<Reply, any Error>?, Task<Void, Never>?) = state.withLock { state in
                guard let key = state.waiterKeys.removeValue(forKey: waiterID) else {
                    state.cancelledBeforeRegister.insert(waiterID)
                    return (nil, nil)
                }
                guard var entry = state.inFlight[key] else { return (nil, nil) }
                let continuation = entry.waiters.removeValue(forKey: waiterID)
                if entry.waiters.isEmpty {
                    state.inFlight.removeValue(forKey: key)
                    return (continuation, entry.task)
                }
                state.inFlight[key] = entry
                return (continuation, nil)
            }
            cancel.1?.cancel()
            cancel.0?.resume(throwing: CancellationError())
        }
    }
}
