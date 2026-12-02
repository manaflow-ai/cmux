import CmuxNextAgentPane
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextEngine
import CmuxNextSettings
import Foundation
import os

/// The app's native side of the engine's agent chats (engine threads): the thread list
/// (``EngineThreads``), the RPC link the native chat actions use (rename, pin, mute, stop, move),
/// the chats' notifications and their approval banners.
///
/// One per engine; nil in a build without the engine. It never starts the engine itself: it
/// follows the engine an agent pane or the Chief started.
@MainActor
final class EngineChats {
    nonisolated static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "engine.chats")

    private static var cached: EngineChats?

    /// The engine chats of this app, when it has the engine.
    static var shared: EngineChats? {
        if let cached { return cached }
        guard let engine = AgentTabPaneSource.engineHost?.engine else { return nil }
        let made = EngineChats(engine: engine)
        cached = made
        return made
    }

    let threads: EngineThreads
    var rpc: EngineRPC { threads.rpc }

    /// The engine's threads as last listed, for the actions' titles and the banners (a copy of
    /// ``EngineThreads``' list on the main actor).
    private(set) var rows: [String: EngineThreadRow] = [:]
    /// Called for each changed row after ``rows`` took it (the notifications).
    private var onUpdate: ((_ previous: EngineThreadRow?, _ row: EngineThreadRow) -> Void)?

    private init(engine: EngineService) {
        threads = EngineThreads(engine: engine)
        let threads = threads
        // task-owner: this object's, for the app's life (one engine): starts the list and mirrors it here
        Task { [weak self] in
            let changes = await threads.changes() // before the start: the first snapshot is seen
            await threads.start()
            for await change in changes {
                guard let self else { return }
                self.apply(change)
            }
        }
    }

    private func apply(_ change: EngineThreads.Change) {
        switch change {
        case .snapshot(let list):
            rows = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        case .updated(let previous, let row):
            rows[row.id] = row
            onUpdate?(previous, row)
        case .removed(let id):
            rows[id] = nil
        }
    }

    /// The thread `id`, as the engine last listed it; nil when the engine does not list it (yet).
    func row(_ id: String) -> EngineThreadRow? {
        rows[id]
    }

    /// Every chat that waits on a request (an approval or a question).
    func pendingRows() -> [EngineThreadRow] {
        rows.values.filter { $0.pendingRuntimeRequest != nil }.sorted { $0.id < $1.id }
    }

    /// Sends `command`; the failure in the engine's words. Refused while the engine is not
    /// running: a native action never starts it.
    func dispatch(_ command: some Encodable & Sendable) async throws {
        try await requireEngine()
        try await rpc.dispatch(command)
    }

    /// One engine call, refused while the engine is not running.
    func call<R: Decodable & Sendable>(_ tag: String, _ payload: some Encodable & Sendable, as type: R.Type) async throws -> R {
        try await requireEngine()
        return try await rpc.call(tag, payload, as: type)
    }

    /// One engine call whose answer is not read, refused while the engine is not running.
    func call(_ tag: String, _ payload: some Encodable & Sendable) async throws {
        try await requireEngine()
        _ = try await rpc.call(tag, payload)
    }

    private func requireEngine() async throws {
        guard await threads.engineIsReady() else { throw EngineCallFailure(EngineChatStrings.noEngine) }
    }

    // MARK: - Notifications

    /// Posts the chats' notifications for as long as the app runs: an approval or a question an
    /// agent waits on (a warning, so its banner offers Allow once and Deny,
    /// ``NotificationCenterService/withApproval(of:tab:post:)``), and a finished or failed turn. Only for a
    /// chat a tab of this Mac shows (the notification marks that tab), never for a muted chat or the
    /// Chief's own threads.
    func followNotifications(_ services: AppServices) {
        onUpdate = { [weak services] previous, row in
            guard let services else { return }
            Self.notify(previous: previous, row: row, services: services)
        }
    }

    private static func notify(previous: EngineThreadRow?, row: EngineThreadRow, services: AppServices) {
        guard !row.isChief, !row.isMuted, let notice = notice(previous: previous, row: row) else { return }
        guard let key = services.agentTabs.engineTab(showing: row.id), let surface = services.daemon.store.tab(id: key)?.surface else { return }
        let title = row.title.isEmpty ? EngineChatStrings.untitledChat : row.title
        services.daemon.send("engine chat notification") { connection in
            _ = try await connection.notify(title: title, body: notice.body, level: notice.level, surface: surface,
                                        source: NotificationSource.agent.rawValue)
        }
    }

    /// What changed from `previous` to `row` that the person hears about.
    nonisolated static func notice(previous: EngineThreadRow?, row: EngineThreadRow) -> (body: String, level: NotificationLevel)? {
        if let request = row.pendingRuntimeRequest, request.id != previous?.pendingRuntimeRequest?.id {
            return (row.waitsOnApproval ? EngineChatStrings.waitsOnApproval : EngineChatStrings.waitsOnAnswer, .warning)
        }
        guard previous?.isLive == true, !row.isLive, row.pendingRuntimeRequest == nil else { return nil }
        switch row.status {
        case "failed":
            return (row.lastError.map { EngineChatStrings.failed($0) } ?? EngineChatStrings.failedPlain, .error)
        case "completed":
            let said = row.latestVisibleMessage.flatMap { $0.role == "assistant" ? $0.text : nil }
            return (said.map { String($0.prefix(240)) } ?? EngineChatStrings.finished, .info)
        default:
            return nil
        }
    }
}

/// Answers an engine chat's approval from its banner (Allow once, Deny): the chat's pending tool
/// approval, answered with `runtime-request.respond` while it is still the one pending.
@MainActor
final class EngineApprovalAnswerer: AgentApprovalAnswering {
    private let chats: EngineChats

    init(chats: EngineChats) {
        self.chats = chats
    }

    func pendingApproval(session: String) async -> AgentApproval? {
        guard let row = chats.row(session), row.waitsOnApproval, let request = row.pendingRuntimeRequest else { return nil }
        return AgentApproval(session: session, permission: request.id, digest: request.id,
                             summary: EngineChatStrings.approvalSummary(kind: request.kind), alwaysOffered: false)
    }

    func answer(_ approval: AgentApproval, allow: Bool) async -> Bool {
        guard let row = chats.row(approval.session), row.pendingRuntimeRequest?.id == approval.permission else { return false }
        do {
            try await chats.dispatch(EngineThreadCommand.respond(thread: approval.session, request: approval.permission,
                                                                 decision: allow ? "accept" : "decline"))
            return true
        } catch {
            EngineChats.logger.error("approval answer failed: \(String(describing: error), privacy: .public)")
            return false
        }
    }
}
