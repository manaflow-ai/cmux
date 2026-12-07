//! Where a subject's journal records are: one row for each run of
//! [`ZONE_SEQUENCES`] sequences (a zone) that names the subject, in place
//! of one index entry for each record that names it.
//!
//! A journal record's subjects are rows of `journal_subject_index`, keyed
//! `(sequence, kind, id)`: the rows of one record are neighbors, and a
//! commit appends them to the table's last page. Reads by subject went
//! through a second index `(kind, id, sequence)`. Its key leads with a
//! random public ID, so each subject of each record was an entry on a page
//! of its own: on one Mac (2026-12-06, 1,449 workspaces) that index was
//! 49% of the frames of the registry's write-ahead log, and one commit that
//! named 233 subjects wrote 338 of its pages.
//!
//! `journal_subject_zones` holds `(kind, id, zone)` one time for each zone
//! in which a record names the subject. A record that names a subject the
//! zone already holds finds the row and writes nothing, so the tabs, panes
//! and agents that a session's records name again and again cost one page
//! write for each zone, not one for each record. A read by subject takes
//! the subject's zones from this table and reads each such zone's rows of
//! `journal_subject_index` in sequence order (at most one zone's rows for
//! each zone that names the subject).
//!
//! A zone row with no record is harmless (the read finds no row in the
//! zone), so nothing deletes one; a missing zone row would hide a record,
//! so a read uses the zones only while every subject row has its zone row
//! ([`zones_complete`]).
//!
//! A registry of an older build has the index and no zones:
//!
//! - Its open by this build ([`settle_subject_zones`]) writes the zones of a
//!   small table at once and drops the index. For a large one the open
//!   changes nothing, and the owner's index backfill writes the zones in the
//!   background from a durable cursor, with the index kept and used by
//!   reads. It reads the older build's index in the index's own order
//!   `(kind, id, sequence)`, which is the order of the zone table's key, so
//!   the zone rows it writes follow each other on the table's last pages
//!   (read in sequence order they would be a page each: 94 GB of
//!   write-ahead log for 17 million of them in a test, 2026-12-07). The
//!   rows appended since that pass began are then read in sequence order.
//!   Its last step drops the index:
//!   dropping it frees each of its pages, which it has to read, so the
//!   backfill first reads the whole index on a connection of its own (no
//!   lock; the pages are then in the page cache) and only then drops it
//!   under the registry lock, one hold for each registry. No start waits
//!   for it.
//! - An older build that opens the registry later makes its index again and
//!   appends subject rows with no zone rows. It also makes the trigger
//!   [`OLDER_BUILD_TRIGGER`] again, which this build drops at each open: the
//!   trigger's presence at an open says that an older build wrote since, and
//!   the zones are settled again from the cursor.
//! - With neither the index nor complete zones (a registry in between), a
//!   read scans the subject rows after its cursor in sequence order.

use super::*;

/// Sequences in one zone.
pub(crate) const ZONE_SEQUENCES: i64 = 4096;

/// The index of older builds: `(kind, id, sequence)` on `journal_subject_index`.
pub(crate) const LEGACY_INDEX: &str = "journal_subject_index_by_subject_sequence";

/// A trigger that each older build makes at its open and this build drops
/// (its rule lives on under [`UPDATE_TRIGGER`]).
const OLDER_BUILD_TRIGGER: &str = "journal_subject_index_reject_update";

/// This build's name for the append-only rule of the subject rows.
const UPDATE_TRIGGER: &str = "journal_subject_rows_reject_update";

/// Meta: every subject row has its zone row, and each later row gets one at
/// its append (until an older build writes: [`OLDER_BUILD_TRIGGER`]).
const CAUGHT_UP_META_KEY: &str = "journal_subject_zones_caught_up";

/// Meta: the backfill's cursor. Every subject row up to this sequence has
/// its zone row.
const THROUGH_META_KEY: &str = "journal_subject_zones_through";

