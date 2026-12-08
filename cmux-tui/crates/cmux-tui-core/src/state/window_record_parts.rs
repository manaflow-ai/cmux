//! The parts of a window record: its lists, one row for each entry.
//!
//! A window record held the window's lists whole (`workspace_keys`, the
//! workspaces its sidebar lists; `selected_tabs`, the selected tab of each
//! pane it showed), and the app put the whole record on each change. The
//! record had a 64 KiB limit, which a window of about 1,475 workspaces
//! reached: the put was refused and the window's record stopped changing.
//! The limit is 1 MiB now (`window_record_store.rs`), about 23,000
//! workspaces, and each put of a whole record still writes it whole, twice
//! (its row and its journal record).
//!
//! A record in parts keeps its small fields in its `window_records` row (the
//! head, marked `"parts": 1`) and each entry of a list as one row here. A
//! patch (`window_record.put` with `patch`) writes the head and the rows it
//! names, so what a change writes does not grow with the lists, and the
//! lists have no size limit.
//!
//! # Order
//!
//! `workspace_keys` is ordered by `rank`, a sparse position: an entry put
//! before another takes the middle of the gap, an entry put first or last
//! takes a whole gap beyond the end. When a gap is used up, the entries
//! around it get new ranks ([`open_gap`]): a run of rows that depends on
//! how many entries were put at that one place, not on the list's size.
//!
//! # An older daemon
//!
//! An older daemon reads only the head row. So that a rollback loses
//! nothing while the record fits the old limit, a daemon that stops writes
//! the lists into each head whose whole record is at most
//! [`MAX_RECORD_BYTES`] ([`write_whole_copies`]); the rows here stay the
//! truth for this daemon, which drops that copy at the record's next patch.
//! A record over the limit has no whole form an older daemon accepts: it
//! reads the head, a window that lists nothing.

use std::collections::BTreeMap;

use rusqlite::{Connection, OptionalExtension, Transaction, params};
use serde_json::{Map, Value, json};

use super::window_record_store::MAX_RECORD_BYTES;

/// The head field that marks a record in parts; its value is
/// [`PARTS_FORMAT_VERSION`].
pub(crate) const PARTS_FIELD: &str = "parts";
/// The version of the stored form of a record in parts: the head row and
/// the rows of `window_record_parts`
/// (`cmux-tui/persisted-formats/formats.toml`, `window-record-parts`).
pub(crate) const PARTS_FORMAT_VERSION: u32 = 1;
/// The gap between the ranks of two entries put one after the other.
const RANK_GAP: i64 = 1 << 32;
/// The smallest gap [`open_gap`] leaves between two entries.
const RANK_MIN_GAP: i64 = 1 << 16;
/// The entries [`open_gap`] ranks again at first; doubled while they are too close.
const RERANK_RUN: i64 = 64;
/// The most entries one page of [`entries_page`] answers.
pub(crate) const MAX_PAGE_ENTRIES: usize = 1024;
/// The most list operations one patch may hold.
pub(crate) const MAX_PATCH_OPERATIONS: usize = 1024;

/// How a part keeps its entries.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum PartKind {
    /// Keys in an order; the record field is an array of the keys.
    Ordered,
    /// Keys with a string value; the record field is an object.
    Map,
}

/// The lists of a record that are kept as parts, by record field. Any
/// other field of a record is a field of its head.
pub(crate) const PARTS: [(&str, PartKind); 4] = [
    ("workspace_keys", PartKind::Ordered),
    ("selected_tabs", PartKind::Map),
    ("focused_panes", PartKind::Map),
    ("workspace_machines", PartKind::Map),
];

/// Parts a reader asks for by name (`window_record.list {part}`) and a
/// patch writes (`window-record-patch-v2`): what the app that owns the
/// window needs to open it again, the pane last focused in each workspace
/// and the machine of each workspace that is not on this Mac. A record in
/// parts read whole never carries them, so it is what it was before them
/// and reaches its size limit no sooner. No app puts them whole; a
/// placeholder record (the one-time copy of the app's saved windows) states
/// them as fields, and they become rows with its other lists when a patch
/// adopts it ([`split_record`]).
pub(crate) const PAGED_PARTS: [&str; 2] = ["focused_panes", "workspace_machines"];

/// Whether the whole record carries `part`.
pub(crate) fn in_whole_record(part: &str) -> bool {
    !PAGED_PARTS.contains(&part)
}

