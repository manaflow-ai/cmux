//! Reducer records of sealed segments: a copy of each sealed record whose
//! kind a registered journal reducer folds, so a reducer's replay of sealed
//! history reads those records, not the segments around them.
//!
//! A kind-scoped read (#39183) skips a sealed segment whose kind map names
//! no kind the reducer folds, but `agent.*` records sit in every segment, so
//! an agent roster replay still inflated every segment and parsed every
//! 6 KB `personal.session.put` in it: 13.9 s of a 14.0 s start after a
//! roster version bump on an 8.4 GB registry (1.59M rows, 769 segments,
//! 64k agent records). Sealing now also writes the records of the folded
//! kinds to `journal_segment_reducer_records`, about 4% of the rows, and the
//! read takes them from there.
//!
//! The kept records of a segment are one row of
//! `journal_segment_reducer_packs`: their JSON array in the segments' own
//! codec ([`segment_codec`]), with the kinds it holds. A read takes a whole
//! segment's kept records at once, so nothing is lost by storing them as one
//! value, and one zstd frame over a segment's agent records is far smaller
//! than a row of JSON for each: on one Mac (2026-12-06) the rows of
//! `journal_segment_reducer_records` were 3.09 GB of a 5.4 GB registry, a
//! third of it the unused ends of their overflow pages. Builds before the
//! packs wrote those rows; the owner's index backfill moves them into packs
//! a segment at a time and deletes them a few rows at a time
//! ([`WorkspaceRegistry::plan_reducer_record_pack`]). A read takes a
//! segment's pack when it has one and its rows otherwise.
//!
//! A segment's pack (or rows) is written in one transaction (its seal, or one
//! backfill step), so for each kind it holds every record of that
//! kind in the segment or none. A read uses the rows when every kind it
//! accepts from the segment's kind map has rows there; otherwise (a segment
//! sealed by an older build, or before the backfill reached it) it decodes
//! the segment as before. Segments sealed before the table existed are
//! filled by the owner's index backfill worker, a segment per step and never
//! at start ([`WorkspaceRegistry::plan_reducer_record_backfill`]).
//!
//! A segment sealed before kind maps too gets its kind map in the same
//! step: the kind read takes kept rows only for a mapped segment, and
//! decodes an unmapped one whole. Before, nothing on a persistent
//! registry wrote those maps (the legacy kind backfill runs only inside a
//! kind read on the writer's connection, and the roster's replays read on
//! their own read-only one), so every later reducer bump decoded every
//! legacy segment again: about 17.5 s at 3M records, 0.4 s with the maps.

use serde_json::json;

use super::*;

/// The kinds every reducer whose replays read sealed history by kind folds,
/// one predicate per reducer: today the agent roster's. A reducer added
/// here, or a predicate that accepts more kinds, needs
/// [`SEALED_REDUCER_KINDS_VERSION`] bumped: the backfill then visits every
/// segment again and adds the missing kinds' records.
pub(crate) const SEALED_REDUCER_KINDS: &[kind_read::JournalKinds] =
    &[crate::journal_reducers::AgentRoster::folds_kind];

/// The version of [`SEALED_REDUCER_KINDS`] the backfill cursor was made for.
const SEALED_REDUCER_KINDS_VERSION: u32 = 1;

/// In the backfill cursor: the cursor was written by a build that does not
/// trust a partly filled kind map to pass a segment over (1), and that
/// writes the kind map of a segment sealed before kind maps (2). A cursor
/// of rule 1 passed over segments with kept rows and no kind map, which
/// the kind read still decodes whole: the backfill starts over to map them.
const KIND_MAP_RULE: u64 = 2;

/// The backfill's position: the last segment it finished.
const BACKFILL_META_KEY: &str = "journal_segment_reducer_packs_backfill";

/// The position of the backfill of a build before the packs. This build
/// deletes it at each open ([`REDUCER_RECORDS_SCHEMA`]) and keeps its own
/// under another key, so an older build that opens the registry later (a
/// rollback) finds no position, walks the segments again and writes the rows
/// it reads from: its reads of a packed segment are slow only until then.

