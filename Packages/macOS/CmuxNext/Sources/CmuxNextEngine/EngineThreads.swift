public import Foundation
import os

nonisolated private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "engine.threads")

/// One engine thread (an agent chat) as the shell lists it: the fields the app's native actions and
/// notifications read. Every field but the id is optional on decode, so a newer engine never fails it.
public nonisolated struct EngineThreadRow: Decodable, Sendable, Equatable {
    public nonisolated struct PendingRequest: Decodable, Sendable, Equatable {
        public let id: String
        /// `command`, `file-read`, `file-change`, `mcp-elicitation`, `permission`, `dynamic_tool_call`,
        /// `user_input`, `auth_refresh`.
        public let kind: String
        public let userOnly: Bool?
    }

    public nonisolated struct Message: Decodable, Sendable, Equatable {
        public let role: String?
        public let text: String?
    }

    public let id: String
    public let title: String
    /// `idle` or a run status (`running`, `waiting`, `completed`, `failed`, ...).
    public let status: String
    public let pendingRuntimeRequest: PendingRequest?
    public let pinnedAt: String?
    public let tags: [String]
    public let archivedAt: String?
    public let deletedAt: String?
    public let latestVisibleMessage: Message?
    public let lastError: String?

    private enum CodingKeys: String, CodingKey {
        case id, title, status, pendingRuntimeRequest, pinnedAt, tags, archivedAt, deletedAt, latestVisibleMessage, lastError
    }

    public init(id: String, title: String = "", status: String = "idle", pendingRuntimeRequest: PendingRequest? = nil,
                pinnedAt: String? = nil, tags: [String] = [], archivedAt: String? = nil, deletedAt: String? = nil,
                latestVisibleMessage: Message? = nil, lastError: String? = nil) {
        (self.id, self.title, self.status, self.pendingRuntimeRequest, self.pinnedAt, self.tags) =
            (id, title, status, pendingRuntimeRequest, pinnedAt, tags)
        (self.archivedAt, self.deletedAt, self.latestVisibleMessage, self.lastError) = (archivedAt, deletedAt, latestVisibleMessage, lastError)
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
        status = (try? c.decodeIfPresent(String.self, forKey: .status)) ?? "idle"
        pendingRuntimeRequest = try? c.decodeIfPresent(PendingRequest.self, forKey: .pendingRuntimeRequest)
        pinnedAt = try? c.decodeIfPresent(String.self, forKey: .pinnedAt)
        tags = (try? c.decodeIfPresent([String].self, forKey: .tags)) ?? []
        archivedAt = try? c.decodeIfPresent(String.self, forKey: .archivedAt)
        deletedAt = try? c.decodeIfPresent(String.self, forKey: .deletedAt)
        latestVisibleMessage = try? c.decodeIfPresent(Message.self, forKey: .latestVisibleMessage)
        lastError = try? c.decodeIfPresent(String.self, forKey: .lastError)
    }

    /// The tag a muted thread carries: the app posts no notification for it (Mute Chat Notifications).
    public static let mutedTag = "cmux.muted"

    public var isPinned: Bool { pinnedAt != nil }
    public var isMuted: Bool { tags.contains(Self.mutedTag) }
    /// A thread the Chief runs (`cmux.chief=<home>` and its children): never a notification of the app's own.
    public var isChief: Bool { tags.contains { $0 == "cmux.chief" || $0.hasPrefix("cmux.chief=") } }
    /// A run is under way (the engine's live shell statuses).
    public var isLive: Bool { ["queued", "preparing", "starting", "running", "waiting"].contains(status) }
    public var isGone: Bool { archivedAt != nil || deletedAt != nil }
    /// The pending request is a tool approval a banner can answer (allow or deny), not a question.
    public var waitsOnApproval: Bool {
        guard let request = pendingRuntimeRequest, request.userOnly != true else { return false }
        // The engine's `ProviderRequestKind`s, as its pane lists approvals (a dynamic tool call or an
        // auth refresh is none).
        return ["command", "file-read", "file-change", "mcp-elicitation", "permission"].contains(request.kind)
    }
}

/// The orchestration commands the app sends (`orchestration.dispatchCommand`), each with a fresh
/// `commandId`.
public nonisolated enum EngineThreadCommand {
    /// A command with no field but the thread (`thread.pin`, `thread.unpin`).
    public struct Plain: Encodable, Sendable {
        let type: String
        let commandId = UUID().uuidString.lowercased()
        let threadId: String
    }

    /// `thread.metadata.update` with a new title (Rename Agent Session).
    public struct Rename: Encodable, Sendable {
        let type = "thread.metadata.update"
        let commandId = UUID().uuidString.lowercased()
        let threadId: String
        let title: String
    }

    /// `thread.tag.set`.
    public struct Tag: Encodable, Sendable {
        let type = "thread.tag.set"
        let commandId = UUID().uuidString.lowercased()
        let threadId: String
        let tag: String
        let tagged: Bool
    }

    /// `thread.stop` (the run and the tasks it delegated).
    public struct Stop: Encodable, Sendable {
        let type = "thread.stop"
        let commandId = UUID().uuidString.lowercased()
        let threadId: String
        let reason: String?
    }

    /// `runtime-request.respond` with an approval decision (`accept`, `acceptForSession`,
    /// `acceptAlways`, `decline`, `cancel`).
    public struct Respond: Encodable, Sendable {
        let type = "runtime-request.respond"
        let commandId = UUID().uuidString.lowercased()
        let threadId: String
        let requestId: String
        let decision: String
    }

    public static func rename(thread: String, title: String) -> Rename { Rename(threadId: thread, title: title) }
    public static func pin(thread: String, _ pinned: Bool) -> Plain {
        Plain(type: pinned ? "thread.pin" : "thread.unpin", threadId: thread)
    }
    public static func mute(thread: String, _ muted: Bool) -> Tag { Tag(threadId: thread, tag: EngineThreadRow.mutedTag, tagged: muted) }
    public static func stop(thread: String, reason: String? = nil) -> Stop { Stop(threadId: thread, reason: reason) }
    public static func respond(thread: String, request: String, decision: String) -> Respond {
        Respond(threadId: thread, requestId: request, decision: decision)
    }
}

