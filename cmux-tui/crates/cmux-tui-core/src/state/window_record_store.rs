//! Window records: personal state with a single writer per record
//! (plans/cmux-next/OWNERSHIP-PRINCIPLES.md "Single writer per entity").
//!
//! One record per app window, keyed `(install_id, window_id)`, owned by the
//! install that hosts the window (`owner = install_id`). Every write is a
//! compare-and-swap on the record's own revision, so two windows (or two
//! Macs) saving at once never overwrite each other and never contend on one
//! shared document.
//!
//! Migration: the app's `windows` frontend projection (frontend `cmux-next`,
//! scope `personal`) is copied once, at the first open of a registry that
//! has these tables, into records owned by [`PLACEHOLDER_INSTALL_ID`]. The
//! app adopts one on its first `window_record.put` of the same `window_id`:
//! the placeholder row moves to the putting install, its revision continues,
//! and the change batch deletes the placeholder record and upserts the
//! adopted one. `window_record.delete` drops a placeholder record the app
//! does not adopt. The projection itself stays readable and writable for
//! older apps; after the migration the two are not kept in sync.
//!
//! A record's lists are parts: rows of their own, written one entry at a
//! time by a patch (`window_record_parts.rs`, `window_record_patch.rs`). The
//! row here is then the record's head. A record put whole (an app without
//! patches) is at most [`MAX_RECORD_BYTES`]; a record in parts has no limit.
//!
//! Gap: the owner is not authenticated yet. The daemon trusts the
//! `install_id` a request names (client-enforced single writer) until
//! connections carry an authenticated install identity.

use std::collections::HashSet;

use rusqlite::{Connection, OptionalExtension, Transaction, params};
use serde_json::{Value, json};

/// The resource kind of window records on `session.events`.
pub(crate) const RESOURCE: &str = "window_record";
/// The largest record body, in serialized JSON bytes.
///
/// A record lists every workspace of its window (`workspace_keys`, 39 bytes
/// for each UUID key) and the selected tab of each pane the window showed
/// (`selected_tabs`, 87 bytes each), so its size grows with the window: a
/// window of 1,451 workspaces had a record of 65,389 bytes (45 bytes for
/// each workspace) and passed the 64 KiB this bound was before, which froze
/// its stored record. At 1 MiB a window holds about 23,000 workspaces at
/// that mix, and 8,300 when every workspace also has a pane with a selected
/// tab (126 bytes for each).
///
/// What the bound is for, and why it is not larger: no caller sets a
/// record's size but its own app, the daemon keeps each accepted record
/// twice (its row and the journal record of the put), and every reader of
/// `window_record.list`, of a session snapshot and of `session.events` gets
/// it whole. A put and its answer must also fit one resource message with
/// room to spare ([`crate::resource::MAX_MESSAGE_BYTES`], 4 MiB).
/// `window_record.list` and a session snapshot answer every record in one
/// message with no paging, so their size is the sum of the records: 16
/// windows at the bound are past the 16 MiB a Python or Java client reads.
/// A record past the bound is refused with [`record_too_large`], never cut.
pub(crate) use cmux_tui_runtime::window_record_parts::MAX_RECORD_BYTES;
/// Owner of the records migrated from the `windows` projection until an app
/// adopts them. Reserved: no request may put under it.
pub(crate) use cmux_tui_runtime::window_record_parts::PLACEHOLDER_INSTALL_ID;
/// `details.extra.reason_code` of the refusal of a record past
/// [`MAX_RECORD_BYTES`].
pub(crate) const RECORD_TOO_LARGE: &str = "record_too_large";

/// The refusal of a put whose record has `bytes` bytes, past
/// [`MAX_RECORD_BYTES`]: `operation.failed`, not retryable, with the size
/// and the limit in `details.extra`. The same record is refused again, so a
/// writer must not send it again unchanged.
pub(crate) fn record_too_large(operation: &str, bytes: usize) -> crate::resource::ResourceError {
    crate::resource::ResourceError::operation_failed(
        operation,
        format!("the window record has {bytes} bytes; the limit is {MAX_RECORD_BYTES}"),
        json!({
            "reason_code": RECORD_TOO_LARGE,
            "bytes": bytes,
            "limit": MAX_RECORD_BYTES,
        }),
    )
}
const MIGRATED_META_KEY: &str = "window_records_v1";
const PROJECTION_FRONTEND: &str = "cmux-next";
const PROJECTION_SCOPE: &str = "personal";
const PROJECTION_SUBJECT: &str = "windows";