pub(crate) const REDUCER_RECORDS_SCHEMA: &str =
    "CREATE TABLE IF NOT EXISTS journal_segment_reducer_records (
       sequence INTEGER PRIMARY KEY NOT NULL CHECK(sequence > 0),
       segment_id TEXT NOT NULL,
       kind TEXT NOT NULL,
       record_json TEXT NOT NULL
     );
     CREATE TABLE IF NOT EXISTS journal_segment_reducer_packs (
       segment_id TEXT PRIMARY KEY NOT NULL,
       codec TEXT NOT NULL,
       record_count INTEGER NOT NULL CHECK(record_count > 0),
       uncompressed_bytes INTEGER NOT NULL CHECK(uncompressed_bytes > 0),
       kinds_json TEXT NOT NULL CHECK(json_valid(kinds_json)),
       content BLOB NOT NULL
     );
     DELETE FROM meta WHERE key = 'journal_segment_reducer_records_backfill';";

/// Rows of an older build that one step of the move into packs deletes.
const LEGACY_ROWS_PER_DELETE: i64 = 64;

/// Whether a sealed record of `kind` is kept for a reducer.
pub(crate) fn kept_for_reducers(kind: &str) -> bool {
    SEALED_REDUCER_KINDS.iter().any(|folds_kind| folds_kind(kind))
}

/// One kept record: its sequence, kind and archived JSON (the segment's own
/// encoding of it, [`journal_record_for_archive`]).
pub(crate) type ReducerRecordRow = (u64, String, String);

/// A segment's kept records as a pack row's values.
struct ReducerPack {
    record_count: i64,
    uncompressed_bytes: i64,
    kinds_json: String,
    content: Vec<u8>,
}

/// The pack of `rows` (each a record's archived JSON), or `None` for no row.
fn reducer_pack<'row>(
    rows: impl Iterator<Item = (&'row str, &'row str)>,
) -> anyhow::Result<Option<ReducerPack>> {
    let mut json = String::from("[");
    let mut kinds = BTreeSet::new();
    let mut record_count = 0_i64;
    for (kind, record_json) in rows {
        if record_count > 0 {
            json.push(',');
        }
        json.push_str(record_json);
        kinds.insert(kind);
        record_count += 1;
    }
    if record_count == 0 {
        return Ok(None);
    }
    json.push(']');
    Ok(Some(ReducerPack {
        record_count,
        uncompressed_bytes: i64::try_from(json.len())?,
        kinds_json: serde_json::to_string(&kinds)?,
        content: segment_codec::encode(json.as_bytes())?,
    }))
}

fn write_reducer_pack(
    connection: &Connection,
    segment_id: &str,
    pack: &ReducerPack,
) -> anyhow::Result<()> {
    connection.execute(
        "INSERT OR REPLACE INTO journal_segment_reducer_packs(
           segment_id, codec, record_count, uncompressed_bytes, kinds_json, content
         ) VALUES(?1, ?2, ?3, ?4, ?5, ?6)",
        params![
            segment_id,
            segment_codec::SEAL_CODEC,
            pack.record_count,
            pack.uncompressed_bytes,
            pack.kinds_json,
            pack.content
        ],
    )?;
    Ok(())
}

/// Write `segment_id`'s kept records as its pack. A pack the segment has
/// already is replaced; rows an older build wrote for it are passed over by
/// the reads from then on and deleted by the move into packs.
pub(crate) fn insert_reducer_records(
    transaction: &Transaction<'_>,
    segment_id: &str,
    rows: &[ReducerRecordRow],
) -> anyhow::Result<()> {
    let rows = rows.iter().map(|(_, kind, record_json)| (kind.as_str(), record_json.as_str()));
    if let Some(pack) = reducer_pack(rows)? {
        write_reducer_pack(transaction, segment_id, &pack)?;
    }
    Ok(())
}

/// The kinds and records of `segment_id`'s pack, or `None` without one.
fn packed_reducer_records(
    connection: &Connection,
    segment_id: &str,
) -> anyhow::Result<Option<(BTreeSet<String>, Vec<SessionJournalRecord>)>> {
    let Some((codec, uncompressed_bytes, kinds_json, content)) = connection
        .prepare_cached(
            "SELECT codec, uncompressed_bytes, kinds_json, content
             FROM journal_segment_reducer_packs WHERE segment_id = ?1",
        )?
        .query_row([segment_id], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, i64>(1)?,
                row.get::<_, String>(2)?,
                row.get::<_, Vec<u8>>(3)?,
            ))
        })
        .optional()?
    else {
        return Ok(None);
    };
    let limit = usize::try_from(uncompressed_bytes)?;
    let json = segment_codec::decode(&codec, &content, limit)?;
    anyhow::ensure!(json.len() == limit, "sealed reducer pack {segment_id} has another length");
    let kinds = serde_json::from_str::<BTreeSet<String>>(&kinds_json)
        .with_context(|| format!("decode the kinds of sealed reducer pack {segment_id}"))?;
    let records = serde_json::from_slice::<Vec<SessionJournalRecord>>(&json)
        .with_context(|| format!("decode sealed reducer pack {segment_id}"))?;
    Ok(Some((kinds, records)))
}