/// The parts the whole record carries, as the SQL list the whole reads name
/// ([`whole_part_counts`], [`lists`]): they read no row of a paged part. A
/// test holds it equal to [`PARTS`] without [`PAGED_PARTS`].
macro_rules! whole_parts_sql {
    () => {
        "('workspace_keys', 'selected_tabs')"
    };
}
/// The list as a value, for the test that holds it equal to the parts: the
/// statements take the macro, so no other code names this.
#[cfg(test)]
pub(crate) const WHOLE_PARTS_SQL: &str = whole_parts_sql!();

pub(crate) fn part_kind(part: &str) -> Option<PartKind> {
    PARTS.iter().find(|(name, _)| *name == part).map(|(_, kind)| *kind)
}

pub(crate) fn create_window_record_parts_schema(
    transaction: &Transaction<'_>,
) -> anyhow::Result<()> {
    transaction.execute_batch(
        "CREATE TABLE IF NOT EXISTS window_record_parts (
           install_id TEXT NOT NULL,
           window_id TEXT NOT NULL,
           part TEXT NOT NULL,
           key TEXT NOT NULL,
           value TEXT NOT NULL,
           rank INTEGER NOT NULL,
           PRIMARY KEY(install_id, window_id, part, key)
         ) WITHOUT ROWID;
         CREATE INDEX IF NOT EXISTS window_record_parts_by_rank
           ON window_record_parts(install_id, window_id, part, rank);
         CREATE INDEX IF NOT EXISTS window_record_parts_by_key
           ON window_record_parts(part, key);",
    )?;
    Ok(())
}

/// Whether a stored record is in parts.
pub(crate) fn in_parts(record: &Value) -> bool {
    record.get(PARTS_FIELD).is_some()
}

/// The head of `record`: the record without its lists, marked as in parts.
pub(crate) fn head_of(record: &Value) -> Value {
    let mut head = record.as_object().cloned().unwrap_or_default();
    for (part, _) in PARTS {
        head.remove(part);
    }
    head.insert(PARTS_FIELD.into(), json!(PARTS_FORMAT_VERSION));
    Value::Object(head)
}

/// Remove each entry of a record's parts. Returns the rows removed.
pub(crate) fn delete_parts(
    transaction: &Transaction<'_>,
    install_id: &str,
    window_id: &str,
) -> anyhow::Result<usize> {
    Ok(transaction.execute(
        "DELETE FROM window_record_parts WHERE install_id = ?1 AND window_id = ?2",
        params![install_id, window_id],
    )?)
}

/// Move the parts of a record to another install (the adoption of a
/// placeholder record).
pub(crate) fn move_parts(
    transaction: &Transaction<'_>,
    from_install: &str,
    to_install: &str,
    window_id: &str,
) -> anyhow::Result<()> {
    transaction.execute(
        "UPDATE window_record_parts SET install_id = ?2 WHERE install_id = ?1 AND window_id = ?3",
        params![from_install, to_install, window_id],
    )?;
    Ok(())
}

/// Write the lists of a whole `record` as parts, in place of the parts the
/// record had: each part the record states as a field, the ones a reader
/// pages by name too, so the patch that follows changes entries the record
/// held and loses none. A whole record is at most [`MAX_RECORD_BYTES`], so
/// this writes a bounded number of rows.
pub(crate) fn split_record(
    transaction: &Transaction<'_>,
    install_id: &str,
    window_id: &str,
    record: &Value,
) -> anyhow::Result<()> {
    delete_parts(transaction, install_id, window_id)?;
    let mut insert = transaction.prepare_cached(
        "INSERT OR REPLACE INTO window_record_parts(install_id, window_id, part, key, value, rank)
         VALUES(?1, ?2, ?3, ?4, ?5, ?6)",
    )?;
    for (part, kind) in PARTS {
        match (kind, record.get(part)) {
            (PartKind::Ordered, Some(Value::Array(keys))) => {
                let mut rank = 0_i64;
                for key in keys.iter().filter_map(Value::as_str) {
                    insert.execute(params![install_id, window_id, part, key, "", rank])?;
                    rank = rank.saturating_add(RANK_GAP);
                }
            }
            (PartKind::Map, Some(Value::Object(entries))) => {
                for (key, value) in entries {
                    if let Some(value) = value.as_str() {
                        insert.execute(params![install_id, window_id, part, key, value, 0_i64])?;
                    }
                }
            }
            _ => {}
        }
    }
    Ok(())
}