/// Subject rows after the cursor that an open zones itself (about 2,500
/// records); more are left to the backfill.
const OPEN_TAIL_ROWS: i64 = 20_000;

/// Sequences one backfill step reads.
const BACKFILL_STEP_SEQUENCES: i64 = 16 * ZONE_SEQUENCES;

/// Zone rows one backfill transaction writes: each is a page of its own at
/// worst, and the transaction holds the registry lock.
pub(crate) const BACKFILL_COMMIT_ROWS: usize = 256;

/// Entries of the older build's index one step of the pass in key order reads.
const KEY_STEP_ENTRIES: usize = 200_000;

/// Meta: where the pass in key order is, `[kind, id, sequence]` of the last
/// index entry it read.
const KEY_CURSOR_META_KEY: &str = "journal_subject_zones_key_cursor";

/// Meta: the newest subject row when the pass in key order began. Each later
/// row was appended beside the pass and is read in sequence order after it.
const KEY_HEAD_META_KEY: &str = "journal_subject_zones_key_head";

/// A position in the older build's index: `(kind, id, sequence)`.
pub(crate) type SubjectKeyCursor = (String, String, i64);

const SUBJECT_ZONES_SCHEMA: &str = "CREATE TABLE IF NOT EXISTS journal_subject_zones (
       kind TEXT NOT NULL,
       id TEXT NOT NULL,
       zone INTEGER NOT NULL CHECK(zone >= 0),
       PRIMARY KEY(kind, id, zone)
     ) WITHOUT ROWID;";

/// The probe that reads the page a subject's next zone row lands on
/// (`terminal_end_prefetch`).
pub(crate) const ZONE_PROBE: &str = "SELECT zone FROM journal_subject_zones
     WHERE kind = ?1 AND id = ?2 ORDER BY zone DESC LIMIT 1";

/// The same for the index of an older build, while a registry still has it.
pub(crate) const LEGACY_INDEX_PROBE: &str = "SELECT sequence FROM journal_subject_index
     INDEXED BY journal_subject_index_by_subject_sequence
     WHERE kind = ?1 AND id = ?2 ORDER BY sequence DESC LIMIT 1";

const ZONES_OF_ROWS: &str = "INSERT OR IGNORE INTO journal_subject_zones(kind, id, zone)
     SELECT DISTINCT kind, id, sequence / 4096 FROM journal_subject_index
     WHERE sequence > ?1 AND sequence <= ?2";

/// The subject rows after `?2` up to `?3` that name one of the subjects of
/// `?1`, in sequence order: a scan of that range of the table.
const ROWS_IN_RANGE: &str = "SELECT DISTINCT indexed.sequence
     FROM journal_subject_index AS indexed
     WHERE indexed.sequence > ?2 AND indexed.sequence <= ?3
       AND (indexed.kind, indexed.id) IN (
         SELECT json_extract(value, '$.kind'), json_extract(value, '$.id') FROM json_each(?1)
       )
     ORDER BY indexed.sequence ASC
     LIMIT ?4";

pub(crate) fn legacy_index_exists(connection: &Connection) -> rusqlite::Result<bool> {
    schema_object_exists(connection, "index", LEGACY_INDEX)
}

fn schema_object_exists(connection: &Connection, kind: &str, name: &str) -> rusqlite::Result<bool> {
    connection
        .prepare_cached("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = ?1 AND name = ?2)")?
        .query_row([kind, name], |row| row.get(0))
}

/// Whether reads by subject may use the zones: every subject row has its
/// zone row, and no older build's index says that one wrote since.
fn zones_complete(connection: &Connection) -> anyhow::Result<bool> {
    let caught_up = connection
        .prepare_cached("SELECT EXISTS(SELECT 1 FROM meta WHERE key = ?1)")?
        .query_row([CAUGHT_UP_META_KEY], |row| row.get::<_, bool>(0))?;
    Ok(caught_up && !legacy_index_exists(connection)?)
}

