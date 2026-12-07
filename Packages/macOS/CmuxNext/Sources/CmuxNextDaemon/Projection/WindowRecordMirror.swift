import Foundation

/// Mirrors the app's windows into the daemon's window records
/// (`window-records-v1`, plans/cmux-next/reopen-closed.md 4): which
/// workspaces each lists, whether it is open, its front-to-back order, the
/// screen it shows, its selected tab per pane and its focused pane. Closed
/// history names the window each group left from them, and a window that
/// closes becomes a `window` group; readers follow the window's focus from
/// the selection fields (state-ownership.md 3). A record is written only when
/// it changed, so a selection change writes the one window it moved in; the
/// window projection stays the restore record. A write that failed on the
/// way (no connection, a missed deadline) is logged and tried again on the
/// next sync. A record the daemon refused for its size is logged once and
/// not put again until it changes.
public final class WindowRecordMirror {
    /// The records this install last put, by window id: written again only when they change.
    private var written: [String: JSONValue] = [:]
    /// The record of each window that the daemon refused for its content (``DaemonError/refusesWindowRecord``):
    /// past 1 MiB, about 23,000 workspaces in one window. The same record gets the same answer, so
    /// it is not sent again; the daemon keeps the window's last accepted record until one that
    /// differs is accepted. Forgotten when the connection changes: another daemon may have another limit.
    private var refused: [String: JSONValue] = [:]
    private var refusedBy: ObjectIdentifier?
    /// Whether this run read the daemon's records of this install once, so
    /// records of windows that are gone (an earlier run) get deleted.
    private var reconciled = false

    public init() {}

    /// Puts `records` (this install's windows) and deletes the records of windows that are gone.
    public func sync(_ records: [WindowRecord], installID: String, client: StateResourceClient,
                     log: (String) -> Void) async {
        if !reconciled, let stored = try? await client.windowRecordIDs(installID: installID) {
            reconciled = true
            // Known as written, so the loop below deletes the ones no window wants.
            for id in stored where written[id] == nil { written[id] = .null }
        }
        if refusedBy != ObjectIdentifier(client.connection) {
            refusedBy = ObjectIdentifier(client.connection)
            refused = [:]
        }
        var wanted: [String: JSONValue] = [:]
        for record in records {
            var fields: [String: JSONValue] = ["id": .string(record.id), "open": .bool(!record.isClosed),
                                               "workspace_keys": .array(record.workspaceKeys.map { .string($0.rawValue) })]
            if let key = record.workspaceKey { fields["workspace_key"] = .string(key.rawValue) }
            // The window's own selection (state-ownership.md 3): the CLI, TUI, iOS and extensions
            // (`window_record.changed`) read the focused tab as `selected_tabs[focused_pane]` of the
            // front open record, not the daemon's shared default.
            fields["order"] = .number(Double(record.order))
            fields["selected_tabs"] = .object(record.selectedTabs.mapValues { .string($0) })
            if let pane = record.focusedPane { fields["focused_pane"] = .string(pane) }
            if let screen = record.screenID { fields["screen_id"] = .string(screen.rawValue) }
            wanted[record.id] = .object(fields)
        }
        for (id, record) in wanted where written[id] != record && refused[id] != record {
            do {
                try await client.putWindowRecord(installID: installID, windowID: id, record: record)
                written[id] = record
                refused[id] = nil
            } catch let error as DaemonError where error.refusesWindowRecord {
                refused[id] = record
                log("window_record.put refused, window \(id) keeps its last stored record until it changes: \(error)")
            } catch {
                log("window_record.put failed: \(error)")
            }
        }
        for id in Set(refused.keys).subtracting(wanted.keys) { refused[id] = nil }
        for id in Set(written.keys).subtracting(wanted.keys) {
            do {
                try await client.deleteWindowRecord(installID: installID, windowID: id)
                written[id] = nil
            } catch DaemonError.command(_, _, let code, _, _) where code == "resource.not_found" {
                written[id] = nil
            } catch {
                // Kept: the next sync tries the delete again.
                log("window_record.delete failed: \(error)")
            }
        }
    }
}

extension DaemonError {
    /// The daemon refused a `window_record.put` for the record itself, so the same record is
    /// refused again: `operation.failed` with `details.extra.reason_code` `record_too_large` (the
    /// record's `bytes` are past the `limit`), or `validation.invalid` (a daemon from before that
    /// code, whose limit was 64 KiB).
    var refusesWindowRecord: Bool {
        guard case .command(_, _, let code, let details, _) = self else { return false }
        return code == "validation.invalid"
            || (code == "operation.failed" && details?["extra"]?["reason_code"]?.stringValue == "record_too_large")
    }
}
