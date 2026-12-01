//! History sync's side of the visit log (RFD 0125 D8 step 3, "uid on the wire"): a change feed of local visits and
//! removals by stable id, and an idempotent apply of what other devices sent.
//!
//! - **Change feed.** Triggers write one row per stable id to `sync_changes` whenever a visit is added
//!   (recorded, restored, imported), retitled, or removed by the person (it moves to `removed_visits`). A later
//!   change to the same id replaces the row, so the feed holds at most one row per id: the newest change, with a
//!   new sequence number and its wall-clock time. Retention prune is not a removal (each device prunes its own) and
//!   writes nothing; prune drops feed rows past the retention too, so the feed stays bounded while sync is off.
//! - **Apply.** [`VisitStore::apply_synced`] runs with the triggers muted (one row in `sync_mute` inside the
//!   transaction), so what came from another device is never sent back. A visit keyed by a uid that is already
//!   here is not added again (the unique index on `uid`); a tombstone deletes the visit with that uid.
//!
//! The first open with this schema seeds the feed with every live visit, stamped with its visit time, so turning
//! sync on sends the history the device already has.

use rusqlite::{OptionalExtension, params};

use super::{MAX_IMPORT_TITLE_BYTES, MAX_IMPORT_URL_BYTES, VisitActor, VisitStore};
use super::{search_text, settle_url_stats};
use crate::error::HistoryError;

/// Wall-clock milliseconds in SQL, for the stamp of a local change.
const NOW_MS_SQL: &str = "CAST((julianday('now') - 2440587.5) * 86400000.0 AS INTEGER)";

/// Creates the feed, its triggers and the mute table; seeds the feed when it is new. Runs inside the open's
/// migration transaction.
pub(super) fn prepare(transaction: &rusqlite::Transaction<'_>) -> rusqlite::Result<()> {
    let fresh = !transaction
        .prepare("SELECT 1 FROM sqlite_master WHERE name = 'sync_changes'")?
        .exists([])?;
    transaction.execute_batch(&format!(
        "CREATE TABLE IF NOT EXISTS sync_changes(
           seq INTEGER PRIMARY KEY AUTOINCREMENT, uid TEXT NOT NULL UNIQUE,
           deleted INTEGER NOT NULL, at_ms INTEGER NOT NULL);
         CREATE TABLE IF NOT EXISTS sync_mute(muted INTEGER NOT NULL);
         -- Delete then insert, not INSERT OR REPLACE: an outer statement's conflict clause overrides a trigger's, so
         -- restore's INSERT OR IGNORE would keep the stale tombstone.
         CREATE TRIGGER IF NOT EXISTS visits_sync_insert AFTER INSERT ON visits
           WHEN NEW.uid IS NOT NULL AND NOT EXISTS (SELECT 1 FROM sync_mute)
           BEGIN DELETE FROM sync_changes WHERE uid = NEW.uid;
             INSERT INTO sync_changes(uid, deleted, at_ms) VALUES (NEW.uid, 0, {NOW_MS_SQL}); END;
         CREATE TRIGGER IF NOT EXISTS visits_sync_update AFTER UPDATE OF uid, title ON visits
           WHEN NEW.uid IS NOT NULL AND NOT EXISTS (SELECT 1 FROM sync_mute)
           BEGIN DELETE FROM sync_changes WHERE uid = NEW.uid;
             INSERT INTO sync_changes(uid, deleted, at_ms) VALUES (NEW.uid, 0, {NOW_MS_SQL}); END;
         CREATE TRIGGER IF NOT EXISTS visits_sync_remove AFTER INSERT ON removed_visits
           WHEN NEW.uid IS NOT NULL AND NOT EXISTS (SELECT 1 FROM sync_mute)
           BEGIN DELETE FROM sync_changes WHERE uid = NEW.uid;
             INSERT INTO sync_changes(uid, deleted, at_ms) VALUES (NEW.uid, 1, {NOW_MS_SQL}); END;"
    ))?;
    // A crash cannot leave the mute on (it is set and cleared in one transaction), but a store copied mid-write could.
    transaction.execute("DELETE FROM sync_mute", [])?;
    if fresh {
        transaction.execute_batch(
            "INSERT OR REPLACE INTO sync_changes(uid, deleted, at_ms)
               SELECT uid, 0, visit_time_ms FROM visits WHERE uid IS NOT NULL ORDER BY visit_time_ms, id;",
        )?;
    }
    Ok(())
}