/// The entries and the bytes of each part the whole record carries
/// (`whole_parts_sql!`): the parts a reader pages by name are not read here.
fn whole_part_counts(
    connection: &Connection,
    install_id: &str,
    window_id: &str,
) -> anyhow::Result<BTreeMap<String, (u64, usize)>> {
    let mut statement = connection.prepare_cached(concat!(
        "SELECT part, COUNT(*),
                SUM(length(CAST(key AS BLOB)) + length(CAST(value AS BLOB))
                    + CASE WHEN value = '' THEN 3 ELSE 6 END)
         FROM window_record_parts
         WHERE install_id = ?1 AND window_id = ?2 AND part IN ",
        whole_parts_sql!(),
        " GROUP BY part"
    ))?;
    let rows = statement
        .query_map(params![install_id, window_id], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, i64>(1)?, row.get::<_, i64>(2)?))
        })?
        .collect::<Result<Vec<_>, _>>()?;
    let mut counts = BTreeMap::new();
    for (part, count, bytes) in rows {
        counts.insert(part, (u64::try_from(count)?, usize::try_from(bytes)?));
    }
    Ok(counts)
}

/// The entries of each part the whole record carries, as the record's
/// fields. The parts a reader pages by name are not read: a whole read of a
/// window costs what its two lists hold, whatever the app keeps beside them.
fn lists(
    connection: &Connection,
    install_id: &str,
    window_id: &str,
) -> anyhow::Result<Map<String, Value>> {
    let mut statement = connection.prepare_cached(concat!(
        "SELECT part, key, value FROM window_record_parts
         WHERE install_id = ?1 AND window_id = ?2 AND part IN ",
        whole_parts_sql!(),
        " ORDER BY part, rank, key"
    ))?;
    let rows = statement
        .query_map(params![install_id, window_id], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?, row.get::<_, String>(2)?))
        })?
        .collect::<Result<Vec<_>, _>>()?;
    let mut fields = Map::new();
    for (part, key, value) in rows.into_iter().filter(|(part, _, _)| in_whole_record(part)) {
        match part_kind(&part) {
            Some(PartKind::Ordered) => {
                if let Some(keys) = fields.entry(part).or_insert_with(|| json!([])).as_array_mut() {
                    keys.push(Value::String(key));
                }
            }
            Some(PartKind::Map) => {
                if let Some(entries) =
                    fields.entry(part).or_insert_with(|| json!({})).as_object_mut()
                {
                    entries.insert(key, Value::String(value));
                }
            }
            None => {}
        }
    }
    Ok(fields)
}

/// The record a reader gets for a stored `head` in parts: the whole record,
/// as a put of it whole holds it, while it is at most [`MAX_RECORD_BYTES`]
/// (what a reader of a whole record could ever get), else the head (marked
/// `parts`) with `parts_omitted`, the entries of each
/// part it leaves out ([`entries_page`] reads them).
pub(crate) fn readable_record(
    connection: &Connection,
    install_id: &str,
    window_id: &str,
    head: &Value,
) -> anyhow::Result<Value> {
    let head = head_of(head).as_object().cloned().unwrap_or_default();
    let counts = whole_part_counts(connection, install_id, window_id)?;
    let head_bytes = serde_json::to_string(&head)?.len();
    // The rows' sizes say whether the whole record can fit, before it is read.
    let list_bytes = counts.values().fold(0_usize, |sum, (_, bytes)| sum.saturating_add(*bytes));
    if head_bytes.saturating_add(list_bytes) <= MAX_RECORD_BYTES {
        // The whole record is what a whole put of it holds: no marker.
        let mut whole = head.clone();
        whole.remove(PARTS_FIELD);
        // A reader of a whole record finds each list, an empty one too.
        whole.insert("workspace_keys".into(), json!([]));
        whole.insert("selected_tabs".into(), json!({}));
        whole.extend(lists(connection, install_id, window_id)?);
        let whole = Value::Object(whole);
        if serde_json::to_string(&whole)?.len() <= MAX_RECORD_BYTES {
            return Ok(whole);
        }
    }
    let mut record = head;
    let omitted =
        counts.into_iter().map(|(part, (count, _))| (part, json!(count))).collect::<Map<_, _>>();
    record.insert("parts_omitted".into(), Value::Object(omitted));
    Ok(Value::Object(record))
}