/// The kinds `segment_id` has kept records of: its pack's, and those of the
/// rows an older build wrote for it.
fn kept_kinds(
    connection: &Connection,
    segment_id: &str,
    start: u64,
    end: u64,
) -> anyhow::Result<BTreeSet<String>> {
    let mut kept = connection
        .prepare_cached(
            "SELECT DISTINCT kind FROM journal_segment_reducer_records
             WHERE sequence >= ?1 AND sequence <= ?2 AND segment_id = ?3",
        )?
        .query_map(params![i64::try_from(start)?, i64::try_from(end)?, segment_id], |row| {
            row.get::<_, String>(0)
        })?
        .collect::<Result<BTreeSet<_>, _>>()?;
    let packed = connection
        .prepare_cached(
            "SELECT kinds_json FROM journal_segment_reducer_packs WHERE segment_id = ?1",
        )?
        .query_row([segment_id], |row| row.get::<_, String>(0))
        .optional()?;
    if let Some(packed) = packed {
        kept.extend(serde_json::from_str::<BTreeSet<String>>(&packed)?);
    }
    Ok(kept)
}

/// The kept records of `segment_id` (sequences `start..=end`) whose kind
/// `kinds` accepts, oldest first, or `None` when the table does not hold
/// every record of those kinds: one of `accepted` (the accepted kinds of the
/// segment's kind map) has no row. The caller then decodes the segment.
pub(super) fn sealed_reducer_records(
    connection: &Connection,
    segment_id: &str,
    start: u64,
    end: u64,
    accepted: &[&str],
    kinds: kind_read::JournalKinds,
) -> anyhow::Result<Option<Vec<SessionJournalRecord>>> {
    if let Some((present, packed)) = packed_reducer_records(connection, segment_id)? {
        if !accepted.iter().all(|kind| present.contains(*kind)) {
            return Ok(None);
        }
        let mut records = Vec::new();
        for mut record in packed {
            let sequence = record.sequence;
            anyhow::ensure!(
                (start..=end).contains(&sequence) && present.contains(&record.kind),
                "sealed reducer record {sequence} does not match its pack"
            );
            if !kinds(&record.kind) {
                continue;
            }
            normalize_terminal_output(&mut record, None)
                .with_context(|| format!("validate sealed reducer record {sequence}"))?;
            records.push(record);
        }
        return Ok(Some(records));
    }
    let mut statement = connection.prepare(
        "SELECT sequence, kind, record_json FROM journal_segment_reducer_records
         WHERE sequence >= ?1 AND sequence <= ?2 AND segment_id = ?3
         ORDER BY sequence ASC",
    )?;
    let rows = statement
        .query_map(params![i64::try_from(start)?, i64::try_from(end)?, segment_id], |row| {
            Ok((row.get::<_, i64>(0)?, row.get::<_, String>(1)?, row.get::<_, String>(2)?))
        })?
        .collect::<Result<Vec<_>, _>>()?;
    let present = rows.iter().map(|(_, kind, _)| kind.as_str()).collect::<BTreeSet<_>>();
    if !accepted.iter().all(|kind| present.contains(kind)) {
        return Ok(None);
    }
    let mut records = Vec::new();
    for (sequence, kind, record_json) in rows {
        if !kinds(&kind) {
            continue;
        }
        let mut record = serde_json::from_str::<SessionJournalRecord>(&record_json)
            .with_context(|| format!("decode sealed reducer record {sequence}"))?;
        anyhow::ensure!(
            i64::try_from(record.sequence)? == sequence && record.kind == kind,
            "sealed reducer record {sequence} does not match its row"
        );
        normalize_terminal_output(&mut record, None)
            .with_context(|| format!("validate sealed reducer record {sequence}"))?;
        records.push(record);
    }
    Ok(Some(records))
}

