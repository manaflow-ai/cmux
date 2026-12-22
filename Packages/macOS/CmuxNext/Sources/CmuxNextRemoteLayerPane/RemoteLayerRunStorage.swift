import CmuxNextWakeups
import CmuxRemoteLayerWire
import Foundation

/// One run of a helper process and its storage: which scopes its connection may name, and the messages about them.
///
/// SECURITY: a message says `instance` or `shared`, never which helper or tab. The helper is the code the kernel runs,
/// as the person's list names it (``RemoteLayerHelperStanding/storage``), and an instance is the tab of a pane this
/// connection was given; so a helper can name neither another's storage nor a tab it never showed.
///
/// It outlives the run's place in ``RemoteLayerHelperRuntime``: a helper that was told to quit saves its last changes
/// in the time it has to end.
@MainActor
final class RemoteLayerRunStorage {
    typealias Contents = RemoteLayerMessage.StorageContents

    /// How long a pane waits for its tab's id and its values before it opens with temporary storage: past any answer
    /// of a daemon that works (milliseconds), short of the person taking the pane for broken.
    static let openTimeout: Duration = .seconds(5)
    static let sharedKey = ""

    /// The helper's key at the daemon; nil keeps nothing, for ``reason``.
    private let helper: String?
    private let reason: String
    private let service: RemoteLayerHelperStorage
    private let clock: any Clock<Duration>
    /// Sends to this run's process; false once it is gone.
    var send: (RemoteLayerMessage) -> Bool = { _ in false }
    /// A version 1 helper: one pane, whose messages come without its id.
    var legacy = false
    /// Each scope opened with what the daemon holds, by its surface (``sharedKey``: the shared one). A closed surface's
    /// stays: what the helper saves as it hears of the close is kept.
    private var scopes: [String: RemoteLayerStorageScope] = [:]
    private var readers: [String: UUID] = [:]
    /// Asks for the shared scope; done once it answered or a pane should wait no longer.
    private var shared: Task<Void, Never>?
    private var ended = false

    init(handle: RemoteLayerHelperHandle, service: RemoteLayerHelperStorage, clock: any Clock<Duration> = ContinuousClock()) {
        // A build in Preview can be anyone's code at that path until the person chooses it: it sees nothing saved.
        helper = handle.preview == nil ? handle.standing.storage.map(RemoteLayerHelperStanding.daemonKey) : nil
        reason = handle.preview == nil ? "unavailable" : RemoteLayerHelperStanding.previewBlock
        self.service = service
        self.clock = clock
    }

    /// What a pane opens with.
    private struct Opening: Sendable {
        var instance: String?
        var contents: Contents
    }

    /// The helper said it takes storage: it gets what its tabs share, before any pane. When the daemon answers late
    /// (it restarts), the helper hears of it then; when it never did, the next pane asks again.
    func openShared() {
        guard shared == nil else { return }
        // task-owner: this run; it ends with the daemon's answer or the timeout.
        shared = Task {
            var told = false, late: Contents?
            let contents = await withDeadline { finish in
                open(Self.sharedKey, tab: nil) { [weak self] contents in
                    guard !finish(contents), contents.persistent else { return true }
                    if told { _ = self?.send(.storage(.init(scope: .shared, contents: contents))) } else { late = contents }
                    return true
                }
            } orElse: { .init(persistent: false, reason: "unavailable") }
            told = true
            for contents in [contents, late].compactMap(\.self) { _ = send(.storage(.init(scope: .shared, contents: contents))) }
        }
    }

    /// `opened` gets the tab's lasting id and what it saved, in the turn from which the pane hears of changes: at
    /// most ``openTimeout`` from now, whatever is still missing.
    func open(_ surface: String, identity: RemoteLayerTabIdentity?, opened: @escaping (String?, Contents) -> Void) {
        openShared()
        // task-owner: this run; it ends with the daemon's answers or the timeout.
        Task {
            let opening = await withDeadline { finish in
                // task-owner: ends with the tab's id: the tab store always says one, or that there is none (a close too).
                Task {
                    await shared?.value
                    guard let tab = await identity?.settled() else {
                        _ = finish(Opening(contents: .init(persistent: false, reason: "no_instance")))
                        return
                    }
                    open(surface, tab: tab) { finish(Opening(instance: tab, contents: $0)) }
                }
            } orElse: { Opening(instance: identity?.instance, contents: .init(persistent: false, reason: "unavailable")) }
            opened(opening.instance, opening.contents)
        }
    }