/// One page of a list of a stored `record`, whole or in parts
/// ([`entries_page`]): a whole record's page comes from its own lists.
pub(crate) fn record_page(
    connection: &Connection,
    install_id: &str,
    window_id: &str,
    record: &Value,
    part: &str,
    after: Option<&str>,
    limit: usize,
) -> anyhow::Result<Value> {
    if in_parts(record) {
        return entries_page(connection, install_id, window_id, part, after, limit);
    }
    let kind =
        part_kind(part).ok_or_else(|| anyhow::anyhow!("bad request: unknown part {part}"))?;
    let limit = limit.clamp(1, MAX_PAGE_ENTRIES);
    let entries: Vec<(String, Value)> = match (kind, record.get(part)) {
        (PartKind::Ordered, Some(Value::Array(keys))) => keys
            .iter()
            .filter_map(Value::as_str)
            .map(|key| (key.to_string(), Value::Null))
            .collect(),
        (PartKind::Map, Some(Value::Object(entries))) => {
            entries.iter().map(|(key, value)| (key.clone(), value.clone())).collect()
        }
        _ => Vec::new(),
    };
    let start = match after {
        Some(after) => entries
            .iter()
            .position(|(key, _)| key == after)
            .map(|at| at.saturating_add(1))
            .ok_or_else(|| anyhow::anyhow!("bad request: no entry {after} in {part}"))?,
        None => 0,
    };
    let page = entries.iter().skip(start).take(limit).cloned().collect::<Vec<_>>();
    let next = if start.saturating_add(page.len()) < entries.len() {
        page.last().map(|(key, _)| key.clone())
    } else {
        None
    };
    let page = match kind {
        PartKind::Map => Value::Object(page.into_iter().collect()),
        PartKind::Ordered => {
            Value::Array(page.into_iter().map(|(key, _)| Value::String(key)).collect())
        }
    };
    Ok(json!({part: page, "parts_next": next}))
}

/// Move the lists of each whole record of an app install to parts, when a
/// registry opens: off the path of any request. A record an app without
/// patches puts whole after that is whole again, and the first patch of it
/// moves its lists then ([`split_record`]). Placeholder records stay whole
/// until an app adopts them. The head keeps the lists beside the rows (the
/// copy an older daemon reads, as of this open) until the record's first
/// patch. A record that does not read as JSON is left as it is. Returns the
/// records moved.
pub(crate) fn split_whole_records(connection: &Connection) -> anyhow::Result<usize> {
    let transaction = connection.unchecked_transaction()?;
    let whole = {
        let mut statement = transaction.prepare(
            "SELECT install_id, window_id, record_json FROM window_records
             WHERE json_valid(record_json) AND json_extract(record_json, '$.parts') IS NULL
               AND install_id <> ?1",
        )?;
        statement
            .query_map([super::window_record_store::PLACEHOLDER_INSTALL_ID], |row| {
                Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?, row.get::<_, String>(2)?))
            })?
            .collect::<Result<Vec<_>, _>>()?
    };
    let mut moved = 0_usize;
    for (install_id, window_id, record_json) in &whole {
        let Ok(Value::Object(mut record)) = serde_json::from_str::<Value>(record_json) else {
            continue;
        };
        record.insert(PARTS_FIELD.into(), json!(PARTS_FORMAT_VERSION));
        let record = Value::Object(record);
        split_record(&transaction, install_id, window_id, &record)?;
        transaction.execute(
            "UPDATE window_records SET record_json = ?3 WHERE install_id = ?1 AND window_id = ?2",
            params![install_id, window_id, serde_json::to_string(&record)?],
        )?;
        moved = moved.saturating_add(1);
    }
    transaction.commit()?;
    Ok(moved)
}