pub(crate) fn create_window_record_schema(transaction: &Transaction<'_>) -> anyhow::Result<()> {
    transaction.execute_batch(
        "CREATE TABLE IF NOT EXISTS window_records (
           install_id TEXT NOT NULL,
           window_id TEXT NOT NULL,
           owner TEXT NOT NULL,
           revision INTEGER NOT NULL CHECK(revision >= 1),
           record_json TEXT NOT NULL,
           updated_at_ms INTEGER NOT NULL CHECK(updated_at_ms >= 0),
           PRIMARY KEY(install_id, window_id)
         );",
    )?;
    super::window_record_parts::create_window_record_parts_schema(transaction)?;
    Ok(())
}

/// Validate an install or window id: 1 to 128 bytes of ASCII letters,
/// digits, `-`, `_`, `.` or `:` (no `/`, which joins the record id).
pub(crate) fn validate_key(field: &str, value: &str) -> anyhow::Result<()> {
    anyhow::ensure!(
        !value.is_empty()
            && value.len() <= 128
            && value.bytes().all(|byte| byte.is_ascii_alphanumeric() || b"-_.:".contains(&byte)),
        "bad request: {field} must be 1 to 128 ASCII letters, digits, '-', '_', '.' or ':'"
    );
    Ok(())
}

/// The public id of one record on `session.events`.
pub(crate) fn record_id(install_id: &str, window_id: &str) -> String {
    format!("{install_id}/{window_id}")
}

pub(crate) struct StoredRecord {
    pub(crate) revision: u64,
    pub(crate) snapshot: Value,
}

fn snapshot_value(
    install_id: &str,
    window_id: &str,
    owner: &str,
    revision: u64,
    record_json: &str,
    updated_at_ms: u64,
) -> anyhow::Result<Value> {
    Ok(json!({
        "id": record_id(install_id, window_id),
        "install_id": install_id,
        "window_id": window_id,
        "owner": owner,
        "revision": revision.to_string(),
        "record": serde_json::from_str::<Value>(record_json)?,
        "updated_at_ms": updated_at_ms.to_string(),
    }))
}

type Row = (String, String, String, i64, String, i64);

fn row(row: &rusqlite::Row<'_>) -> rusqlite::Result<Row> {
    Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?, row.get(4)?, row.get(5)?))
}

fn stored(row: Row) -> anyhow::Result<StoredRecord> {
    let (install_id, window_id, owner, revision, record_json, updated_at_ms) = row;
    let revision = u64::try_from(revision)?;
    Ok(StoredRecord {
        revision,
        snapshot: snapshot_value(
            &install_id,
            &window_id,
            &owner,
            revision,
            &record_json,
            u64::try_from(updated_at_ms)?,
        )?,
    })
}

const COLUMNS: &str = "install_id, window_id, owner, revision, record_json, updated_at_ms";

/// One record, if stored.
pub(crate) fn record(
    connection: &Connection,
    install_id: &str,
    window_id: &str,
) -> anyhow::Result<Option<StoredRecord>> {
    connection
        .query_row(
            &format!(
                "SELECT {COLUMNS} FROM window_records WHERE install_id = ?1 AND window_id = ?2"
            ),
            params![install_id, window_id],
            row,
        )
        .optional()?
        .map(stored)
        .transpose()
}

/// Every record of every install, ordered by install then window. A record
/// in parts is read as a reader of a whole record expects it
/// ([`readable_record`](super::window_record_parts::readable_record)).
pub(crate) fn record_snapshots(connection: &Connection) -> anyhow::Result<Vec<Value>> {
    use super::window_record_parts as parts;
    let mut statement = connection
        .prepare(&format!("SELECT {COLUMNS} FROM window_records ORDER BY install_id, window_id"))?;
    let rows = statement.query_map([], row)?.collect::<Result<Vec<_>, _>>()?;
    rows.into_iter()
        .map(|row| {
            let (install_id, window_id) = (row.0.clone(), row.1.clone());
            let mut snapshot = stored(row)?.snapshot;
            if let Some(head) = snapshot.get("record").filter(|record| parts::in_parts(record)) {
                let record = parts::readable_record(connection, &install_id, &window_id, head)?;
                set_field(&mut snapshot, "record", record)?;
            }
            Ok(snapshot)
        })
        .collect()
}

/// Set `field` of `value`: a snapshot or a change, which the daemon builds
/// as a JSON object. The write is checked, not indexed: a value that is not
/// an object is an error of the request that met it, never a panic of the
/// daemon.
pub(crate) fn set_field(value: &mut Value, field: &str, to: Value) -> anyhow::Result<()> {
    let Some(fields) = value.as_object_mut() else {
        anyhow::bail!("window record: no field {field} in a value that is not a JSON object");
    };
    fields.insert(field.to_string(), to);
    Ok(())
}