/// Drops feed rows older than `cutoff_ms` (retention prune).
pub(super) fn prune(
    transaction: &rusqlite::Transaction<'_>,
    cutoff_ms: i64,
) -> rusqlite::Result<()> {
    transaction.execute("DELETE FROM sync_changes WHERE at_ms < ?1", params![cutoff_ms])?;
    Ok(())
}

/// A visit as sync carries it between devices: everything but the local row id and the tab (a local tab handle
/// means nothing on another device).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SyncedVisit {
    pub uid: String,
    pub url: String,
    pub title: Option<String>,
    pub at_ms: i64,
    pub actor: VisitActor,
}

/// One entry of the local change feed.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LocalVisitChange {
    /// The feed position; pass the greatest one sent to [`VisitStore::ack_sync_changes`].
    pub seq: i64,
    pub uid: String,
    /// When the change happened here (wall clock, milliseconds): the last-writer-wins stamp.
    pub at_ms: i64,
    /// `None`: the visit was removed (a tombstone).
    pub visit: Option<SyncedVisit>,
}

/// One change from another device.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum RemoteVisitChange {
    Put(SyncedVisit),
    Tombstone { uid: String },
}

/// What [`VisitStore::apply_synced`] did.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct AppliedSync {
    pub added: usize,
    pub retitled: usize,
    pub removed: usize,
    /// Changes refused: a uid that is not 32 lowercase hex, an empty or oversized URL.
    pub refused: usize,
}

/// A stable id as the store writes it: 32 lowercase hex characters.
pub fn is_visit_uid(uid: &str) -> bool {
    uid.len() == 32 && uid.bytes().all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
}

fn clip(text: &str, max: i64) -> &str {
    let max = usize::try_from(max).unwrap_or(usize::MAX);
    if text.len() <= max {
        return text;
    }
    // The last char boundary at or below `max`; 0 is always one, so the `get` cannot miss.
    let end = (0..=max).rev().find(|&end| text.is_char_boundary(end)).unwrap_or(0);
    text.get(..end).unwrap_or_default()
}

impl VisitStore {
    /// The local changes after `after_seq`, oldest first, at most `limit`. A change whose visit is gone by now
    /// (pruned, or removed with its tombstone still to come) is left out; the feed row stays until acked.
    pub fn sync_changes(
        &self,
        after_seq: i64,
        limit: usize,
    ) -> Result<Vec<LocalVisitChange>, HistoryError> {
        let mut statement = self.connection.prepare(
            "SELECT c.seq, c.uid, c.deleted, c.at_ms, v.url, v.title, v.visit_time_ms, v.actor, v.session_id \
             FROM sync_changes c LEFT JOIN visits v ON v.uid = c.uid \
             WHERE c.seq > ?1 ORDER BY c.seq LIMIT ?2",
        )?;
        let rows = statement.query_map(
            params![after_seq, i64::try_from(limit).unwrap_or(i64::MAX)],
            |row| {
                let uid: String = row.get(1)?;
                let deleted: bool = row.get(2)?;
                let url: Option<String> = row.get(4)?;
                let visit = match (deleted, url) {
                    (false, Some(url)) => Some(SyncedVisit {
                        uid: uid.clone(),
                        url,
                        title: row.get(5)?,
                        at_ms: row.get(6)?,
                        actor: VisitActor::from_db(row.get(7)?, row.get(8)?),
                    }),
                    // Gone since (pruned, or removed with its tombstone still to come): nothing to send.
                    (false, None) => return Ok(None),
                    (true, _) => None,
                };
                Ok(Some(LocalVisitChange { seq: row.get(0)?, uid, at_ms: row.get(3)?, visit }))
            },
        )?;
        let mut out = Vec::new();
        for row in rows {
            if let Some(change) = row? {
                out.push(change);
            }
        }
        Ok(out)
    }