/// A sealed segment the backfill decodes next.
pub(crate) struct ReducerRecordBackfill {
    segment_id: String,
    end_sequence: u64,
    /// It has no kind map (sealed before kind maps): the step writes one.
    unmapped: bool,
}

/// What the backfill does next.
pub(crate) enum ReducerRecordBackfillStep {
    /// Every sealed segment has its kept records.
    Done,
    /// It passed over segments that needed none; more may follow.
    Passed,
    /// Decode this segment.
    Decode(ReducerRecordBackfill),
}

/// One decoded segment's kept records, ready to commit.
pub(crate) struct PreparedReducerRecordBackfill {
    segment: ReducerRecordBackfill,
    rows: Vec<ReducerRecordRow>,
    /// Every kind the segment holds, for an unmapped segment's kind map.
    kinds: BTreeSet<String>,
}

/// The records a backfill decode keeps and validates: all but terminal
/// output, which only needs its kind named (a base64 decode and a SHA-256
/// each skipped; the segment digest still covers its bytes), as the legacy
/// kind backfill reads them.
fn backfill_keeps(kind: &str) -> bool {
    kind != "terminal.output" || kept_for_reducers(kind)
}

impl ReducerRecordBackfill {
    /// Decode the segment on `reader` (no registry lock) and keep its
    /// records of the reducers' kinds, and the kinds it holds.
    pub(crate) fn prepare(
        self,
        reader: &SessionJournalReader,
    ) -> anyhow::Result<PreparedReducerRecordBackfill> {
        let segment = load_journal_segment(&reader.connection, &self.segment_id)?;
        let inflated = inflate_journal_segment(segment, Some(backfill_keeps))?;
        let dropped_output = inflated.records.len() < inflated.sequences.len();
        let decoded = check_segment_gaps(&reader.connection, inflated)?;
        let mut kinds =
            decoded.records.iter().map(|record| record.kind.clone()).collect::<BTreeSet<_>>();
        if dropped_output {
            kinds.insert("terminal.output".to_owned());
        }
        let rows = decoded
            .records
            .iter()
            .filter(|record| kept_for_reducers(&record.kind))
            .map(|record| {
                let archived = journal_record_for_archive(record);
                Ok((record.sequence, record.kind.clone(), serde_json::to_string(&archived)?))
            })
            .collect::<anyhow::Result<Vec<_>>>()?;
        Ok(PreparedReducerRecordBackfill { segment: self, rows, kinds })
    }
}

impl WorkspaceRegistry {
    /// The backfill's next step after its cursor. Segments that need no
    /// kept records (no kind a reducer folds, or rows already there: sealed
    /// by this build) are passed over here, up to `skip` of them, and the
    /// cursor moves past them.
    pub(crate) fn plan_reducer_record_backfill(
        &self,
        skip: usize,
    ) -> anyhow::Result<ReducerRecordBackfillStep> {
        let db = self.connection.get();
        let mut after = backfill_cursor(&db)?;
        let mut next = db.prepare(
            "SELECT segment_id, start_sequence, end_sequence FROM journal_segments
             WHERE end_sequence > ?1 ORDER BY end_sequence ASC LIMIT 1",
        )?;
        for _ in 0..skip {
            let Some((segment_id, start, end)) = next
                .query_row([i64::try_from(after)?], |row| {
                    Ok((row.get::<_, String>(0)?, row.get::<_, i64>(1)?, row.get::<_, i64>(2)?))
                })
                .optional()?
            else {
                return Ok(ReducerRecordBackfillStep::Done);
            };
            let (start, end) = (u64::try_from(start)?, u64::try_from(end)?);
            if let Some(unmapped) = segment_needs_reducer_records(&db, &segment_id, start, end)? {
                return Ok(ReducerRecordBackfillStep::Decode(ReducerRecordBackfill {
                    segment_id,
                    end_sequence: end,
                    unmapped,
                }));
            }
            write_backfill_cursor(&db, end, &segment_id)?;
            after = end;
        }
        Ok(ReducerRecordBackfillStep::Passed)
    }