/// The engine's thread list, kept current from `orchestration.subscribeShell` while the engine
/// runs: the app's native chat actions read a thread's title, pin and mute here, and its
/// notifications follow ``changes()``.
///
/// It never starts the engine: it follows the sidecar's states (an agent pane or the Chief starts
/// it). Each ready engine gets a new link and a subscription; a subscription that ends while the
/// engine stays ready (a dropped link, a refused upgrade, a defect) subscribes again after
/// ``resubscribeAfter``. While the engine is not ready the list is empty.
public actor EngineThreads {
    public nonisolated enum Change: Sendable {
        /// A fresh snapshot: every row (after a connect).
        case snapshot([EngineThreadRow])
        /// One row changed (`previous` nil for a new thread).
        case updated(previous: EngineThreadRow?, row: EngineThreadRow)
        /// A thread was removed or archived.
        case removed(String)
    }

    public nonisolated let rpc: EngineRPC
    /// The pause before a subscription that ended subscribes again.
    public nonisolated static let resubscribeAfter: Duration = .seconds(2)
    private let sidecar: EngineSidecar
    private let clock: any Clock<Duration>
    private var rows: [String: EngineThreadRow] = [:]
    private var watchers: [UUID: AsyncStream<Change>.Continuation] = [:]
    private var runner: Task<Void, Never>?

    /// - Parameter clock: Times the pause before a new subscription (a test passes its own).
    public init(engine: EngineService, clock: any Clock<Duration> = ContinuousClock()) {
        rpc = EngineRPC(source: engine, clock: clock)
        sidecar = engine.sidecar
        self.clock = clock
    }

    /// True while the engine runs and answers. A native action checks it first, so it never starts
    /// the engine (``EngineRPC`` starts it on its first call).
    public func engineIsReady() async -> Bool {
        if case .ready = await sidecar.currentState { return true }
        return false
    }

    /// Starts following the engine (once).
    public func start() {
        guard runner == nil else { return }
        let sidecar = sidecar
        // task-owner: this list's, for the app's life (one engine)
        runner = Task { [weak self] in
            var follow: Task<Void, Never>?
            for await state in await sidecar.states() {
                guard let self else { return }
                follow?.cancel()
                follow = nil
                // A new engine (or none) gets a new link: the old socket may still look open.
                await self.rpc.close()
                await self.reset()
                if case .ready = state {
                    // task-owner: one shell subscription per ready engine; the next state cancels it
                    follow = Task { await self.follow() }
                }
            }
            follow?.cancel()
        }
    }

    /// The thread `id`, as the engine last listed it.
    public func row(_ id: String) -> EngineThreadRow? { rows[id] }

    /// Every change from now on.
    public func changes() -> AsyncStream<Change> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Change>.makeStream(bufferingPolicy: .unbounded)
        watchers[id] = continuation
        continuation.onTermination = { _ in
            // task-owner: one hop onto the list to forget the watcher
            Task { await self.unwatch(id) }
        }
        return stream
    }

    private func unwatch(_ id: UUID) { watchers[id] = nil }

    private func emit(_ change: Change) {
        for continuation in watchers.values { continuation.yield(change) }
    }

    /// The shell subscription while the engine stays ready; the next state cancels it.
    private func follow() async {
        while !Task.isCancelled {
            do {
                let stream = try await rpc.subscribe("orchestration.subscribeShell", EngineEmptyPayload())
                for try await item in stream {
                    apply(item)
                }
            } catch is CancellationError {
                return
            } catch {
                logger.info("engine shell subscription ended: \(String(describing: error), privacy: .public)")
            }
            guard !Task.isCancelled else { return }
            reset()
            // wakeup-allow: a bounded pause (resubscribeAfter, injected clock) before subscribing again to the still-ready engine
            do { try await clock.sleep(for: Self.resubscribeAfter) } catch { return }
        }
    }

    /// Forgets every row (the engine left, or its list is no longer followed).
    private func reset() {
        guard !rows.isEmpty else { return }
        rows = [:]
        emit(.snapshot([]))
    }

    private struct ShellItem: Decodable {
        struct Snapshot: Decodable { let threads: [EngineThreadRow]? }
        let kind: String
        let snapshot: Snapshot?
        let thread: EngineThreadRow?
        let threadId: String?
        let location: String?
    }

    private func apply(_ data: Data) {
        guard let item = try? JSONDecoder().decode(ShellItem.self, from: data) else { return }
        switch item.kind {
        case "snapshot":
            let list = item.snapshot?.threads ?? []
            rows = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
            emit(.snapshot(list))
        case "thread.updated":
            guard let row = item.thread else { return }
            if item.location == "archive" || row.isGone {
                if rows.removeValue(forKey: row.id) != nil { emit(.removed(row.id)) }
            } else {
                let previous = rows.updateValue(row, forKey: row.id)
                emit(.updated(previous: previous, row: row))
            }
        case "thread.removed":
            if let id = item.threadId, rows.removeValue(forKey: id) != nil { emit(.removed(id)) }
        default:
            break
        }
    }
}
