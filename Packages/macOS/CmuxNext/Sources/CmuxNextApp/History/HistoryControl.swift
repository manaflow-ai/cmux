import CmuxNextCompat
import CmuxNextControl
import CmuxNextSettings
import CmuxNextHistory
import CmuxNextHistoryPages
import Foundation

/// `history.list {kind?, text?, limit?, range?}` for `cmux history list`
/// and `cmux history search` (plans/cmux-next/history.md 5.3). The main
/// actor only parses; the merge (SQLite reads, journal reads) runs as a
/// follow-up under the request deadline.
enum HistoryControl {
    static func methods(services: AppServices) -> [ControlMethod] {
        [
            .mainActor("history.list") { [weak services] call in
                let query = try query(from: call.params)
                guard let services else { return .value(.null) }
                return .followUp { await list(services, query) }
            },
        ] + debugMethods(services: services)
    }

    /// `debug.closed_ids` (DEBUG builds only): every closed group the local
    /// daemon records, newest first, as `closed_id`s `history.reopen` takes.
    /// Unlike `history.list` it hides nothing (a blank New Tab page, a chat
    /// with no session yet, a page closed again), so each close the daemon
    /// committed is one id. It answers after a sync barrier: one round trip
    /// to the daemon, then the store has applied every event emitted before
    /// that reply, so the list holds every close committed before the call.
    /// The every-action sweep reads it before and after an input to reopen
    /// exactly the groups that input closed.
    ///
    /// `debug.history_cookie_backups {action: list|delete_all}` (DEBUG builds
    /// only; the router drops `debug.*` in Release): the History page's
    /// Cookie Backups rows (``HistoryCookieBackupsPageProvider``), and their
    /// delete. `delete_all` skips the person's confirmation, so in a DEV build
    /// an agent with the debug socket could delete backups; a Release build
    /// has no such path.
    static func debugMethods(services: AppServices) -> [ControlMethod] {
        #if DEBUG
        return [
            .mainActor("debug.closed_ids") { [weak services] _ in
                guard let services else { throw ControlError.invalidParams("the app is closing") }
                let daemon = services.daemon
                guard daemon.store.servesStateResources, daemon.connection != nil else {
                    throw ControlError(code: "unavailable", message: "the local daemon records no closed history")
                }
                return .followUp { try await closedIDs(daemon) }
            },
            .mainActor("debug.history_cookie_backups") { [weak services] call in
                guard let services else { throw ControlError.invalidParams("the app is closing") }
                let action = call.params["action"]?.stringValue ?? "list"
                guard ["list", "delete_all"].contains(action) else {
                    throw ControlError.invalidParams("action must be list or delete_all")
                }
                let backups = HistoryCookieBackupsPageProvider { [weak services] in services?.browserHost?.driver.cookieBackups.map { b in CookieBackupStore(list: { b.pruneExpired(); return b.summaries().map { .init(restoreID: $0.restoreID, createdAt: $0.createdAt, site: $0.site) } }, remove: { (try? b.remove($0)) != nil }) } }
                return .followUp { await debugCookieBackups(backups, action: action) }
            },
        ]
        #else
        return []
        #endif
    }

    #if DEBUG
    /// `debug.closed_ids`' answer: the daemon's sync barrier, then the store's closed items
    /// (`session.events`), unfiltered.
    @MainActor
    static func closedIDs(_ daemon: DaemonService) async throws -> JSONValue {
        let sequence: UInt64
        do {
            sequence = try await daemon.appliedThroughSyncBarrier()
        } catch {
            throw ControlError(code: "unavailable", message: "the local daemon did not answer the barrier: \(error)")
        }
        return .object([
            "closed_ids": .array(daemon.store.closedItems.map { .string(DaemonClosedHistory.historyID($0.id)) }),
            "sequence": .number(Double(sequence)),
        ])
    }
    #endif

    #if DEBUG
    @MainActor
    static func debugCookieBackups(_ backups: HistoryCookieBackupsPageProvider, action: String) async -> JSONValue {
        if action == "delete_all" { _ = await backups.delete(await backups.list().map(\.restoreID)) }
        return .object([
            "backups": .array(await backups.list().map { .object(["id": .string($0.restoreID), "site": $0.site.map(JSONValue.string) ?? .null]) }),
        ])
    }
    #endif

    static func query(from params: [String: JSONValue]) throws -> HistoryQuery {
        var query = HistoryQuery(limit: 100)
        if let text = params["text"]?.stringValue { query.text = text }
        if let limit = params["limit"]?.intValue { query.limit = max(1, min(limit, 5_000)) }
        if let kind = params["kind"]?.stringValue, kind != "all" {
            guard let parsed = HistoryEntry.Kind(rawValue: kind) else {
                throw ControlError.invalidParams("kind must be one of all, \(HistoryEntry.Kind.allCases.map(\.rawValue).joined(separator: ", "))")
            }
            query.kinds = [parsed]
        }
        if let range = params["range"]?.stringValue {
            guard let parsed = HistoryRange(rawValue: range) else { throw ControlError.invalidParams("range must be hour, today, week, month or all") }
            query.range = parsed
        }
        return query
    }

    @MainActor
    static func list(_ services: AppServices, _ query: HistoryQuery) async -> JSONValue {
        let entries = await services.history.entries(query)
        return .object(["entries": .array(entries.map(json))])
    }

    static func json(_ entry: HistoryEntry) -> JSONValue {
        var object: [String: JSONValue] = [
            "id": .string(entry.id), "kind": .string(entry.kind.rawValue),
            "time": .string(ISO8601DateFormatter().string(from: entry.time)), "title": .string(entry.title),
            "available": .bool(entry.isAvailable),
        ]
        if let detail = entry.detail { object["detail"] = .string(detail) }
        if let machine = entry.machineName { object["machine"] = .string(machine) }
        switch entry.payload {
        case .page(let url, let profile):
            object["url"] = .string(url)
            object["browser_profile"] = .string(profile)
        case .location(let location, let isCurrent):
            object["tab"] = .string(location.key.tab)
            object["workspace"] = .string(location.workspace)
            object["current"] = .bool(isCurrent)
        case .closed(let item):
            object["closed_id"] = .string(item.id)
            if let url = item.url { object["url"] = .string(url) }
            if let cwd = item.cwd { object["cwd"] = .string(cwd) }
        case .agent(let session):
            object["provider"] = .string(session.provider)
            object["session_id"] = .string(session.sessionID)
            object["running"] = .bool(session.endedAt == nil)
            if let cwd = session.cwd { object["cwd"] = .string(cwd) }
            if let command = session.resumeCommand { object["resume_command"] = .string(command) }
        case .command(let command):
            if let text = command.command { object["command"] = .string(text) }
            if let cwd = command.cwd { object["cwd"] = .string(cwd) }
            if let code = command.exitCode { object["exit_code"] = .number(Double(code)) }
        }
        return .object(object)
    }
}