    /// Commit one backfilled segment's kept records, and the kind map of a
    /// segment that has none (whole, in the same transaction), and move the
    /// cursor past it. False when the segment is gone (an output cleanup
    /// replaced it): the next plan starts again from the first segment.
    pub(crate) fn commit_reducer_record_backfill(
        &self,
        prepared: PreparedReducerRecordBackfill,
    ) -> anyhow::Result<bool> {
        let PreparedReducerRecordBackfill { segment, rows, kinds } = prepared;
        let db = self.connection.get();
        let tx = db.unchecked_transaction()?;
        let exists = tx
            .query_row(
                "SELECT 1 FROM journal_segments WHERE segment_id = ?1 AND end_sequence = ?2",
                params![segment.segment_id, i64::try_from(segment.end_sequence)?],
                |_| Ok(()),
            )
            .optional()?
            .is_some();
        if !exists {
            return Ok(false);
        }
        insert_reducer_records(&tx, &segment.segment_id, &rows)?;
        // Only a segment still unmapped: a map is written whole, by its seal
        // or here, or one kind at a time by the legacy kind backfill, whose
        // marker then keeps readers from trusting it until it finishes.
        let unmapped = segment.unmapped
            && tx
                .query_row(
                    "SELECT 1 FROM journal_segment_kinds WHERE segment_id = ?1 LIMIT 1",
                    [&segment.segment_id],
                    |_| Ok(()),
                )
                .optional()?
                .is_none();
        if unmapped {
            let mut insert = tx.prepare(
                "INSERT OR IGNORE INTO journal_segment_kinds(segment_id, kind) VALUES(?1, ?2)",
            )?;
            for kind in &kinds {
                insert.execute(params![segment.segment_id, kind])?;
            }
        }
        write_backfill_cursor(&tx, segment.end_sequence, &segment.segment_id)?;
        tx.commit()?;
        Ok(true)
    }
}

/// Whether every segment's kind map names all of its kinds. A segment's
/// map is written whole at its seal, but the legacy kind backfill (for
/// segments sealed before kind maps) inserts a kind at a time; while its
/// marker is `0` it stopped partway, and a map may lack some of the
/// segment's kinds until the next read on the registry finishes it.
fn kind_maps_complete(connection: &Connection) -> anyhow::Result<bool> {
    let marker = connection
        .query_row(
            "SELECT value FROM meta WHERE key = 'journal_segment_kinds_backfill'",
            [],
            |row| row.get::<_, String>(0),
        )
        .optional()?;
    Ok(marker.as_deref() != Some("0"))
}

/// Whether the backfill decodes `segment_id`: `Some(true)` when it has no
/// kind map yet (sealed before kind maps; the step writes the map),
/// `Some(false)` when it has a kind a reducer folds with no kept rows, or
/// no kept rows while kind maps may be partly filled (its map could lack
/// the folded kinds it holds). Kept rows come from a whole segment (its
/// seal or a backfill decode), so a segment that has any has every folded
/// kind's.
fn segment_needs_reducer_records(
    connection: &Connection,
    segment_id: &str,
    start: u64,
    end: u64,
) -> anyhow::Result<Option<bool>> {
    let mut mapped =
        connection.prepare("SELECT kind FROM journal_segment_kinds WHERE segment_id = ?1")?;
    let mapped = mapped
        .query_map([segment_id], |row| row.get::<_, String>(0))?
        .collect::<Result<Vec<_>, _>>()?;
    if mapped.is_empty() {
        return Ok(Some(true));
    }
    let kept = kept_kinds(connection, segment_id, start, end)?;
    if kept.is_empty() && !kind_maps_complete(connection)? {
        return Ok(Some(false));
    }
    Ok(mapped.iter().any(|kind| kept_for_reducers(kind) && !kept.contains(kind)).then_some(false))
}

/// The output cleanup's done markers, which every build's swap rewrites
/// with its time: the cursor keeps the ones it was made under, so a cleanup
/// since then shows. A build before `DONE_META_KEY` swaps under
/// `V1_DONE_META_KEY`, so a downgrade's cleanup shows too; a registry with
/// no version 2 marker keeps the version 1 value alone, as those builds
/// wrote it.
/// The next step of the move of an older build's rows into packs.
pub(crate) enum ReducerRecordPackStep {
    /// No row of an older build is left.
    Done,
    /// The rows of this segment from `first` on become its pack.
    Pack { segment_id: String, first: i64 },
    /// The rows of this segment from `first` on are deleted, a few at a
    /// time: its pack holds them, or the segment is gone (an output cleanup
    /// replaced it).
    Delete { segment_id: String, first: i64 },
}

/// One segment's rows read as its pack, ready to commit.
pub(crate) struct PreparedReducerRecordPack {
    segment_id: String,
    first: i64,
    last: i64,
    pack: ReducerPack,
}