fn through(connection: &Connection) -> anyhow::Result<i64> {
    Ok(meta_value(connection, THROUGH_META_KEY)?
        .and_then(|value| value.parse::<i64>().ok())
        .unwrap_or(0))
}

fn newest_subject_row(connection: &Connection) -> rusqlite::Result<i64> {
    connection.query_row(
        "SELECT COALESCE(MAX(sequence), 0) FROM journal_subject_index",
        [],
        |row| row.get(0),
    )
}

fn set_meta(connection: &Connection, key: &str, value: &str) -> rusqlite::Result<usize> {
    connection.execute(
        "INSERT INTO meta(key, value) VALUES(?1, ?2)
         ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        [key, value],
    )
}

/// The open's step (module docs). `transaction` is the open's schema
/// transaction, after `journal_subject_index` exists.
pub(super) fn settle_subject_zones(transaction: &Transaction<'_>) -> anyhow::Result<()> {
    transaction.execute_batch(SUBJECT_ZONES_SCHEMA)?;
    transaction.execute_batch(&format!(
        "CREATE TRIGGER IF NOT EXISTS {UPDATE_TRIGGER}
           BEFORE UPDATE ON journal_subject_index
         BEGIN
           SELECT RAISE(ABORT, 'journal subject index is append-only');
         END;"
    ))?;
    if schema_object_exists(transaction, "trigger", OLDER_BUILD_TRIGGER)? {
        // An older build wrote since this build's last open (or this is the first one).
        transaction.execute_batch(&format!("DROP TRIGGER {OLDER_BUILD_TRIGGER};"))?;
        transaction.execute("DELETE FROM meta WHERE key = ?1", [CAUGHT_UP_META_KEY])?;
    }
    let mut caught_up = meta_value(transaction, CAUGHT_UP_META_KEY)?.is_some();
    if !caught_up {
        let after = through(transaction)?;
        let tail = transaction.query_row(
            "SELECT COUNT(*) FROM (
               SELECT 1 FROM journal_subject_index WHERE sequence > ?1 LIMIT ?2
             )",
            [after, OPEN_TAIL_ROWS + 1],
            |row| row.get::<_, i64>(0),
        )?;
        if tail <= OPEN_TAIL_ROWS {
            let newest = newest_subject_row(transaction)?;
            transaction.execute(ZONES_OF_ROWS, [after, newest])?;
            set_meta(transaction, THROUGH_META_KEY, &newest.to_string())?;
            set_meta(transaction, CAUGHT_UP_META_KEY, "1")?;
            caught_up = true;
        }
    }
    if caught_up && legacy_index_exists(transaction)? {
        // Only the index of a small table: a large one is dropped by the backfill, which reads it
        // first, so that no start waits for those reads.
        let rows = transaction.query_row(
            "SELECT COUNT(*) FROM (SELECT 1 FROM journal_subject_index LIMIT ?1)",
            [OPEN_TAIL_ROWS + 1],
            |row| row.get::<_, i64>(0),
        )?;
        if rows <= OPEN_TAIL_ROWS {
            drop_legacy_index(transaction)?;
        }
    }
    Ok(())
}

/// The zone rows of the record `sequence`, in its append's transaction. A
/// subject the zone holds already is found and not written.
pub(super) fn insert_subject_zones(
    transaction: &Transaction<'_>,
    sequence: i64,
    subjects_json: &str,
) -> anyhow::Result<()> {
    transaction
        .prepare_cached(
            "INSERT OR IGNORE INTO journal_subject_zones(kind, id, zone)
             SELECT json_extract(value, '$.kind'), json_extract(value, '$.id'), ?1
             FROM json_each(?2)",
        )?
        .execute(params![sequence / ZONE_SEQUENCES, subjects_json])?;
    Ok(())
}

