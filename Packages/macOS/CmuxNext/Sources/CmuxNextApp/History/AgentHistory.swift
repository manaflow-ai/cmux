import CmuxNextDaemon
import CmuxNextHistory
import Foundation
import os

/// Agent sessions from each connected machine's session journal
/// (plans/cmux-next/history.md 2, `agent`) for the vault, the agents palette
/// page and resume by id: every machine, with each session's tab and
/// terminal, which the local daemon's merged history (`history.entries.list`)
/// does not carry. The History page reads agents from the daemon. This keeps
/// one `AgentSessionFold` per machine and reads only the records after its
/// cursor when a caller asks (`refresh`), so nothing polls.
final class AgentHistory {
    private unowned let services: AppServices
    var folds: [String: AgentSessionFold] = [:] { didSet { cachedSessions = nil } } // per machine (tests fill one)
    private var cachedSessions: (hidden: HiddenHistory, sessions: [AgentSession])?
    private var generations: [String: String] = [:]
    private var refreshing: Task<Void, Never>?
    /// Hidden by Clear History or Remove from History (the journal is
    /// append-only); the daemon history module writes the hides.
    let hidden: HiddenHistoryStore
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "history")

    init(services: AppServices, hidden: HiddenHistoryStore) { (self.services, self.hidden) = (services, hidden) }

    /// Reads new agent records from every connected machine with the session journal; concurrent calls share one read.
    func refresh() async {
        if let refreshing { return await refreshing.value }
        let task = Task { [weak self] in _ = await self?.readAll() }
        refreshing = task
        await task.value
        refreshing = nil
    }

    private func readAll() async {
        for daemon in services.machines.daemons where daemon.supports("session-journal-v1") {
            guard case .connected = daemon.store.connectionState, let endpoint = try? await daemon.endpoint() else { continue }
            let machine = daemon.machineID
            let fold = folds[machine] ?? AgentSessionFold(machine: machine)
            let cursor = generations[machine].map { (generation: $0, sequence: fold.cursor) }
            do {
                let result = try await SessionJournalRead.shared.read(socketPath: endpoint.socketPath, kinds: AgentSessionFold.journalKinds,
                                                               cursor: fold.cursor > 0 ? cursor : nil)
                let decoded = await Self.decodeRecords(result.records)
                apply(decoded, generation: result.generation, machine: machine)
            } catch {
                logger.info("agent history: journal read on \(machine, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                // A new daemon session (restart) invalidates the cursor.
                generations[machine] = nil
                folds[machine] = nil
            }
        }
    }

    @concurrent nonisolated private static func decodeRecords(_ records: [Data]) async -> [AgentJournalRecord] {
        let decoder = JSONDecoder()
        return records.compactMap { try? decoder.decode(AgentJournalRecord.self, from: $0) }
    }

    private func apply(_ records: [AgentJournalRecord], generation: String?, machine: String) {
        var fold = folds[machine] ?? AgentSessionFold(machine: machine)
        if let generation, let known = generations[machine], known != generation { fold = AgentSessionFold(machine: machine) }
        fold.apply(records)
        folds[machine] = fold
        if let generation { generations[machine] = generation }
    }

    /// Every known session, newest activity first, minus hidden ones (cached per fold/hidden state).
    var sessions: [AgentSession] {
        let hiddenDocument = hidden.document
        if let cached = cachedSessions, cached.hidden == hiddenDocument { return cached.sessions }
        let sorted = folds.values.flatMap(\.ordered)
            .filter { !hiddenDocument.hides($0.qualifiedID, activeAt: $0.lastActivityAt, kind: "agent") }
            .sorted { $0.lastActivityAt > $1.lastActivityAt }
        cachedSessions = (hiddenDocument, sorted)
        return sorted
    }

    func session(id: String) -> AgentSession? { sessions.first { $0.sessionID == id || $0.qualifiedID == id } }
}