/// Read the rows of `segment_id` from `first` on, on a connection of the
/// backfill's own (no registry lock), as the segment's pack. A segment's rows
/// are neighbors: segments cover runs of sequences that do not overlap.
pub(crate) fn prepare_reducer_record_pack(
    connection: &Connection,
    segment_id: String,
    first: i64,
) -> anyhow::Result<Option<PreparedReducerRecordPack>> {
    let next_segment = connection
        .query_row(
            "SELECT sequence FROM journal_segment_reducer_records
             WHERE sequence > ?1 AND segment_id <> ?2 ORDER BY sequence ASC LIMIT 1",
            params![first, segment_id],
            |row| row.get::<_, i64>(0),
        )
        .optional()?
        .unwrap_or(i64::MAX);
    let rows = connection
        .prepare(
            "SELECT sequence, kind, record_json FROM journal_segment_reducer_records
             WHERE sequence >= ?1 AND sequence < ?2 AND segment_id = ?3 ORDER BY sequence ASC",
        )?
        .query_map(params![first, next_segment, segment_id], |row| {
            Ok((row.get::<_, i64>(0)?, row.get::<_, String>(1)?, row.get::<_, String>(2)?))
        })?
        .collect::<Result<Vec<_>, _>>()?;
    let Some(last) = rows.last().map(|(sequence, _, _)| *sequence) else { return Ok(None) };
    let pack = reducer_pack(rows.iter().map(|(_, kind, json)| (kind.as_str(), json.as_str())))?;
    Ok(pack.map(|pack| PreparedReducerRecordPack { segment_id, first, last, pack }))
}

impl WorkspaceRegistry {
    /// The next step of the move into packs: the oldest row an older build
    /// wrote says which segment is next.
    pub(crate) fn plan_reducer_record_pack(&self) -> anyhow::Result<ReducerRecordPackStep> {
        let db = self.connection.get();
        let Some((first, segment_id)) = db
            .prepare_cached(
                "SELECT sequence, segment_id FROM journal_segment_reducer_records
                 ORDER BY sequence ASC LIMIT 1",
            )?
            .query_row([], |row| Ok((row.get::<_, i64>(0)?, row.get::<_, String>(1)?)))
            .optional()?
        else {
            return Ok(ReducerRecordPackStep::Done);
        };
        let packed_or_gone = db
            .prepare_cached(
                "SELECT EXISTS(SELECT 1 FROM journal_segment_reducer_packs WHERE segment_id = ?1)
                     OR NOT EXISTS(SELECT 1 FROM journal_segments WHERE segment_id = ?1)",
            )?
            .query_row([&segment_id], |row| row.get::<_, bool>(0))?;
        Ok(if packed_or_gone {
            ReducerRecordPackStep::Delete { segment_id, first }
        } else {
            ReducerRecordPackStep::Pack { segment_id, first }
        })
    }

    /// Write one prepared pack. False when the segment's rows changed since
    /// they were read (the next plan reads them again).
    pub(crate) fn commit_reducer_record_pack(
        &self,
        prepared: PreparedReducerRecordPack,
    ) -> anyhow::Result<bool> {
        let PreparedReducerRecordPack { segment_id, first, last, pack } = prepared;
        let db = self.connection.get();
        let tx = db.unchecked_transaction()?;
        let rows = tx.query_row(
            "SELECT COUNT(*) FROM journal_segment_reducer_records
             WHERE sequence >= ?1 AND sequence <= ?2 AND segment_id = ?3",
            params![first, last, segment_id],
            |row| row.get::<_, i64>(0),
        )?;
        if rows != pack.record_count {
            return Ok(false);
        }
        write_reducer_pack(&tx, &segment_id, &pack)?;
        tx.commit()?;
        Ok(true)
    }

    /// Delete up to [`LEGACY_ROWS_PER_DELETE`] of `segment_id`'s rows from
    /// `first` on. The records stay in the registry (in the pack and in the
    /// sealed segment), so the pages are freed without the zero pages of
    /// `secure_delete=ON`, as a seal's delete of the rows it moved.
    pub(crate) fn delete_packed_reducer_rows(
        &self,
        segment_id: &str,
        first: i64,
    ) -> anyhow::Result<usize> {
        let db = self.connection.get();
        db.execute_batch("PRAGMA secure_delete=FAST;")?;
        let deleted = db.execute(
            "DELETE FROM journal_segment_reducer_records
             WHERE segment_id = ?2 AND sequence IN (
               SELECT sequence FROM journal_segment_reducer_records
               WHERE sequence >= ?1 ORDER BY sequence ASC LIMIT ?3
             )",
            params![first, segment_id, LEGACY_ROWS_PER_DELETE],
        );
        db.execute_batch("PRAGMA secure_delete=ON;")?;
        Ok(deleted?)
    }
}