/// The sequences after `after`, oldest first and at most `limit`, of the
/// records that name one of the subjects of `requested_json` (an array of
/// `{kind, id}`).
pub(super) fn subject_sequences_after(
    connection: &Connection,
    requested_json: &str,
    after: i64,
    limit: i64,
) -> anyhow::Result<Vec<i64>> {
    if !zones_complete(connection)? {
        if legacy_index_exists(connection)? {
            let mut statement = connection.prepare_cached(
                "SELECT DISTINCT indexed.sequence
                 FROM json_each(?1) AS requested
                 JOIN journal_subject_index AS indexed
                   INDEXED BY journal_subject_index_by_subject_sequence
                   ON indexed.kind = json_extract(requested.value, '$.kind')
                  AND indexed.id = json_extract(requested.value, '$.id')
                 WHERE indexed.sequence > ?2
                 ORDER BY indexed.sequence ASC
                 LIMIT ?3",
            )?;
            let rows = statement
                .query_map(params![requested_json, after, limit], |row| row.get::<_, i64>(0))?
                .collect::<Result<Vec<_>, _>>()?;
            return Ok(rows);
        }
        return rows_in_range(connection, requested_json, after, i64::MAX, limit);
    }
    let zones = connection
        .prepare_cached(
            "SELECT DISTINCT zones.zone
             FROM json_each(?1) AS requested
             JOIN journal_subject_zones AS zones
               ON zones.kind = json_extract(requested.value, '$.kind')
              AND zones.id = json_extract(requested.value, '$.id')
             WHERE zones.zone >= ?2
             ORDER BY zones.zone ASC",
        )?
        .query_map(params![requested_json, after / ZONE_SEQUENCES], |row| row.get::<_, i64>(0))?
        .collect::<Result<Vec<_>, _>>()?;
    let mut sequences = Vec::new();
    for zone in zones {
        let wanted = limit.saturating_sub(i64::try_from(sequences.len())?);
        if wanted <= 0 {
            break;
        }
        let first = zone.saturating_mul(ZONE_SEQUENCES);
        let last = first.saturating_add(ZONE_SEQUENCES - 1);
        sequences.extend(rows_in_range(
            connection,
            requested_json,
            after.max(first - 1),
            last,
            wanted,
        )?);
    }
    Ok(sequences)
}

fn rows_in_range(
    connection: &Connection,
    requested_json: &str,
    after: i64,
    through: i64,
    limit: i64,
) -> anyhow::Result<Vec<i64>> {
    let rows = connection
        .prepare_cached(ROWS_IN_RANGE)?
        .query_map(params![requested_json, after, through, limit], |row| row.get::<_, i64>(0))?
        .collect::<Result<Vec<_>, _>>()?;
    Ok(rows)
}

/// One zone row: `(kind, id, zone)`.
pub(crate) type SubjectZoneRow = (String, String, i64);

/// The next step of the zone backfill.
pub(crate) enum SubjectZoneBackfillStep {
    /// Every subject row has its zone row.
    Done,
    /// The subject rows after `after` up to `through` have to be read.
    Range { after: i64, through: i64 },
    /// The entries of the older build's index after `after` have to be read,
    /// in the index's order ([`subject_zone_rows_by_key`]).
    Keys { after: Option<SubjectKeyCursor> },
    /// The zones are whole and an older build's index is still there: read
    /// it ([`warm_legacy_index`]), then drop it
    /// ([`WorkspaceRegistry::drop_legacy_subject_index`]).
    DropIndex,
}

