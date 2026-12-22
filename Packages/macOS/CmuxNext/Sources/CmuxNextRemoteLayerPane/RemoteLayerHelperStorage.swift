import CmuxNextWakeups
public import CmuxRemoteLayerWire
import Foundation

/// One scope of what a helper saves: a tab's, or its tabs' together (`tab` nil).
public nonisolated struct RemoteLayerStorageScope: Hashable, Sendable {
    /// ``RemoteLayerHelperStanding/daemonKey(_:)`` of the helper the person added.
    public var helper: String
    public var tab: String?
}

/// Where it is kept: the terminal daemon (``daemon(link:)``), memory in tests.
public nonisolated struct RemoteLayerStorageBackend: Sendable {
    public struct Refusal: Error, Equatable, Sendable {
        public var code: String
        public var message: String
        /// The daemon could not be reached: the same request may work in a moment.
        static let unavailable = Refusal(code: "unavailable", message: "cmux's terminal daemon could not be reached")
    }

    var open: @Sendable (RemoteLayerStorageScope) async throws(Refusal) -> RemoteLayerMessage.StorageContents
    var write: @Sendable (RemoteLayerStorageScope, [String: RemoteLayerJSON]) async throws(Refusal) -> Void
    var delete: @Sendable (_ helper: String) async throws(Refusal) -> Void
}

/// Every helper's storage, between its processes and the daemon. One request of a scope at a time, in order, so a
/// process that opens a scope reads what the one before it wrote as it quit, or hears of it.
@MainActor
final class RemoteLayerHelperStorage {
    typealias Changes = [String: RemoteLayerJSON]
    typealias Refusal = RemoteLayerStorageBackend.Refusal

    var backend: RemoteLayerStorageBackend?
    /// The last request of each scope: the next one runs after it.
    private var last: [RemoteLayerStorageScope: Task<Void, Never>] = [:]
    /// Requests of each scope not answered yet.
    private var waiting: [RemoteLayerStorageScope: Int] = [:]
    private var readers: [RemoteLayerStorageScope: [UUID: (Changes) -> Void]] = [:]
    /// Waits before asking a daemon that could not be reached again: a daemon that restarts is back in a second or two.
    private var retries: [Duration]
    private let clock: any Clock<Duration>

    init(backend: RemoteLayerStorageBackend? = nil, retries: [Duration] = [.milliseconds(250), .seconds(1), .seconds(2), .seconds(4), .seconds(8)],
         clock: any Clock<Duration> = ContinuousClock()) {
        self.backend = backend
        self.retries = retries
        self.clock = clock
    }

    /// What `scope` holds; from the same turn on, `changed` hears what others write (until ``leave(_:reader:)``).
    func open(_ scope: RemoteLayerStorageScope, reader: UUID, changed: @escaping (Changes) -> Void,
              opened: @escaping (Result<RemoteLayerMessage.StorageContents, Refusal>) -> Void) {
        enqueue(scope) { [self] in
            let result = await reach { backend async throws(Refusal) in try await backend.open(scope) }
            if case .success = result { readers[scope, default: [:]][reader] = changed }
            opened(result)
        }
    }

    func leave(_ scope: RemoteLayerStorageScope, reader: UUID) {
        readers[scope]?[reader] = nil
        if readers[scope]?.isEmpty == true { readers[scope] = nil }
    }

    /// Keeps `changes`, then tells the scope's other readers.
    func write(_ scope: RemoteLayerStorageScope, _ changes: Changes, from reader: UUID?, done: @escaping (Refusal?) -> Void) {
        enqueue(scope) { [self] in
            switch await reach({ backend async throws(Refusal) in try await backend.write(scope, changes) }) {
            case .success:
                done(nil)
                for (id, changed) in readers[scope] ?? [:] where id != reader { changed(changes) }
            case .failure(let refusal): done(refusal)
            }
        }
    }

    /// Other waits before asking again (tests).
    func setRetries(_ retries: [Duration]) { self.retries = retries }

    /// Everything `helper` saved goes, after the writes it already asked for; why not, when it could not.
    func delete(_ helper: String) async -> Refusal? {
        for (scope, task) in last where scope.helper == helper { await task.value }
        if case .failure(let refusal) = await reach({ backend async throws(Refusal) in try await backend.delete(helper) }) { return refusal }
        return nil
    }

    /// Returns once every request asked for so far is answered.
    func settled() async {
        for task in Array(last.values) { await task.value }
    }

    private func enqueue(_ scope: RemoteLayerStorageScope, _ request: @escaping @MainActor () async -> Void) {
        let before = last[scope]
        waiting[scope, default: 0] += 1
        // task-owner: `last`, until the scope's next request; each ends with its daemon answer or its last retry.
        last[scope] = Task {
            await before?.value
            await request()
            let left = (waiting[scope] ?? 1) - 1
            waiting[scope] = left > 0 ? left : nil
            if left <= 0 { last[scope] = nil }
        }
    }

    /// Asks the daemon, again while it cannot be reached: a person's change is not undone because the daemon restarted.
    /// Repeating is safe: a scope's requests run in order, and each says whole values.
    private func reach<Value: Sendable>(_ request: (RemoteLayerStorageBackend) async throws(Refusal) -> Value) async -> Result<Value, Refusal> {
        var answer = await once(request)
        for wait in retries {
            guard case .failure(.unavailable) = answer else { break }
            await pause(wait)
            answer = await once(request)
        }
        return answer
    }

    private func once<Value: Sendable>(_ request: (RemoteLayerStorageBackend) async throws(Refusal) -> Value) async -> Result<Value, Refusal> {
        guard let backend else { return .failure(.unavailable) }
        do throws(Refusal) { return .success(try await request(backend)) } catch { return .failure(error) }
    }

    private func pause(_ duration: Duration) async {
        let timer = DemandTimer(owner: "remote-layer.storage-retry", clock: clock)
        await withCheckedContinuation { continuation in
            timer.schedule(after: duration) { [timer] in
                _ = timer
                continuation.resume()
            }
        }
    }
}