    /// The greatest feed position, or 0 for an empty feed.
    pub fn sync_change_mark(&self) -> Result<i64, HistoryError> {
        Ok(self
            .connection
            .query_row("SELECT max(seq) FROM sync_changes", [], |row| row.get::<_, Option<i64>>(0))?
            .unwrap_or(0))
    }

    /// Forgets the feed through `seq`: the account store holds it now.
    pub fn ack_sync_changes(&self, seq: i64) -> Result<usize, HistoryError> {
        Ok(self.connection.execute("DELETE FROM sync_changes WHERE seq <= ?1", params![seq])?)
    }

    /// Applies changes from other devices, in one transaction, without writing them to the local feed. Applying
    /// the same changes twice changes nothing the second time.
    pub fn apply_synced(&self, changes: &[RemoteVisitChange]) -> Result<AppliedSync, HistoryError> {
        let mut applied = AppliedSync::default();
        let transaction = self.connection.unchecked_transaction()?;
        transaction.execute("INSERT INTO sync_mute(muted) VALUES (1)", [])?;
        for change in changes {
            match change {
                RemoteVisitChange::Put(visit) => {
                    if !is_visit_uid(&visit.uid) || visit.url.is_empty() {
                        applied.refused += 1;
                        continue;
                    }
                    let url = clip(&visit.url, MAX_IMPORT_URL_BYTES);
                    if url.len() != visit.url.len() {
                        applied.refused += 1;
                        continue;
                    }
                    let title =
                        visit.title.as_deref().map(|title| clip(title, MAX_IMPORT_TITLE_BYTES));
                    let here: Option<(i64, Option<String>)> = transaction
                        .query_row(
                            "SELECT id, title FROM visits WHERE uid = ?1",
                            params![visit.uid],
                            |row| Ok((row.get(0)?, row.get(1)?)),
                        )
                        .optional()?;
                    match here {
                        Some((_, current)) if current.as_deref() == title => {}
                        Some((id, _)) => {
                            transaction.execute(
                                "UPDATE visits SET title = ?1, search = ?2 WHERE id = ?3",
                                params![title, search_text(url, title), id],
                            )?;
                            applied.retitled += 1;
                        }
                        None => {
                            let (actor, session_id) = visit.actor.db_values();
                            transaction.execute(
                                "INSERT INTO visits(url, title, visit_time_ms, tab, actor, session_id, search, uid) \
                                 VALUES (?1, ?2, ?3, NULL, ?4, ?5, ?6, ?7)",
                                params![
                                    url,
                                    title,
                                    visit.at_ms,
                                    actor,
                                    session_id,
                                    search_text(url, title),
                                    visit.uid
                                ],
                            )?;
                            applied.added += 1;
                        }
                    }
                }
                RemoteVisitChange::Tombstone { uid } => {
                    if !is_visit_uid(uid) {
                        applied.refused += 1;
                        continue;
                    }
                    applied.removed +=
                        transaction.execute("DELETE FROM visits WHERE uid = ?1", params![uid])?;
                }
            }
        }
        transaction.execute("DELETE FROM sync_mute", [])?;
        if applied.added + applied.retitled + applied.removed > 0 {
            settle_url_stats(&transaction)?;
        }
        transaction.commit()?;
        Ok(applied)
    }
}

#[cfg(test)]
mod clip_tests {
    use super::clip;

    #[test]
    fn clip_keeps_short_text_and_cuts_on_a_char_boundary() {
        assert_eq!(clip("abc", 8), "abc");
        assert_eq!(clip("abcdef", 3), "abc");
        // "é" is two bytes: a cut inside it backs off to the boundary before it.
        assert_eq!(clip("aé", 2), "a");
        assert_eq!(clip("aé", 3), "aé");
        assert_eq!(clip("é", 1), "");
        assert_eq!(clip("abc", 0), "");
    }
}