/// The zone rows of the next [`KEY_STEP_ENTRIES`] entries of the older
/// build's index after `after`, in the order of the zone table's key, and
/// the last entry read (`None` at the index's end). Read on a connection of
/// the backfill's own (no registry lock).
pub(crate) fn subject_zone_rows_by_key(
    connection: &Connection,
    after: Option<&SubjectKeyCursor>,
) -> anyhow::Result<(Vec<SubjectZoneRow>, Option<SubjectKeyCursor>)> {
    let mut statement = connection.prepare_cached(
        "SELECT kind, id, sequence FROM journal_subject_index
         INDEXED BY journal_subject_index_by_subject_sequence
         WHERE ?1 IS NULL OR (kind, id, sequence) > (?1, ?2, ?3)
         ORDER BY kind ASC, id ASC, sequence ASC
         LIMIT ?4",
    )?;
    let (kind, id, sequence) = match after {
        Some((kind, id, sequence)) => (Some(kind.as_str()), Some(id.as_str()), Some(*sequence)),
        None => (None, None, None),
    };
    let mut entries =
        statement.query(params![kind, id, sequence, i64::try_from(KEY_STEP_ENTRIES)?])?;
    let mut rows: Vec<SubjectZoneRow> = Vec::new();
    let mut last = None;
    while let Some(entry) = entries.next()? {
        let (kind, id, sequence): (String, String, i64) =
            (entry.get(0)?, entry.get(1)?, entry.get(2)?);
        let zone = sequence / ZONE_SEQUENCES;
        let repeats = rows.last().is_some_and(|(last_kind, last_id, last_zone)| {
            *last_zone == zone && *last_id == id && *last_kind == kind
        });
        if !repeats {
            rows.push((kind.clone(), id.clone(), zone));
        }
        last = Some((kind, id, sequence));
    }
    Ok((rows, last))
}

/// Read every page of the older build's index, on a connection of the
/// backfill's own (no registry lock), so the drop that follows finds them
/// in the page cache.
pub(crate) fn warm_legacy_index(connection: &Connection) -> anyhow::Result<()> {
    if legacy_index_exists(connection)? {
        connection.query_row(
            "SELECT COUNT(*) FROM journal_subject_index
             INDEXED BY journal_subject_index_by_subject_sequence",
            [],
            |row| row.get::<_, i64>(0),
        )?;
    }
    Ok(())
}

/// Drop the older build's index. Its entries stay in the registry as
/// subject rows, so its pages are freed without the zero pages of
/// `secure_delete=ON` (as a seal's delete of the rows it moved, `segments.rs`).
fn drop_legacy_index(connection: &Connection) -> anyhow::Result<()> {
    connection.execute_batch("PRAGMA secure_delete=FAST;")?;
    let dropped = connection.execute_batch(&format!("DROP INDEX IF EXISTS {LEGACY_INDEX};"));
    connection.execute_batch("PRAGMA secure_delete=ON;")?;
    Ok(dropped?)
}

/// The zone rows of the subject rows after `after` up to `through`, read on
/// a connection of the backfill's own (no registry lock).
pub(crate) fn subject_zone_rows(
    connection: &Connection,
    after: i64,
    through: i64,
) -> anyhow::Result<Vec<SubjectZoneRow>> {
    let rows = connection
        .prepare_cached(
            "SELECT DISTINCT kind, id, sequence / 4096 FROM journal_subject_index
             WHERE sequence > ?1 AND sequence <= ?2",
        )?
        .query_map([after, through], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))?
        .collect::<Result<Vec<_>, _>>()?;
    Ok(rows)
}

impl WorkspaceRegistry {
    /// The zone backfill's next step after its cursor. At the end of the
    /// subject rows it marks the zones caught up; an older build's index is
    /// then the last step.
    pub(crate) fn plan_subject_zone_backfill(&self) -> anyhow::Result<SubjectZoneBackfillStep> {
        let db = self.connection.get();
        let after_the_zones = |db: &Connection| -> anyhow::Result<SubjectZoneBackfillStep> {
            Ok(if legacy_index_exists(db)? {
                SubjectZoneBackfillStep::DropIndex
            } else {
                SubjectZoneBackfillStep::Done
            })
        };
        if meta_value(&db, CAUGHT_UP_META_KEY)?.is_some() {
            return after_the_zones(&db);
        }
        let after = through(&db)?;
        let newest = newest_subject_row(&db)?;
        if after >= newest {
            set_meta(&db, CAUGHT_UP_META_KEY, "1")?;
            return after_the_zones(&db);
        }
        // Nothing zoned yet and the older build's index is there: read it in its own order first.
        if after == 0 && legacy_index_exists(&db)? {
            if meta_value(&db, KEY_HEAD_META_KEY)?.is_none() {
                set_meta(&db, KEY_HEAD_META_KEY, &newest.to_string())?;
            }
            let cursor = meta_value(&db, KEY_CURSOR_META_KEY)?
                .and_then(|value| serde_json::from_str::<SubjectKeyCursor>(&value).ok());
            return Ok(SubjectZoneBackfillStep::Keys { after: cursor });
        }
        Ok(SubjectZoneBackfillStep::Range {
            after,
            through: newest.min(after.saturating_add(BACKFILL_STEP_SEQUENCES)),
        })
    }

