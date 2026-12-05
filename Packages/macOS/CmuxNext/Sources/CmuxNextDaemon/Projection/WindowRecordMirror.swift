import Foundation

/// Mirrors the app's windows into the daemon's window records
/// (`window-records-v1`, plans/cmux-next/reopen-closed.md 4): which
/// workspaces each lists, whether it is open, its front-to-back order, the
/// screen it shows, its selected tab per pane and its focused pane. Closed
/// history names the window each group left from them, and a window that
/// closes becomes a `window` group; readers follow the window's focus from
/// the selection fields (state-ownership.md 3). A record is written only when
/// it changed, so a selection change writes the one window it moved in; the
/// window projection stays the restore record. A failed write is logged and
/// tried again on the next sync.
public final class WindowRecordMirror {
    /// The records this install last put, by window id: written again only when they change.
    private var written: [String: JSONValue] = [:]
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
        for (id, record) in wanted where written[id] != record {
            do {
                try await client.putWindowRecord(installID: installID, windowID: id, record: record)
                written[id] = record
            } catch {
                log("window_record.put failed: \(error)")
            }
        }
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