/// Write one record at `revision` (insert or replace) and return its
/// snapshot.
pub(crate) fn write_record(
    transaction: &Transaction<'_>,
    install_id: &str,
    window_id: &str,
    revision: u64,
    record_json: &str,
    updated_at_ms: u64,
) -> anyhow::Result<Value> {
    transaction.execute(
        "INSERT INTO window_records(
           install_id, window_id, owner, revision, record_json, updated_at_ms
         ) VALUES(?1, ?2, ?1, ?3, ?4, ?5)
         ON CONFLICT(install_id, window_id) DO UPDATE SET
           owner = excluded.owner,
           revision = excluded.revision,
           record_json = excluded.record_json,
           updated_at_ms = excluded.updated_at_ms",
        params![
            install_id,
            window_id,
            i64::try_from(revision)?,
            record_json,
            i64::try_from(updated_at_ms)?
        ],
    )?;
    snapshot_value(install_id, window_id, install_id, revision, record_json, updated_at_ms)
}

/// Workspace keys currently docked in any open window record (`docks[].workspace_key`).
///
/// Even when a window record is stored in parts (`window_record_parts`), `open` and `docks` stay
/// in the head `record_json`, so this reads only rows that mention `"docks"`.
pub(crate) fn open_window_docked_workspace_keys(
    connection: &Connection,
) -> anyhow::Result<HashSet<String>> {
    let mut statement = connection.prepare(
        "SELECT record_json FROM window_records WHERE instr(record_json, '\"docks\"') > 0",
    )?;
    let rows = statement.query_map([], |row| row.get::<_, String>(0))?;
    let mut docked = HashSet::new();
    for row in rows {
        let json = row?;
        let Ok(record) = serde_json::from_str::<Value>(&json) else {
            continue;
        };
        if !super::window_records::is_open(&record) {
            continue;
        }
        let Some(docks) = record.get("docks").and_then(Value::as_array) else {
            continue;
        };
        for dock in docks {
            if let Some(key) = dock.get("workspace_key").and_then(Value::as_str) {
                docked.insert(key.to_string());
            }
        }
    }
    Ok(docked)
}

/// Remove one record. Returns whether it existed.
pub(crate) fn delete_record(
    transaction: &Transaction<'_>,
    install_id: &str,
    window_id: &str,
) -> anyhow::Result<bool> {
    Ok(transaction.execute(
        "DELETE FROM window_records WHERE install_id = ?1 AND window_id = ?2",
        params![install_id, window_id],
    )? > 0)
}

/// One-time copy of the `windows` frontend projection into placeholder
/// records. Idempotent: a `meta` flag records it. Windows without a string
/// `id` are skipped; the projection row is left in place.
pub(crate) fn migrate_window_projection(connection: &Connection) -> anyhow::Result<()> {
    let tx = connection.unchecked_transaction()?;
    let migrated = tx
        .query_row("SELECT 1 FROM meta WHERE key = ?1", [MIGRATED_META_KEY], |_| Ok(()))
        .optional()?
        .is_some();
    if !migrated {
        let payload = tx
            .query_row(
                "SELECT payload FROM frontend_projections
                 WHERE frontend = ?1 AND scope = ?2 AND subject_key = ?3",
                params![PROJECTION_FRONTEND, PROJECTION_SCOPE, PROJECTION_SUBJECT],
                |row| row.get::<_, String>(0),
            )
            .optional()?;
        let windows = payload
            .and_then(|payload| serde_json::from_str::<Value>(&payload).ok())
            .and_then(|document| document.get("windows").and_then(Value::as_array).cloned())
            .unwrap_or_default();
        let now = crate::mux::now_ms();
        for window in windows {
            let Some(window_id) = window.get("id").and_then(Value::as_str) else { continue };
            if validate_key("window_id", window_id).is_err() || !window.is_object() {
                continue;
            }
            let record_json = serde_json::to_string(&window)?;
            if record_json.len() > MAX_RECORD_BYTES {
                continue;
            }
            tx.execute(
                "INSERT OR IGNORE INTO window_records(
                   install_id, window_id, owner, revision, record_json, updated_at_ms
                 ) VALUES(?1, ?2, ?1, 1, ?3, ?4)",
                params![PLACEHOLDER_INSTALL_ID, window_id, record_json, i64::try_from(now)?],
            )?;
        }
        tx.execute("INSERT INTO meta(key, value) VALUES(?1, '1')", [MIGRATED_META_KEY])?;
    }
    tx.commit()?;
    Ok(())
}