/// One page of a part's entries after the entry `after`, in the part's
/// order, as a record that holds that page alone: `{"parts": 1, part: the
/// page (an array of keys, or an object), "parts_next": key or null}`.
pub(crate) fn entries_page(
    connection: &Connection,
    install_id: &str,
    window_id: &str,
    part: &str,
    after: Option<&str>,
    limit: usize,
) -> anyhow::Result<Value> {
    anyhow::ensure!(part_kind(part).is_some(), "bad request: unknown part {part}");
    let limit = limit.clamp(1, MAX_PAGE_ENTRIES);
    let after_rank = match after {
        Some(after) => Some(
            entry_rank(connection, install_id, window_id, part, after)?
                .ok_or_else(|| anyhow::anyhow!("bad request: no entry {after} in {part}"))?,
        ),
        None => None,
    };
    let mut statement = connection.prepare_cached(
        "SELECT key, value FROM window_record_parts
         WHERE install_id = ?1 AND window_id = ?2 AND part = ?3
           AND (?4 IS NULL OR (rank, key) > (?4, ?5))
         ORDER BY rank, key LIMIT ?6",
    )?;
    let mut entries = statement
        .query_map(
            params![
                install_id,
                window_id,
                part,
                after_rank,
                after.unwrap_or_default(),
                i64::try_from(limit.saturating_add(1))?
            ],
            |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?)),
        )?
        .collect::<Result<Vec<_>, _>>()?;
    let more = entries.len() > limit;
    entries.truncate(limit);
    let next = if more { entries.last().map(|(key, _)| key.clone()) } else { None };
    let page = match part_kind(part) {
        Some(PartKind::Map) => Value::Object(
            entries.into_iter().map(|(key, value)| (key, Value::String(value))).collect(),
        ),
        _ => Value::Array(entries.into_iter().map(|(key, _)| Value::String(key)).collect()),
    };
    Ok(json!({PARTS_FIELD: PARTS_FORMAT_VERSION, part: page, "parts_next": next}))
}

fn entry_rank(
    connection: &Connection,
    install_id: &str,
    window_id: &str,
    part: &str,
    key: &str,
) -> anyhow::Result<Option<i64>> {
    Ok(connection
        .prepare_cached(
            "SELECT rank FROM window_record_parts
             WHERE install_id = ?1 AND window_id = ?2 AND part = ?3 AND key = ?4",
        )?
        .query_row(params![install_id, window_id, part, key], |row| row.get(0))
        .optional()?)
}

/// The value of one entry of a map part, if the part holds it.
pub(crate) fn entry_value(
    connection: &Connection,
    install_id: &str,
    window_id: &str,
    part: &str,
    key: &str,
) -> anyhow::Result<Option<String>> {
    Ok(connection
        .prepare_cached(
            "SELECT value FROM window_record_parts
             WHERE install_id = ?1 AND window_id = ?2 AND part = ?3 AND key = ?4",
        )?
        .query_row(params![install_id, window_id, part, key], |row| row.get(0))
        .optional()?)
}

/// Each key of an ordered part, in order. Reads the whole list: for the one
/// write that states it (a window that closes becomes a closed group).
pub(crate) fn ordered_keys(
    connection: &Connection,
    install_id: &str,
    window_id: &str,
    part: &str,
) -> anyhow::Result<Vec<String>> {
    let mut statement = connection.prepare_cached(
        "SELECT key FROM window_record_parts
         WHERE install_id = ?1 AND window_id = ?2 AND part = ?3 ORDER BY rank, key",
    )?;
    let keys = statement
        .query_map(params![install_id, window_id, part], |row| row.get::<_, String>(0))?
        .collect::<Result<Vec<_>, _>>()?;
    Ok(keys)
}

/// Set one entry of a map part. Returns the value it replaced, or `None`
/// when the entry is new; `Some` of the same value when nothing changed.
pub(crate) fn set_entry(
    transaction: &Transaction<'_>,
    install_id: &str,
    window_id: &str,
    part: &str,
    key: &str,
    value: &str,
) -> anyhow::Result<Option<String>> {
    let old = entry_value(transaction, install_id, window_id, part, key)?;
    if old.as_deref() != Some(value) {
        transaction
            .prepare_cached(
                "INSERT OR REPLACE INTO window_record_parts(
                   install_id, window_id, part, key, value, rank
                 ) VALUES(?1, ?2, ?3, ?4, ?5, 0)",
            )?
            .execute(params![install_id, window_id, part, key, value])?;
    }
    Ok(old)
}

/// Remove one entry. Returns the value it had, or `None` when the part did
/// not hold it.
pub(crate) fn remove_entry(
    transaction: &Transaction<'_>,
    install_id: &str,
    window_id: &str,
    part: &str,
    key: &str,
) -> anyhow::Result<Option<String>> {
    let old = entry_value(transaction, install_id, window_id, part, key)?;
    if old.is_some() {
        transaction
            .prepare_cached(
                "DELETE FROM window_record_parts
                 WHERE install_id = ?1 AND window_id = ?2 AND part = ?3 AND key = ?4",
            )?
            .execute(params![install_id, window_id, part, key])?;
    }
    Ok(old)
}