fn cleanup_marker(connection: &Connection) -> anyhow::Result<Value> {
    let marker = |key: &str| {
        connection
            .query_row("SELECT value FROM meta WHERE key = ?1", [key], |row| {
                row.get::<_, String>(0)
            })
            .optional()
    };
    let v1 = marker(output_cleanup::V1_DONE_META_KEY)?;
    Ok(match marker(output_cleanup::DONE_META_KEY)? {
        Some(v2) => json!([v1, v2]),
        None => v1.map_or(Value::Null, Value::String),
    })
}

/// The end sequence of the last segment the backfill finished. 0 (start
/// over) when there is none, when it was made for another version of the
/// reducer kinds or by a build that trusted a partly filled kind map,
/// when an output cleanup swapped the registry since (its
/// marker changed), or when that segment is gone. A cleanup of this build
/// deletes the cursor itself ([`forget_backfill`]); an older build's copies
/// it across, and repacks the segments under new ids, but a repacked
/// segment can keep the id of the one it replaced, so the cursor's segment
/// can survive while the earlier ones were rewritten without kept records.
fn backfill_cursor(connection: &Connection) -> anyhow::Result<u64> {
    let raw = connection
        .query_row("SELECT value FROM meta WHERE key = ?1", [BACKFILL_META_KEY], |row| {
            row.get::<_, String>(0)
        })
        .optional()?;
    let Some(raw) = raw else { return Ok(0) };
    let Ok(value) = serde_json::from_str::<Value>(&raw) else { return Ok(0) };
    if value.get("version").and_then(Value::as_u64) != Some(u64::from(SEALED_REDUCER_KINDS_VERSION))
    {
        return Ok(0);
    }
    if value.get("cleanup").unwrap_or(&Value::Null) != &cleanup_marker(connection)? {
        return Ok(0);
    }
    // A cursor without it was written by a build that passed segments over
    // on a partly filled kind map ([`segment_needs_reducer_records`]).
    if value.get("kind_map").and_then(Value::as_u64) != Some(KIND_MAP_RULE) {
        return Ok(0);
    }
    let (Some(through), Some(segment_id)) = (
        value
            .get("through")
            .and_then(Value::as_str)
            .and_then(|through| through.parse::<u64>().ok()),
        value.get("segment_id").and_then(Value::as_str),
    ) else {
        return Ok(0);
    };
    let exists = connection
        .query_row(
            "SELECT 1 FROM journal_segments WHERE segment_id = ?1 AND end_sequence = ?2",
            params![segment_id, i64::try_from(through)?],
            |_| Ok(()),
        )
        .optional()?
        .is_some();
    Ok(if exists { through } else { 0 })
}

/// Called by the output cleanup swap after it packed new segments, on the
/// new registry: the swap empties `journal_segment_reducer_records` (it is
/// one of the rebuilt tables), and a segment it packs can get the id of the
/// segment it replaces (ids hash the range and content), so the cursor it
/// copied across could still name an existing segment and skip the new ones.
/// The backfill starts over from the first segment.
pub(crate) fn forget_backfill(connection: &Connection) -> anyhow::Result<()> {
    connection.execute("DELETE FROM main.meta WHERE key = ?1", [BACKFILL_META_KEY])?;
    Ok(())
}

fn write_backfill_cursor(
    connection: &Connection,
    through: u64,
    segment_id: &str,
) -> anyhow::Result<()> {
    let value = json!({
        "version": SEALED_REDUCER_KINDS_VERSION,
        "through": through.to_string(),
        "segment_id": segment_id,
        "cleanup": cleanup_marker(connection)?,
        "kind_map": KIND_MAP_RULE,
    });
    connection.execute(
        "INSERT INTO meta(key, value) VALUES(?1, ?2)
         ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        params![BACKFILL_META_KEY, value.to_string()],
    )?;
    Ok(())
}

#[cfg(test)]
#[path = "reducer_record_packs_tests.rs"]
mod pack_tests;
