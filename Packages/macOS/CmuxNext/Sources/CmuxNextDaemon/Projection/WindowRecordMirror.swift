import Foundation

/// Where the mirror writes window records: the daemon (`StateResourceClient`), or a test's store.
public protocol WindowRecordWriting: Sendable {
    /// The window ids of the install's stored records.
    func windowRecordIDs(installID: String) async throws -> [String]
    /// The stored record of one window with its revision: the install's own, else the placeholder
    /// an older build's windows left for it (the first patch adopts it); nil when there is neither.
    func windowRecordImage(installID: String, windowID: String) async throws -> (image: WindowRecordImage, revision: String)?
    /// Puts the record whole (a daemon without `window-record-patch-v1`; at most 1 MiB).
    func putWindowRecord(installID: String, windowID: String, record: JSONValue) async throws
    /// Applies one patch at `expectedRevision` (nil: no precondition); answers the record's new revision.
    func patchWindowRecord(installID: String, windowID: String, patch: JSONValue, expectedRevision: String?) async throws -> String
    func deleteWindowRecord(installID: String, windowID: String) async throws
}

extension StateResourceClient: WindowRecordWriting {}

/// Mirrors the app's windows into the daemon's window records
/// (`window-records-v1`, plans/cmux-next/reopen-closed.md 4): which
/// workspaces each lists, whether it is open, its front-to-back order, the
/// screen it shows, its selected tab per pane and its focused pane. Closed
/// history names the window each group left from them, and a window that
/// closes becomes a `window` group; readers follow the window's focus from
/// the selection fields (state-ownership.md 3). A record is written only when
/// it changed, and what is written is what changed (`WindowRecordPatch`): a
/// selection change writes one tab of the one window it moved in, whatever
/// the window lists. The window projection stays the restore record.
///
/// A write the daemon refuses is returned to the caller, which fails the save
/// that asked for it: it is not only logged. A write that failed on the way
/// (no connection, a missed deadline) counts as not written, so the next sync
/// reads what the daemon holds and writes the difference again. A record the
/// daemon refused for its content (a whole record past its limit) is returned
/// and logged once, and not sent again until it changes.
public final class WindowRecordMirror {
    /// What this install last wrote of a window's record.
    private enum Written {
        /// The daemon holds a record this run has not read (an earlier run's, or one a write failed on).
        case unread
        case known(WindowRecordImage, revision: String?)
    }

    private var written: [String: Written] = [:]
    /// The record of each window that the daemon refused for its content (``DaemonError/refusesWindowRecord``):
    /// a whole record past 1 MiB, about 23,000 workspaces in one window, for a daemon without patches. The
    /// same record gets the same answer, so it is not sent again; the daemon keeps the window's last
    /// accepted record until one that differs is accepted. Kept for the mirror's life (one app run).
    private var refused: [String: WindowRecordImage] = [:]
    /// Whether this run read the daemon's records of this install once, so
    /// records of windows that are gone (an earlier run) get deleted.
    private var reconciled = false

    public init() {}

    /// The record of `record` as the daemon keeps it.
    static func image(_ record: WindowRecord) -> WindowRecordImage {
        var head: [String: JSONValue] = ["id": .string(record.id), "open": .bool(!record.isClosed),
                                         "order": .number(Double(record.order))]
        if let key = record.workspaceKey { head["workspace_key"] = .string(key.rawValue) }
        // The window's own selection (state-ownership.md 3): the CLI, TUI, iOS and extensions
        // (`window_record.changed`) read the focused tab as `selected_tabs[focused_pane]` of the
        // front open record, not the daemon's shared default.
        if let pane = record.focusedPane { head["focused_pane"] = .string(pane) }
        if let screen = record.screenID { head["screen_id"] = .string(screen.rawValue) }
        // Docked workspaces (cmux#83826): the daemon reads `docks[].workspace_key` from open
        // `window_records` so closing a dock's last pane or tab keeps it empty for the Dock page
        // instead of cascading into a workspace close. Only edge, key and the Dock panel flag are
        // mirrored so resize and hide/show do not write patches. `sidebar_panel` (set once, when
        // the Dock is made) marks the workspace kind `dock` (`workspace-kind-dock-v1`), so the
        // phone, the CLI and Cloud list no Dock made before the kind as a workspace.
        if let docks = record.docks, !docks.isEmpty {
            head["docks"] = .array(docks.map { dock in
                var mirrored: [String: JSONValue] = ["edge": .string(dock.edge), "workspace_key": .string(dock.workspaceKey.rawValue)]
                if dock.isSidebarPanel { mirrored["sidebar_panel"] = .bool(true) }
                return .object(mirrored)
            })
        }
        return WindowRecordImage(head: head, workspaceKeys: record.workspaceKeys.map(\.rawValue),
                                 selectedTabs: record.selectedTabs)
    }