/// Put `key` in an ordered part before the entry `before`, or last with no
/// `before`; an entry the part holds moves there. Returns whether the
/// part's order changed.
pub(crate) fn place_entry(
    transaction: &Transaction<'_>,
    install_id: &str,
    window_id: &str,
    part: &str,
    key: &str,
    before: Option<&str>,
) -> anyhow::Result<bool> {
    anyhow::ensure!(before != Some(key), "bad request: {key} cannot go before itself");
    let current = entry_rank(transaction, install_id, window_id, part, key)?;
    let neighbors = |transaction: &Transaction<'_>| -> anyhow::Result<(Option<i64>, Option<i64>)> {
        match before {
            Some(before) => {
                let next = entry_rank(transaction, install_id, window_id, part, before)?
                    .ok_or_else(|| anyhow::anyhow!("bad request: no entry {before} in {part}"))?;
                let previous = transaction
                    .prepare_cached(
                        "SELECT rank FROM window_record_parts
                         WHERE install_id = ?1 AND window_id = ?2 AND part = ?3
                           AND rank < ?4 AND key <> ?5
                         ORDER BY rank DESC LIMIT 1",
                    )?
                    .query_row(params![install_id, window_id, part, next, key], |row| row.get(0))
                    .optional()?;
                Ok((previous, Some(next)))
            }
            None => {
                let last = transaction
                    .prepare_cached(
                        "SELECT rank FROM window_record_parts
                         WHERE install_id = ?1 AND window_id = ?2 AND part = ?3 AND key <> ?4
                         ORDER BY rank DESC LIMIT 1",
                    )?
                    .query_row(params![install_id, window_id, part, key], |row| row.get(0))
                    .optional()?;
                Ok((last, None))
            }
        }
    };
    let (mut previous, mut next) = neighbors(transaction)?;
    // The entry is where it is asked to be: between the same neighbors.
    if let Some(current) = current
        && previous.is_none_or(|previous| previous < current)
        && next.is_none_or(|next| current < next)
        && entry_between(transaction, install_id, window_id, part, key, previous, next)?
    {
        return Ok(false);
    }
    if let (Some(low), Some(high)) = (previous, next)
        && high.saturating_sub(low) < 2
    {
        open_gap(transaction, install_id, window_id, part, low, key)?;
        (previous, next) = neighbors(transaction)?;
    }
    let rank = match (previous, next) {
        (Some(low), Some(high)) => low.saturating_add(high.saturating_sub(low) / 2),
        (Some(low), None) => low.saturating_add(RANK_GAP),
        (None, Some(high)) => high.saturating_sub(RANK_GAP),
        (None, None) => 0,
    };
    transaction
        .prepare_cached(
            "INSERT OR REPLACE INTO window_record_parts(
               install_id, window_id, part, key, value, rank
             ) VALUES(?1, ?2, ?3, ?4, '', ?5)",
        )?
        .execute(params![install_id, window_id, part, key, rank])?;
    Ok(true)
}

/// Whether no entry but `key` has a rank between `previous` and `next`.
fn entry_between(
    transaction: &Transaction<'_>,
    install_id: &str,
    window_id: &str,
    part: &str,
    key: &str,
    previous: Option<i64>,
    next: Option<i64>,
) -> anyhow::Result<bool> {
    let others: i64 = transaction
        .prepare_cached(
            "SELECT COUNT(*) FROM (
               SELECT 1 FROM window_record_parts
               WHERE install_id = ?1 AND window_id = ?2 AND part = ?3 AND key <> ?4
                 AND rank > ?5 AND rank < ?6 LIMIT 1)",
        )?
        .query_row(
            params![
                install_id,
                window_id,
                part,
                key,
                previous.unwrap_or(i64::MIN),
                next.unwrap_or(i64::MAX)
            ],
            |row| row.get(0),
        )?;
    Ok(others == 0)
}