    /// Write `rows` (at most [`BACKFILL_COMMIT_ROWS`] of a step's zone rows)
    /// in one transaction, and with the step's last rows move the cursor to
    /// `through`.
    pub(crate) fn commit_subject_zone_backfill(
        &self,
        rows: &[SubjectZoneRow],
        through: Option<i64>,
    ) -> anyhow::Result<()> {
        let db = self.connection.get();
        let tx = db.unchecked_transaction()?;
        {
            let mut insert = tx.prepare_cached(
                "INSERT OR IGNORE INTO journal_subject_zones(kind, id, zone) VALUES(?1, ?2, ?3)",
            )?;
            for (kind, id, zone) in rows {
                insert.execute(params![kind, id, zone])?;
            }
        }
        if let Some(through) = through {
            set_meta(&tx, THROUGH_META_KEY, &through.to_string())?;
        }
        tx.commit()?;
        Ok(())
    }

    /// Write `rows` of a step of the pass in key order in one transaction,
    /// and with the step's last rows move its cursor to `read_to`. With no
    /// entry left (`finished`) the pass ends: every row up to the newest one
    /// at its start has its zone row, and the rows after are read in
    /// sequence order.
    pub(crate) fn commit_subject_zone_key_step(
        &self,
        rows: &[SubjectZoneRow],
        read_to: Option<&SubjectKeyCursor>,
        finished: bool,
    ) -> anyhow::Result<()> {
        let db = self.connection.get();
        let tx = db.unchecked_transaction()?;
        {
            let mut insert = tx.prepare_cached(
                "INSERT OR IGNORE INTO journal_subject_zones(kind, id, zone) VALUES(?1, ?2, ?3)",
            )?;
            for (kind, id, zone) in rows {
                insert.execute(params![kind, id, zone])?;
            }
        }
        if let Some(read_to) = read_to {
            set_meta(&tx, KEY_CURSOR_META_KEY, &serde_json::to_string(read_to)?)?;
        }
        if finished {
            let head = meta_value(&tx, KEY_HEAD_META_KEY)?
                .and_then(|value| value.parse::<i64>().ok())
                .unwrap_or(0);
            // At least 1: a cursor of 0 would start the pass again.
            set_meta(&tx, THROUGH_META_KEY, &head.max(1).to_string())?;
            tx.execute(
                "DELETE FROM meta WHERE key IN (?1, ?2)",
                [KEY_CURSOR_META_KEY, KEY_HEAD_META_KEY],
            )?;
        }
        tx.commit()?;
        Ok(())
    }

    /// Drop the older build's index, once the zones are whole (the caller
    /// read the index first: [`warm_legacy_index`]). An older build cannot
    /// have written since this owner's open, which holds the session.
    pub(crate) fn drop_legacy_subject_index(&self) -> anyhow::Result<()> {
        let db = self.connection.get();
        if meta_value(&db, CAUGHT_UP_META_KEY)?.is_some() {
            drop_legacy_index(&db)?;
        }
        Ok(())
    }

    /// Whether reads by subject use the zones (tests and diagnostics).
    #[cfg(test)]
    pub(crate) fn subject_zones_complete_for_test(&self) -> bool {
        zones_complete(&self.connection.get()).unwrap_or(false)
    }
}

#[cfg(test)]
#[path = "subject_zones_tests.rs"]
mod tests;