    /// Puts `records` (this install's windows) and deletes the records of windows that are gone.
    /// `patches`: the daemon takes patches (`window-record-patch-v1`). Returns the first write the
    /// daemon refused, nil when every record is stored.
    @discardableResult
    public func sync(_ records: [WindowRecord], installID: String, client: any WindowRecordWriting, patches: Bool = false,
                     log: (String) -> Void) async -> (any Error)? {
        if !reconciled, let stored = try? await client.windowRecordIDs(installID: installID) {
            reconciled = true
            // Known as written, so the loop below deletes the ones no window wants.
            for id in stored where written[id] == nil { written[id] = .unread }
        }
        var failure: (any Error)?
        var wanted: Set<String> = []
        for record in records {
            wanted.insert(record.id)
            let image = Self.image(record)
            if case .known(let last, _) = written[record.id], last == image { continue }
            if refused[record.id] == image { continue }
            do {
                if patches {
                    try await patch(record.id, to: image, installID: installID, client: client)
                } else {
                    try await client.putWindowRecord(installID: installID, windowID: record.id, record: image.whole)
                    written[record.id] = .known(image, revision: nil)
                }
                refused[record.id] = nil
            } catch let error as DaemonError where error.refusesWindowRecord {
                refused[record.id] = image
                log("window_record.put refused, window \(record.id) keeps its last stored record until it changes: \(error)")
                failure = failure ?? error
            } catch {
                // Not written: the next sync reads the daemon's record and writes the difference.
                if written[record.id] != nil || patches { written[record.id] = .unread }
                log("window_record.put failed: \(error)")
                failure = failure ?? error
            }
        }
        for id in Set(refused.keys).subtracting(wanted) { refused[id] = nil }
        for id in Set(written.keys).subtracting(wanted) {
            do {
                try await client.deleteWindowRecord(installID: installID, windowID: id)
                written[id] = nil
            } catch DaemonError.command(_, _, let code, _, _) where code == "resource.not_found" {
                written[id] = nil
            } catch {
                // Kept: the next sync tries the delete again. The windows' own records are stored.
                log("window_record.delete failed: \(error)")
            }
        }
        return failure
    }

    /// Writes the patches that take the daemon's record of `id` to `image`. A record this run has
    /// not read is read first. A patch the daemon refuses for its revision (another writer, a
    /// daemon that lost a write) is answered by one more read and the patches from there.
    private func patch(_ id: String, to image: WindowRecordImage, installID: String,
                       client: any WindowRecordWriting) async throws {
        for attempt in 0..<2 {
            var base: WindowRecordImage?
            var revision: String?
            switch written[id] {
            case .known(let last, let known): (base, revision) = (last, known)
            case .unread, nil:
                if let stored = try await client.windowRecordImage(installID: installID, windowID: id) {
                    (base, revision) = (stored.image, stored.revision)
                } else {
                    revision = "0"
                }
            }
            do {
                for patch in WindowRecordPatch.patches(from: base, to: image) {
                    revision = try await client.patchWindowRecord(installID: installID, windowID: id, patch: patch,
                                                                  expectedRevision: revision)
                }
                written[id] = .known(image, revision: revision)
                return
            } catch DaemonError.command(_, _, let code, _, _) where code == "revision.conflict" && attempt == 0 {
                written[id] = .unread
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