    /// Opens a scope. `take` is told what it holds and says whether anyone waits for it still: a pane that opened
    /// without its values never writes over what is there.
    private func open(_ key: String, tab: String?, take: @escaping (Contents) -> Bool) {
        guard let helper else {
            _ = take(.init(persistent: false, reason: reason))
            return
        }
        let scope = RemoteLayerStorageScope(helper: helper, tab: tab), reader = UUID()
        service.open(scope, reader: reader, changed: { [weak self] in self?.changed($0, key: key) }, opened: { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let contents):
                // Known before the helper is told: its first write can follow at once.
                (scopes[key], readers[key]) = (scope, reader)
                guard take(contents), !ended else {
                    (scopes[key], readers[key]) = (nil, nil)
                    return service.leave(scope, reader: reader)
                }
            case .failure(let refusal):
                if key == Self.sharedKey { shared = nil }
                _ = take(.init(persistent: false, reason: refusal.code == "incognito" ? refusal.code : "unavailable"))
            }
        })
    }

    /// `start`'s answer, or `late` after ``openTimeout``. `finish` is false for an answer that came too late.
    private func withDeadline<Value: Sendable>(_ start: (_ finish: @escaping @MainActor (Value) -> Bool) -> Void,
                                               orElse late: @escaping @MainActor @Sendable () -> Value) async -> Value {
        let timer = DemandTimer(owner: "remote-layer.storage-open", clock: clock)
        defer { timer.cancel() }
        return await withCheckedContinuation { continuation in
            let answer = Answer(continuation)
            timer.schedule(after: Self.openTimeout) { @MainActor in _ = answer.give(late()) }
            start(answer.give)
        }
    }

    /// The one answer a pane waits for.
    private final class Answer<Value: Sendable> {
        private var waiting: CheckedContinuation<Value, Never>?

        init(_ waiting: CheckedContinuation<Value, Never>) { self.waiting = waiting }
        nonisolated deinit {}

        /// False when it was given before.
        func give(_ value: Value) -> Bool {
            guard let waiting else { return false }
            self.waiting = nil
            waiting.resume(returning: value)
            return true
        }
    }

    // MARK: Messages

    /// Takes a write of this run's process; false for any other message.
    func take(_ message: RemoteLayerMessage) -> Bool {
        switch message {
        case .storageSet(let set):
            if set.scope == .shared { write(set, key: Self.sharedKey) } else if legacy { write(set, key: scopes.keys.first { $0 != Self.sharedKey }) }
        case .surface(let id, .storageSet(let set)):
            write(set, key: set.scope == .shared ? Self.sharedKey : id)
        default: return false
        }
        return true
    }

    private func write(_ set: RemoteLayerMessage.StorageSet, key: String?) {
        guard let key, let scope = scopes[key] else {
            answer(set, key: key, .init(code: "not_persistent", message: "cmux keeps nothing for this pane now"))
            return
        }
        service.write(scope, set.changes, from: readers[key]) { [self] refusal in answer(set, key: key, refusal) }
    }

    private func answer(_ set: RemoteLayerMessage.StorageSet, key: String?, _ refusal: RemoteLayerStorageBackend.Refusal?) {
        tell(.storageResult(.init(id: set.id, scope: set.scope, code: refusal?.code, message: refusal?.message)), key: key)
    }

    private func changed(_ changes: RemoteLayerHelperStorage.Changes, key: String) {
        tell(.storageChanged(.init(scope: key == Self.sharedKey ? .shared : .instance, changes: changes)), key: key)
    }

    private func tell(_ message: RemoteLayerMessage, key: String?) {
        _ = send(legacy || key == nil || key == Self.sharedKey ? message : .surface(id: key ?? "", message: message))
    }

    /// The pane closed: it hears of no more changes.
    func close(_ surface: String) {
        guard let scope = scopes[surface], let reader = readers.removeValue(forKey: surface) else { return }
        service.leave(scope, reader: reader)
    }

    /// The run is over; what its process still sends as it quits is kept.
    func end() {
        ended = true
        for key in Array(readers.keys) { close(key) }
    }
}