/// Give new ranks to the run of entries that starts at rank `from`, so the
/// entry at `from` and the one after it are at least [`RANK_MIN_GAP`]
/// apart. The run starts at [`RERANK_RUN`] entries and doubles while its
/// entries are closer than that on average; a run that reaches the end of
/// the list spreads past it. `moving` (the entry being placed) keeps out.
fn open_gap(
    transaction: &Transaction<'_>,
    install_id: &str,
    window_id: &str,
    part: &str,
    from: i64,
    moving: &str,
) -> anyhow::Result<()> {
    let mut run = RERANK_RUN;
    loop {
        let mut statement = transaction.prepare_cached(
            "SELECT key, rank FROM window_record_parts
             WHERE install_id = ?1 AND window_id = ?2 AND part = ?3 AND rank >= ?4 AND key <> ?5
             ORDER BY rank, key LIMIT ?6",
        )?;
        let rows = statement
            .query_map(
                params![install_id, window_id, part, from, moving, run.saturating_add(1)],
                |row| Ok((row.get::<_, String>(0)?, row.get::<_, i64>(1)?)),
            )?
            .collect::<Result<Vec<_>, _>>()?;
        let reached_end = i64::try_from(rows.len())? <= run;
        let count = i64::try_from(rows.len())?.max(1);
        let last = rows.last().map_or(from, |(_, rank)| *rank);
        let step = if reached_end { RANK_GAP } else { last.saturating_sub(from) / count };
        if step < RANK_MIN_GAP && !reached_end {
            run = run.saturating_mul(2);
            continue;
        }
        // The last row of a run that did not reach the end keeps its rank:
        // the ranks before it spread over the span up to it.
        let mut update = transaction.prepare_cached(
            "UPDATE window_record_parts SET rank = ?5
             WHERE install_id = ?1 AND window_id = ?2 AND part = ?3 AND key = ?4",
        )?;
        let mut rank = from;
        for (key, _) in rows.iter().take(if reached_end { rows.len() } else { rows.len() - 1 }) {
            update.execute(params![install_id, window_id, part, key, rank])?;
            rank = rank.saturating_add(step);
        }
        return Ok(());
    }
}

/// The window record (`install/window`) whose `workspace_keys` part lists
/// the workspace `workspace_id`, the one written last when several do.
pub(crate) fn window_listing(
    connection: &Connection,
    workspace_id: &str,
) -> anyhow::Result<Option<String>> {
    Ok(connection
        .prepare_cached(
            "SELECT r.install_id || '/' || r.window_id
             FROM resource_workspaces AS w
             JOIN window_record_parts AS p ON p.part = 'workspace_keys' AND p.key = w.workspace_key
             JOIN window_records AS r
               ON r.install_id = p.install_id AND r.window_id = p.window_id
             WHERE w.public_id = ?1 AND json_extract(r.record_json, '$.parts') IS NOT NULL
             ORDER BY r.updated_at_ms DESC LIMIT 1",
        )?
        .query_row([workspace_id], |row| row.get::<_, String>(0))
        .optional()?)
}

/// Write the lists into the head of each record in parts whose whole form
/// is at most [`MAX_RECORD_BYTES`], for an older daemon that reads only the
/// head (module docs). The rows stay; the record's revision does not move.
/// Returns the heads written.
pub(crate) fn write_whole_copies(connection: &Connection) -> anyhow::Result<usize> {
    let transaction = connection.unchecked_transaction()?;
    let heads = {
        let mut statement = transaction.prepare(
            "SELECT install_id, window_id, record_json FROM window_records
             WHERE json_valid(record_json) AND json_extract(record_json, '$.parts') IS NOT NULL",
        )?;
        statement
            .query_map([], |row| {
                Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?, row.get::<_, String>(2)?))
            })?
            .collect::<Result<Vec<_>, _>>()?
    };
    let mut written = 0_usize;
    for (install_id, window_id, record_json) in heads {
        let head: Value = serde_json::from_str(&record_json)?;
        let mut whole = readable_record(&transaction, &install_id, &window_id, &head)?;
        if whole.get("parts_omitted").is_some() {
            continue;
        }
        if let Some(fields) = whole.as_object_mut() {
            fields.insert(PARTS_FIELD.into(), json!(PARTS_FORMAT_VERSION));
        }
        let whole_json = serde_json::to_string(&whole)?;
        if whole_json.len() > MAX_RECORD_BYTES || whole_json == record_json {
            continue;
        }
        transaction.execute(
            "UPDATE window_records SET record_json = ?3 WHERE install_id = ?1 AND window_id = ?2",
            params![install_id, window_id, whole_json],
        )?;
        written = written.saturating_add(1);
    }
    transaction.commit()?;
    Ok(written)
}
