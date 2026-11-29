//! Metadata/event log stores: `Local` (`sessions/<id>/session.json`, append-only
//! `events/NNNNNN.ndjson`) or `Memory`; same API.

use crate::config::{StoreConfig, StoreMode, write_atomic};
use crate::goal::GoalState;
use crate::no_panic::LockExt;
use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fs::{File, OpenOptions};
use std::io::{BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::Mutex;

mod compact;
pub use compact::{CompactMode, Compaction, Staged};
mod deferred;
pub use deferred::{Deferral, HeldBack, Keep, held_file};
mod cold;
#[cfg(test)]
pub(crate) use cold::REHYDRATE_PAUSES;
pub(crate) mod cold_segments;
pub use cold::{COLD_FILE, ColdStats, RehydrateHook, StagedCold};
pub use cold_segments::{ColdMoved, ColdWarmed, SealHook, StagedColdSegments};
mod superseded;
pub use superseded::{Superseded, starts_prompt};
mod kind_heads;
mod kind_index;
mod sealed_segments;
mod segment_starts;
#[cfg(test)]
pub(crate) use kind_heads::KEYED_KINDS;
mod segment_table;
pub use kind_heads::KindHead;
pub use kind_index::{DIR as KIND_INDEX_DIR, INDEXED_KINDS, carry_copy as carry_kind_index};
use segment_table::SegmentList;
mod fork_view;
pub use fork_view::{
    ForkView, HISTORY_KINDS, HistoryFence, HistoryRef, HistoryWriter, fence_history,
    folder_to_replace,
};
mod log_bytes;
pub use log_bytes::{
    LogChunk, LogFilter, LogMark, LogMarks, LogPart, STAMP as LOG_STAMP, line_seq as log_line_seq,
};
mod meta_parts;
pub use meta_parts::PARTS_FILE;
pub(crate) use meta_parts::to_writer_without_parts;
mod shared_value;
mod text_index;
pub use shared_value::{SharedRows, SharedText, SharedValue};

mod session_records;
pub(crate) use session_records::ClaudeTokenRecovery;
pub use session_records::{
    ApprovedPlan, AwayRecap, CapacityFallback, EventRecord, ForkBefore, ForkRequest, ForkStart,
    LastReturn, NewestWindow, SessionStatus, TerminalDriver, TerminalInput, WaitReason,
    WatchedTurn, Watching,
};

mod session_meta;
pub use session_meta::{
    AuthChange, ColdPreview, CreatedBy, CreatorKind, Lineage, PreviewMessage,
    RETIRED_AGENT_SESSION_IDS, SessionMeta, StartLevel, SubagentForkOf, SubsessionLimits,
    SubsessionLink, ToolInventory, ToolRow, TurnUsage,
};

/// Chat root from spawn env; `harness` is adapter (`claude-code`, ...) or profile id.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct HarnessRoot {
    pub harness: String,
    pub path: PathBuf,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Tag {
    pub value: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at: Option<u64>,
}

pub const META_SCHEMA: &str = "acpmux.session.v1";

pub fn now_ms() -> u64 {
    #[cfg(test)]
    if let Some(now) = test_clock::followed_now_ms() {
        return now;
    }
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0);
    #[cfg(test)]
    let now = now + test_clock::ahead_ms();
    now
}

/// Test clock (`stress/`): this thread's [`now_ms`] runs ahead when moved, others
/// wall. `follow_tokio`: wall at follow plus tokio's ticks.
#[cfg(test)]
pub(crate) mod test_clock;

pub trait Store: Send + Sync {
    fn list(&self) -> Result<Vec<SessionMeta>>;
    /// Chats the last `list` skipped as unreadable; callers needing all (fork-aware
    /// deletes) reread them.
    fn unlisted(&self) -> Vec<String> {
        Vec::new()
    }
    fn load(&self, id: &str) -> Result<Option<SessionMeta>>;
    /// Visible as in `list`; raw `load` may return a purged chat's late save.
    fn load_startup(&self, id: &str) -> Result<Option<SessionMeta>> {
        self.load(id)
    }
    fn save(&self, meta: &SessionMeta) -> Result<()>;
    /// [`ShowAfter::Written`] `save` (draft, name): with the journal, its line waits for
    /// the write, not sync.
    fn save_kept(&self, meta: &SessionMeta) -> Result<()> {
        self.save(meta)
    }
    /// `save`/`save_kept`, plus written digest ([`Store::digest`]) that `hub/meta_save.rs`
    /// compares at shutdown instead of rehashing. None: caller hashes.
    fn save_digest(&self, meta: &SessionMeta, keep: ShowAfter) -> Result<Option<MetaDigest>> {
        match keep {
            ShowAfter::Durable => self.save(meta)?,
            ShowAfter::Written => self.save_kept(meta)?,
        }
        Ok(None)
    }
    /// `save_digest`'s digest for `meta`; None if no digest.
    fn digest(&self, _meta: &SessionMeta) -> Option<MetaDigest> {
        None
    }
    fn append(&self, id: &str, record: &EventRecord) -> Result<()>;
    /// Sync one session's log and metadata. Local stores override to sync segment and dirs.
    fn flush_session(&self, _id: &str) -> Result<()> {
        self.flush()
    }
    /// v2 raw source (`hub/v1_source.rs`, `store/log_bytes.rs`): `id`'s lines from `from`
    /// `filter` keeps, ≤ a chunk, into `out` under `stamp`/`marks`.
    fn read_log(
        &self,
        id: &str,
        from: u64,
        filter: LogFilter<'_>,
        _stamp: u64,
        marks: &mut LogMarks,
        out: &mut Vec<u8>,
    ) -> Result<LogChunk> {
        use acpmux_core::chat::source::CHUNK_BYTES;
        out.clear();
        marks.clear();
        let mut chunk = LogChunk { next: from, at_end: true, read: 0 };
        let mut failed = None;
        self.scan(id, from.saturating_sub(1), &mut |record| {
            if record.seq < from {
                return true;
            }
            if record.seq > filter.through {
                return false;
            }
            if filter.kinds.is_some_and(|kinds| !kinds.contains(&record.kind.as_str())) {
                return true;
            }
            let line = match serde_json::to_vec(&record) {
                Ok(line) => line,
                Err(e) => {
                    failed = Some(e);
                    return false;
                }
            };
            if !out.is_empty() && out.len() + line.len() + 1 > CHUNK_BYTES {
                chunk.at_end = false;
                return false;
            }
            out.extend_from_slice(&line);
            out.push(b'\n');
            chunk.next = record.seq.saturating_add(1);
            true
        })?;
        if let Some(e) = failed {
            return Err(e.into());
        }
        chunk.read = out.len() as u64;
        Ok(chunk)
    }
    /// v2 `RawSource::read_at`: ≤ `max` bytes of line `seq` from `offset`, and whether it
    /// ends. Default reads the whole line via `read_log`.
    #[allow(clippy::too_many_arguments)]
    fn read_log_part(
        &self,
        id: &str,
        seq: u64,
        offset: u64,
        max: usize,
        stamp: u64,
        marks: &mut LogMarks,
        out: &mut Vec<u8>,
    ) -> Result<LogPart> {
        let chunk = self.read_log(id, seq, LogFilter::ALL, stamp, marks, out)?;
        let line = out.iter().position(|b| *b == b'\n').unwrap_or(out.len());
        out.truncate(line);
        if log_line_seq(out) != Some(seq) {
            anyhow::bail!("chat {id} holds no line at seq {seq}");
        }
        let start = usize::try_from(offset).unwrap_or(usize::MAX).min(line);
        let end = start.saturating_add(max).min(line);
        out.copy_within(start..end, 0);
        out.truncate(end - start);
        Ok(LogPart { ends: end == line, read: chunk.read })
    }
    /// Rewrites of written lines (`store/log_bytes.rs`).
    fn log_stamp(&self, _id: &str) -> Result<u64> {
        Ok(0)
    }
    /// Adds `by` to chat `id`'s count: its lines read differently from now.
    fn bump_log_stamp(&self, _id: &str, _by: u64) -> Result<()> {
        Ok(())
    }
    /// Chat `id`'s log durable through `seq`: v2's book is never ahead of its raw.
    fn sync_log_through(&self, id: &str, _seq: u64) -> Result<()> {
        self.flush_session(id)
    }
    /// Events with `seq > after`, at most `limit`.
    fn events(&self, id: &str, after: u64, limit: usize) -> Result<Vec<EventRecord>>;
    /// Visit records with `seq > after` in order until `visit` returns false.
    fn scan(&self, id: &str, after: u64, visit: &mut dyn FnMut(EventRecord) -> bool) -> Result<()> {
        for rec in self.events(id, after, usize::MAX)? {
            if !visit(rec) {
                break;
            }
        }
        Ok(())
    }
    /// `scan` for some records: a file store skips lines `may_match` rejects unparsed (`visit`
    /// decides the rest). Paging an old subagent once parsed every later line.
    fn scan_matching(
        &self,
        id: &str,
        after: u64,
        _may_match: &dyn Fn(&[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.scan(id, after, visit)
    }
    /// `scan` as unparsed log lines (no newline) past `after`. A copying reader
    /// (`hub/transfer_history.rs` `emit_lines`) parses only lines it changes, and must skip
    /// torn or stale-`seq` lines as `scan` would. A parsed-record store serializes each.
    fn scan_raw(&self, id: &str, after: u64, visit: &mut dyn FnMut(&[u8]) -> bool) -> Result<()> {
        let mut failed = None;
        self.scan(id, after, &mut |rec| match serde_json::to_vec(&rec) {
            Ok(line) => visit(&line),
            Err(e) => {
                failed = Some(e);
                false
            }
        })?;
        match failed {
            Some(e) => Err(e.into()),
            None => Ok(()),
        }
    }
    /// `scan`, but a torn or malformed record errors instead of being skipped (full-access
    /// bound's left-host readback, #23322).
    fn scan_strict(
        &self,
        id: &str,
        after: u64,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.scan(id, after, visit)
    }
    /// [`Store::scan_back`] when `skip` passes only [`INDEXED_KINDS`]: a file store reads a
    /// segment's kind copy (`store/kind_index.rs`) where good, else the segment back; never
    /// costlier.
    fn scan_back_indexed(
        &self,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.scan_back(id, after, before, skip, visit)
    }
    /// [`Store::scan_back_indexed`] ahead of a strict scan (`Hub::catch_up_locked`) that
    /// reuses its segment copy (`ReadBackMode::Checked`).
    fn scan_back_checked(
        &self,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.scan_back_indexed(id, after, before, skip, visit)
    }
    fn scan_back_read(
        &self,
        checked: bool,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        match checked {
            true => self.scan_back_checked(id, after, before, skip, visit),
            false => self.scan_back_indexed(id, after, before, skip, visit),
        }
    }
    /// `scan_back` for a reader that wants only some records: a line `may_match(line, dir, kind)`
    /// is false for holds none of them, and a file store passes it without parsing it (a store
    /// that holds parsed records may ignore it; `visit` still decides on the rest). A subagent
    /// pane's newest page of a long chat parsed every line back to that subagent's records (Leo,
    /// 2026-11-27: "these take way too long to load").
    fn scan_back_matching(
        &self,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        _may_match: &dyn Fn(&[u8], &[u8], &[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.scan_back(id, after, before, skip, visit)
    }
    /// `scan` in reverse for `after < seq < before`, newest first. `skip(dir, kind)` true
    /// lets a file store pass a line unparsed; `visit` decides the rest.
    fn scan_back(
        &self,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        let mut found = Vec::new();
        self.scan(id, after, &mut |rec| {
            if rec.seq >= before {
                return false;
            }
            if !skip(rec.dir.as_bytes(), rec.kind.as_bytes()) {
                found.push(rec);
            }
            true
        })?;
        for rec in found.into_iter().rev() {
            if !visit(rec) {
                break;
            }
        }
        Ok(())
    }
    /// Count and last `seq` of records past `after` (meta catch-up); a file store reads only
    /// the tail.
    fn tail_after(&self, id: &str, after: u64) -> Result<(u64, u64)> {
        let mut count = 0;
        let mut last = after;
        self.scan(id, after, &mut |rec| {
            count += 1;
            last = last.max(rec.seq);
            true
        })?;
        Ok((count, last))
    }
    /// Where the newest `n` records before `before` start, so a capped replay
    /// (`session/load`) sends the newest. A file store reads `n` seqs back, unparsed.
    fn newest_window(&self, id: &str, before: u64, n: u64) -> Result<NewestWindow> {
        newest_window_by_scan(self, id, before, n)
    }
    /// `scan` of only `kinds`; a file store parses no other line (daemon-start queue restore).
    fn scan_kinds(
        &self,
        id: &str,
        kinds: &[&str],
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.scan(id, 0, &mut |rec| {
            if kinds.contains(&rec.kind.as_str()) { visit(rec) } else { true }
        })
    }
    /// `scan_kinds`, strict like `scan_strict`; a file store uses a segment's kind copy only if
    /// every line read whole.
    fn scan_kinds_strict(
        &self,
        id: &str,
        kinds: &[&str],
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.scan_strict(id, 0, &mut |rec| {
            if kinds.contains(&rec.kind.as_str()) { visit(rec) } else { true }
        })
    }
    /// `scan_kinds` past `after` (restore-point load, `hub/restore_point.rs`).
    fn scan_kinds_after(
        &self,
        id: &str,
        after: u64,
        kinds: &[&str],
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        if after == 0 {
            return self.scan_kinds(id, kinds, visit);
        }
        self.scan(id, after, &mut |rec| {
            if kinds.contains(&rec.kind.as_str()) { visit(rec) } else { true }
        })
    }
    /// `scan_kinds_after`, strict as `scan_kinds_strict` is.
    fn scan_kinds_after_strict(
        &self,
        id: &str,
        after: u64,
        kinds: &[&str],
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        if after == 0 {
            return self.scan_kinds_strict(id, kinds, visit);
        }
        self.scan_strict(id, after, &mut |rec| {
            if kinds.contains(&rec.kind.as_str()) { visit(rec) } else { true }
        })
    }
    /// `scan_kinds` of only records whose head (`store/kind_heads.rs`) `keep` keeps; a file
    /// store parses nothing else. `keep` may over-keep, never under-keep, and may see a head
    /// twice (fork join, segment reread).
    fn scan_kinds_keyed(
        &self,
        id: &str,
        kinds: &[&str],
        keep: &mut dyn FnMut(&KindHead<'_>) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.scan_kinds(id, kinds, &mut |rec| {
            let kept = keep(&KindHead::of(&rec));
            !kept || visit(rec)
        })
    }
    /// `id`'s saved restore point (`hub/restore_point.rs`).
    fn restore_point(&self, _id: &str) -> Option<Vec<u8>> {
        None
    }
    /// Saves `id`'s restore point atomically.
    fn save_restore_point(&self, _id: &str, _bytes: &[u8]) -> Result<()> {
        Ok(())
    }
    /// `id`'s saved inbox point (`hub/inbox_point.rs`).
    fn inbox_point(&self, _id: &str) -> Option<Vec<u8>> {
        None
    }
    /// Saves `id`'s inbox point atomically.
    fn save_inbox_point(&self, _id: &str, _bytes: &[u8]) -> Result<()> {
        Ok(())
    }
    /// Search records, archives unthawed.
    fn search_records(&self, id: &str, visit: &mut dyn FnMut(EventRecord)) -> Result<()> {
        self.scan_kinds(id, crate::session_search::KINDS, &mut |rec| {
            visit(rec);
            true
        })
    }

    /// Use the warm text index, or stream the messages out of an archived log.
    fn conversation_entries(
        &self,
        id: &str,
        visit: &mut dyn FnMut(crate::session_search::Entry),
    ) -> Result<()> {
        if self.is_cold(id) {
            crate::session_search::project_records(|feed| self.search_records(id, feed), visit)
        } else {
            self.text_entries(id, visit)
        }
    }

    /// [`RecordHead`]s from the start. A file store parses no line: host adoption reads the log
    /// 4x, and parsing held big-red's daemon at a core for minutes.
    fn scan_heads(&self, id: &str, visit: &mut dyn FnMut(&RecordHead<'_>) -> bool) -> Result<()> {
        self.scan(id, 0, &mut |rec| visit(&RecordHead::parsed(&rec)))
    }
    /// `scan_heads` from `from` with [`LinePos`] (`hub/hosts/checkpoint.rs` resume). A file
    /// store starts at `hint` if it still holds `from`, else at its segment.
    fn scan_heads_from(
        &self,
        id: &str,
        from: u64,
        _hint: Option<LinePos>,
        visit: &mut dyn FnMut(&RecordHead<'_>, Option<LinePos>) -> bool,
    ) -> Result<()> {
        self.scan_heads(id, &mut |head| head.seq < from || visit(head, None))
    }
    /// `id`'s checkpoint (`hub/hosts/checkpoint.rs`).
    fn adoption_checkpoint(&self, _id: &str) -> Option<Vec<u8>> {
        None
    }
    /// Saves `id`'s adoption checkpoint atomically. Owned: a long chat's is MBs, and a copy
    /// was the restart peak (`restartPeakRss`, infinite-chats).
    fn save_adoption_checkpoint(&self, _id: &str, _bytes: Vec<u8>) -> Result<()> {
        Ok(())
    }
    /// Messages, oldest first, from `store/text_index.rs` plus the unindexed tail.
    fn text_entries(
        &self,
        id: &str,
        visit: &mut dyn FnMut(crate::session_search::Entry),
    ) -> Result<()> {
        let mut projector = crate::session_search::Projector::default();
        self.scan_kinds(id, crate::session_search::KINDS, &mut |rec| {
            projector.feed(&rec);
            true
        })?;
        projector.entries.into_iter().for_each(visit);
        Ok(())
    }
    /// Make every appended record durable (called on shutdown).
    fn flush(&self) -> Result<()> {
        Ok(())
    }
    /// Waits up to `timeout` for all appends to be durable; false on timeout. Tests and tools
    /// only. Local and Memory stores never sync, so return true.
    fn wait_durable(&self, timeout: std::time::Duration) -> Result<bool> {
        let _ = timeout;
        Ok(true)
    }
    /// See `server/durable_gate.rs`. None: appends unjournaled.
    fn durability(&self) -> Option<Durability> {
        None
    }
    /// LSN of the last append; [`Durability::durable`] passes it once all up to it (and a new
    /// chat's folder) are durable.
    fn appended_lsn(&self) -> Option<u64> {
        None
    }
    /// Restart request: `Some(reason)` once unsafe to continue (journal store's frozen
    /// checkpoint).
    fn stop_reason(&self) -> Option<tokio::sync::watch::Receiver<Option<String>>> {
        None
    }
    /// Shutdown done: waits for writes, then refuses all. Next daemon may read once
    /// `daemon.lock` drops (`Hub::shutdown_all`).
    fn seal(&self) {}
    /// Close the session's log until it is next written (a closed session's).
    fn close_log(&self, _id: &str) {}
    /// Log's `seq` at last compaction.
    fn compacted_seq(&self, _id: &str) -> Option<u64> {
        None
    }
    /// Newest segment's write time, ms. None: no log on disk.
    fn log_written_at(&self, _id: &str) -> Option<u64> {
        None
    }
    /// Stages compacted segments (not on dry run). None: no log.
    fn stage_compaction(&self, _id: &str, _mode: CompactMode) -> Result<Option<Staged>> {
        Ok(None)
    }
    /// False if the log changed. Caller holds append lock.
    fn commit_compaction(&self, _id: &str, _staged: Staged) -> Result<bool> {
        Ok(false)
    }
    /// Truncates past `after` under the caller's append lock; false if the log changed
    /// (`hub/journal_restore.rs`).
    fn truncate_after(&self, id: &str, after: u64) -> Result<bool> {
        match self.stage_compaction(id, CompactMode::Truncate { after })? {
            Some(staged) => self.commit_compaction(id, staged),
            None => Ok(false),
        }
    }
    /// Durably replaces chat `id`'s parked records (`hub/restore_writer.rs`) beside its log;
    /// None removes them. Seqless: the restore needs those past the log's end.
    fn keep_parked(&self, _id: &str, _kept: Option<&[u8]>) -> Result<()> {
        Ok(())
    }
    /// What [`Store::keep_parked`] last kept for chat `id`.
    fn kept_parked(&self, _id: &str) -> Result<Option<Vec<u8>>> {
        Ok(None)
    }
    /// Replaces slot `slot` (lowercase hex, `Deferral::slot`) with `held`, a deferred body
    /// (`store/deferred.rs`); None removes it. Kept before its stub is logged so a restart
    /// recovers it (`Hub::take_back_held`). Unsynced: kill-safe, not power-cut-safe. Never
    /// recreates a gone folder.
    fn keep_held(&self, _id: &str, _slot: &str, _held: Option<&[u8]>) -> Result<()> {
        Ok(())
    }
    /// Slots and bytes, unordered.
    fn kept_held(&self, _id: &str) -> Result<Vec<(String, Vec<u8>)>> {
        Ok(Vec::new())
    }
    /// Writes and checks a cold archive (`store/cold.rs`). None: no log.
    fn stage_cold(&self, _id: &str) -> Result<Option<StagedCold>> {
        Ok(None)
    }
    /// False if the log changed. Caller holds append lock.
    fn commit_cold(&self, _id: &str, _staged: StagedCold) -> Result<bool> {
        Ok(false)
    }
    /// Unarchives a cold chat; false if not archived. Reads do it implicitly.
    fn rehydrate(&self, _id: &str) -> Result<bool> {
        Ok(false)
    }
    /// The chat's log is in its cold archive. A few `lstat`s, no read.
    fn is_cold(&self, _id: &str) -> bool {
        false
    }
    /// Offloads the cold archive to opt-in cloud history (`cmux-session-cloud`), leaving a
    /// stub. Bytes freed, or None.
    fn offload_cold(&self, _id: &str) -> Result<Option<u64>> {
        Ok(None)
    }
    /// Registers this machine's cloud GC root naming every blob offloaded here (roots expire
    /// after 90 days). Call per batch. Blobs named, or None.
    fn register_cloud_root(&self) -> Result<Option<usize>> {
        Ok(None)
    }
    /// Cloud config reads; no request.
    fn cloud_configured(&self) -> bool {
        false
    }
    /// In cloud: stub, no `cold.zst`.
    fn offloaded(&self, _id: &str) -> bool {
        false
    }
    /// Hook on any rehydrate; the hub drops the preview (`hub/cold_archive.rs`). Runs inside
    /// store locks: take none a caller may hold. Set once.
    fn on_rehydrate(&self, _hook: RehydrateHook) {}
    /// Archives up to `max` hot sealed segments at zstd `level` (`store/cold_segments.rs`).
    fn stage_cold_segments(
        &self,
        _id: &str,
        _max: usize,
        _level: i32,
    ) -> Result<Option<StagedColdSegments>> {
        Ok(None)
    }
    /// Unlocked prep: journal checkpoint must cover the segments. False: not now.
    fn prepare_cold_segments(&self, _id: &str, _staged: &StagedColdSegments) -> Result<bool> {
        Ok(true)
    }
    /// Commits unchanged archives under the append lock.
    fn commit_cold_segments(&self, _id: &str, _staged: StagedColdSegments) -> Result<ColdMoved> {
        Ok(ColdMoved::default())
    }
    /// Finishes a crashed segment move.
    fn settle_cold_segments(&self, _id: &str) -> Result<()> {
        Ok(())
    }
    /// Restores cold segments to `.ndjson`, SHA-256-checked (`cmux chats warm`).
    fn warm_cold_segments(&self, _id: &str) -> Result<ColdWarmed> {
        Ok(ColdWarmed::default())
    }
    /// Hook on segment rollover, under writers' lock: note id, wake worker. Set once.
    fn on_segment_sealed(&self, _hook: SealHook) {}
    /// Hook every [`GROWN_EVERY`] bytes (`hub/pack_as_it_grows.rs`), after the write, outside
    /// writers'/segment locks: note id, wake worker. Set once.
    fn on_log_grown(&self, _hook: SealHook) {}
    fn delete(&self, id: &str) -> Result<()>;
    fn session_dir(&self, _id: &str) -> Option<PathBuf> {
        None
    }
    /// Path only, lock-free, for callers not touching the chat's files; those use
    /// `session_dir` (journal store writes metadata first).
    fn session_path(&self, id: &str) -> Option<PathBuf> {
        self.session_dir(id)
    }
    /// `handoffs/` beside `sessions/`.
    fn handoff_dir(&self) -> Option<PathBuf> {
        None
    }
    /// Peer session cache: `peers/` beside `sessions/`.
    fn peer_cache_dir(&self) -> Option<PathBuf> {
        None
    }
    /// `briefs.json` (`hub/dispatch.rs`); None in memory so tasks name own-store sessions.
    fn briefs_path(&self) -> Option<PathBuf> {
        None
    }
    /// Forks' history written into logs; false: copied as records.
    fn writes_history(&self) -> bool {
        false
    }
    /// Marks `fork` as referencing before meta save, so deletes/compactions write history first.
    fn reserve_reference(&self, _fork: &str, _reference: &HistoryRef) -> Result<()> {
        Ok(())
    }
    /// Takes back a [`Store::reserve_reference`] of a fork that was not made.
    fn forget_reference(&self, _fork: &str) {}
    /// Pre-replace/remove: forks copy `id`'s history; none join until [`Store::end_release`]
    /// (#37020). Use [`fence_history`].
    fn release_history(&self, _id: &str) -> Result<()> {
        Ok(())
    }
    /// Ends one [`Store::release_history`].
    fn end_release(&self, _id: &str) {}
    /// Writes fork history as the log's first segment.
    fn history_writer(&self, _id: &str) -> Result<Option<Box<dyn HistoryWriter + '_>>> {
        Ok(None)
    }
    /// `audit/` beside `sessions/` (`hub/audit_log.rs`).
    fn audit_dir(&self) -> Option<PathBuf> {
        None
    }
    /// `usage-trackers/` beside `sessions/` (`hub/usage_view.rs`).
    fn usage_tracker_dir(&self) -> Option<PathBuf> {
        None
    }
}

/// Fallback via `scan_back`.
pub(crate) fn newest_window_by_scan<S: Store + ?Sized>(
    store: &S,
    id: &str,
    before: u64,
    n: u64,
) -> Result<NewestWindow> {
    let mut window = NewestWindow::default();
    let mut seen = 0u64;
    store.scan_back(id, 0, before, &|_, _| false, &mut |rec| {
        window.newest = window.newest.max(rec.seq);
        seen += 1;
        if seen > n {
            window.after = rec.seq;
            return false;
        }
        true
    })?;
    Ok(window)
}

mod log_line;
pub use log_line::RecordHead;

/// Segment and line byte offset.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct LinePos {
    pub segment: u32,
    pub offset: u64,
}

#[cfg(test)]
pub(crate) use log_line::PARSED_LINES;

use log_line::{
    first_seq, for_each_line_rev, for_each_line_rev_between, for_each_line_rev_from, offset_of_seq,
    parse_record, record_dir, record_kind, record_seq, start_of_seq,
};

pub fn open(config: &StoreConfig, root: &Path) -> Result<Box<dyn Store>> {
    Ok(match config.mode {
        StoreMode::Memory => Box::new(MemoryStore::default()),
        StoreMode::Local => Box::new(journal_store::JournalStore::open(
            config,
            root,
            std::sync::Arc::new(journal_store::FencedStorage::daemon()),
            cmux_journal::Config::default(),
        )?),
    })
}

/// Replays `home`'s leftover event journal into its logs and `session.json` files, then
/// checkpoints and retires it, so `sessions/` stand alone. For daemonless folder moves
/// (`cmux-tui`'s `build_adopt`): an unclean stop leaves changes only in the journal. Caller
/// holds `daemon.lock`.
pub fn catch_up_journal(config: &StoreConfig, home: &Path) -> Result<()> {
    journal_store::catch_up(config, home)
}

mod durability;
pub use durability::{Durability, FULL_WAIT, ShowAfter};

/// Equal metadata, equal digest.
pub type MetaDigest = [u8; 32];
pub(crate) use durability::{RecordClass, record_class, streamed};
mod journal_store;
#[cfg(test)]
pub(crate) use journal_store::open_with_journal;
#[cfg(test)]
pub(crate) use journal_store::{DISK_RESERVE, set_test_free};
mod log_sync;
mod segment_writer;
pub use segment_writer::GROWN_EVERY;
use segment_writer::SegmentWriter;
pub mod open_logs;
#[cfg(test)]
pub(crate) use journal_store::{
    hold_next_read_fence_on_this_thread, pause_next_log_write_on_this_thread,
};
pub(crate) use log_sync::SyncFailed;
#[cfg(all(test, unix))]
mod sync_model;

mod memory;
pub use memory::MemoryStore;
#[cfg(test)]
pub(crate) use memory::{COPY_FORKS, REFUSE_APPENDS};

// ----------------------------------------------------------------- local

/// A chat's restore point, beside its `session.json` (`hub/restore_point.rs`).
const RESTORE_POINT: &str = "restore-point.json";
const INBOX_POINT: &str = "inbox-point.json";
/// See `hub/hosts/checkpoint.rs`.
const ADOPTION_CHECKPOINT: &str = "adoption-checkpoint.json";

/// Held-home read; None if unreadable.
fn held_file_bytes(path: &Path) -> Option<Vec<u8>> {
    let mut bytes = Vec::new();
    crate::home_fs::private_state_file(path).ok()?.read_to_end(&mut bytes).ok()?;
    Some(bytes)
}

pub struct LocalStore {
    root: PathBuf,
    segment_bytes: u64,
    writers: Mutex<Writers>,
    /// The most logs held open ([`open_logs`]).
    open_logs: usize,
    /// Write read-lock vs `seal`: lands before or never.
    sealed: std::sync::RwLock<bool>,
    /// Close-sync failed: journal store then keeps all lines in its journal.
    sync_failed: std::sync::atomic::AtomicBool,
    /// [`Store::unlisted`]: folders whose `session.json` is there and did not read.
    unlisted: Mutex<std::collections::BTreeSet<String>>,
    /// Per-chat lock for changes removing a log copy (`store/cold.rs`,
    /// `store/cold_segments.rs`). Taken after the writers' lock; a rehydrate runs once.
    cold: cold::ChatLocks,
    /// Tag in temp cold-segment names: settle removes only other stores' (#43562 review F1).
    cold_tag: String,
    /// [`Store::on_rehydrate`].
    rehydrate_hook: std::sync::OnceLock<RehydrateHook>,
    /// [`Store::on_segment_sealed`].
    seal_hook: std::sync::OnceLock<SealHook>,
    /// [`Store::on_log_grown`].
    grow_hook: std::sync::OnceLock<SealHook>,
    /// The parts files written or read (`store/meta_parts.rs`).
    parts: meta_parts::PartsMemo,
    /// The segments' record heads a keyed scan read (`store/kind_heads.rs`).
    kind_heads: kind_heads::KindHeads,
    /// Checked kind copies.
    kind_index_checks: kind_index::Checked,
    /// Each segment's first seq, once read (`store/segment_starts.rs`).
    pub(crate) segment_starts: segment_starts::SegmentStarts,
    segment_table: segment_table::SegmentTable,
    #[cfg(test)]
    pub(crate) meta_saves: std::sync::Arc<std::sync::atomic::AtomicU64>,
}

/// Open logs, LRU-capped (`store/open_logs.rs`).
#[derive(Default)]
struct Writers {
    open: HashMap<String, SegmentWriter>,
    /// Counts appends; a writer's `used` is the count at its last one.
    clock: u64,
    /// Rewrite counts (`store/log_bytes.rs`), under this lock.
    stamps: HashMap<String, u64>,
}

/// Kept during journal restore.
const PARKED: &str = "parked.json";
/// Held tool output bodies.
const HELD: &str = "held";

impl LocalStore {
    pub fn new(root: PathBuf, segment_bytes: u64) -> Result<Self> {
        crate::config::private_state_dir(&root)
            .with_context(|| format!("create private store {}", root.display()))?;
        Ok(Self {
            root,
            segment_bytes: segment_bytes.max(64 * 1024),
            writers: Mutex::new(Writers::default()),
            open_logs: open_logs::now(),
            sealed: Default::default(),
            sync_failed: Default::default(),
            unlisted: Default::default(),
            cold: Default::default(),
            cold_tag: format!("{}x{}", std::process::id(), uuid::Uuid::now_v7().simple()),
            rehydrate_hook: Default::default(),
            seal_hook: Default::default(),
            grow_hook: Default::default(),
            parts: Default::default(),
            kind_heads: Default::default(),
            kind_index_checks: Default::default(),
            segment_starts: Default::default(),
            segment_table: Default::default(),
            #[cfg(test)]
            meta_saves: Default::default(),
        })
    }

    /// Held through a write; refused once the store is sealed (`Store::seal`).
    fn writable(&self) -> Result<std::sync::RwLockReadGuard<'_, bool>> {
        let sealed = self.sealed.read().unwrap_or_else(std::sync::PoisonError::into_inner);
        if *sealed {
            anyhow::bail!("the store is sealed: the daemon has shut down");
        }
        Ok(sealed)
    }

    fn dir(&self, id: &str) -> PathBuf {
        self.root.join(id)
    }

    /// The log's segments, oldest first. A half-done cut (`store/compact.rs` `finish_cut_locked`)
    /// is finished first, so no reader sees unevenly cut segments (#37284 F2). A cold chat is
    /// rehydrated first; listing is retaken regardless, as another thread may have restored it
    /// (#39141).
    fn segments(&self, id: &str) -> Result<SegmentList> {
        let (segments, cut_pending) = self.list_segments(id)?;
        if !cut_pending {
            return Ok(segments);
        }
        // A sealed store writes nothing: the next daemon finishes it.
        let Ok(_open) = self.writable() else { return Ok(segments) };
        let mut writers = self.writers.lock_or_recover();
        self.finish_cut_locked(id, &mut writers)?;
        drop(writers);
        Ok(self.list_segments(id)?.0)
    }

    /// The log's segments in order, and whether a cut's intent (`store/compact.rs` `CUT`) is
    /// beside them, from one listing. Rehydrates a cold archive first (`store/cold.rs`) and decodes
    /// segments zstd'd in place by an outside tool (`store/sealed_segments.rs`).
    fn list_segments(&self, id: &str) -> Result<(SegmentList, bool)> {
        let (mut segments, mut cut_pending, sealed) = self.listed_files(id)?;
        if sealed {
            match self.thaw_sealed(id) {
                Ok(0) => {}
                Ok(_) => (segments, cut_pending, _) = self.listed_files(id)?,
                Err(e) => tracing::warn!(session = %id, "sealed segments stay sealed: {e:#}"),
            }
        }
        if segments.is_empty() {
            self.rehydrate(id)?;
            let (segments, cut_pending, _) = self.listed_files(id)?;
            return Ok((segments, cut_pending));
        }
        Ok((segments, cut_pending))
    }

    /// The segments on the disk now, never rehydrated.
    fn segment_files(&self, id: &str) -> Result<SegmentList> {
        Ok(self.listed_files(id)?.0)
    }

    /// [`Self::segment_files`], whether a cut's intent is beside them, and whether any segment is
    /// zstd'd in place with no plain twin (`store/sealed_segments.rs`).
    fn listed_files(&self, id: &str) -> Result<(SegmentList, bool, bool)> {
        self.segment_table.list(id, &self.dir(id).join("events"))
    }

    fn list_entry(
        &self,
        root: &crate::home_fs::PrivateDir,
        name: &std::ffi::OsStr,
    ) -> Result<Option<SessionMeta>> {
        let entry = match root.entry(name) {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            other => other?,
        };
        let session = root.path().join(name);
        anyhow::ensure!(!entry.is_symlink, "session entry {} is a link", session.display());
        if !entry.is_dir {
            return Ok(None);
        }
        let held = self.validate_session_dir(root, name)?;
        let path = session.join("session.json");
        let id = name.to_string_lossy().into_owned();
        let file = match held.private_file(std::ffi::OsStr::new("session.json")) {
            Ok(file) => file,
            Err(error) => {
                if !is_not_found(&error) {
                    self.mark_unlisted(&id, true);
                }
                return Ok(None);
            }
        };
        let mut text = String::new();
        BufReader::new(file).read_to_string(&mut text)?;
        // Only a closed chat can be a purged one revived by a late save; open chats skip
        // segment enumeration until their log read.
        if let Ok(meta) = serde_json::from_str::<StatusOnly>(&text)
            && self.purged_startup_entry(&id, meta.status)?
        {
            return Ok(None);
        }
        match serde_json::from_str::<SessionMeta>(&text) {
            Ok(mut meta) => {
                self.parts.merge_held(&held, text.as_bytes(), &mut meta);
                self.mark_unlisted(&id, false);
                Ok(Some(meta))
            }
            Err(e) => {
                tracing::warn!("skip {}: {e}", path.display());
                self.mark_unlisted(&id, true);
                Ok(None)
            }
        }
    }

    fn mark_unlisted(&self, id: &str, unread: bool) {
        let mut unlisted = self.unlisted.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if unread {
            unlisted.insert(id.to_owned());
        } else {
            unlisted.remove(id);
        }
    }

    /// Exact reads apply the background list's directory checks (neither may be a link)
    /// before trusting metadata or a log.
    fn validate_session_dir(
        &self,
        root: &crate::home_fs::PrivateDir,
        name: &std::ffi::OsStr,
    ) -> Result<crate::home_fs::PrivateDir> {
        let session = root.child(name)?;
        match session.child(std::ffi::OsStr::new("events")) {
            Err(error) if is_not_found(&error) => {}
            Err(error) => return Err(error),
            Ok(_) => {}
        }
        Ok(session)
    }

    fn purged_startup_entry(&self, id: &str, status: SessionStatus) -> Result<bool> {
        Ok(status == SessionStatus::Closed && !self.has_records(id)?)
    }

    /// Whether the log holds a record: a nonempty segment (unread), or a compaction record
    /// (`store/compact.rs`). The hub logs `created` right after a first save, so a record with
    /// no log is a purged session a late save wrote back. A cold archive (`store/cold.rs`), its
    /// cloud stub, and an in-place zstd segment (`store/sealed_segments.rs`) count, unopened.
    fn has_records(&self, id: &str) -> Result<bool> {
        // A home no longer held is an error, never "no record", which would read as
        // purged (#41721 review F1).
        if crate::home_fs::try_exists_nofollow(self.marker(id))?
            || crate::home_fs::try_exists_nofollow(self.cold_path(id))?
            || crate::home_fs::try_exists_nofollow(self.cloud_stub_path(id))?
        {
            return Ok(true);
        }
        let (segments, _, sealed) = self.listed_files(id)?;
        if sealed {
            return Ok(true);
        }
        for (_, path) in segments {
            // An unreadable segment counts as a log: the session is listed as before.
            match crate::home_fs::symlink_metadata(&path) {
                Ok(meta) if meta.len() == 0 => {}
                _ => return Ok(true),
            }
        }
        Ok(false)
    }

    fn open_writer(&self, id: &str) -> Result<SegmentWriter> {
        let dir = self.dir(id).join("events");
        crate::config::private_state_dir(&self.dir(id))?;
        crate::config::private_state_dir(&dir)?;
        // Under the writers' lock (`append_line`), which finished any half-done cut.
        let (segs, _) = self.list_segments(id)?;
        // Never append to `000000`: a fork's history renamed in whole (`history_writer`) would
        // replace the record (review of #37020); continue in `000001`. Nor to a cold segment's
        // archive (`store/cold_segments.rs`): continue in the next.
        let (index, path) = match segs.last().filter(|(i, _)| *i > 0) {
            Some((i, p)) if cold_segments::is_cold(p) => {
                (i + 1, dir.join(format!("{:06}.ndjson", i + 1)))
            }
            Some((i, p)) => (*i, p.clone()),
            None => (1, dir.join("000001.ndjson")),
        };
        let file = open_private_append(&path)?;
        let written = cut_torn_tail(&file, &path)?;
        Ok(SegmentWriter::new(index, file, written, 0))
    }
}

fn is_not_found(error: &anyhow::Error) -> bool {
    error.downcast_ref::<std::io::Error>().is_some_and(|e| e.kind() == std::io::ErrorKind::NotFound)
}

/// A session record's status alone, read without the rest of the record.
#[derive(Deserialize)]
struct StatusOnly {
    status: SessionStatus,
}

/// Per-kind write budget (`cmux_tui_platform::write_budget`): past 8 MiB or 20,000
/// records an hour, or mostly repeats, is a writer to fix.
static EVENT_LOG_BUDGET: std::sync::LazyLock<cmux_tui_platform::write_budget::WriteBudget> =
    std::sync::LazyLock::new(|| {
        cmux_tui_platform::write_budget::WriteBudget::new(
            "acpmux event log",
            cmux_tui_platform::write_budget::WriteLimits {
                bytes: 8 << 20,
                records: 20_000,
                repeat_percent: 50,
                repeat_floor: 200,
            },
        )
    });

/// Counts `record`'s `bytes` against [`EVENT_LOG_BUDGET`] (debug, tests,
/// `CMUX_WRITE_BUDGET=1`); warns once a kind is over.
fn note_write_budget(record: &EventRecord, bytes: usize) {
    if !cmux_tui_platform::write_budget::WriteBudget::enabled() {
        return;
    }
    if let Some(warning) = EVENT_LOG_BUDGET.note(&record.kind, bytes, &record.msg, now_ms()) {
        tracing::warn!("{warning}");
    }
}

/// Truncates `path` to `len` via its own write handle: the writer's is append-only (Windows
/// `FILE_APPEND_DATA`; truncate needs `FILE_WRITE_DATA`). Same owner-only, no-link checks
/// (`journal_store::repair::open_segment_to_write`).
fn cut_back(path: &Path, len: u64) -> Result<()> {
    #[cfg(test)]
    if test_write_fault::take_cut_failure() {
        anyhow::bail!("a failed cut (a test)");
    }
    let file = journal_store::repair::open_segment_to_write(path)?;
    file.set_len(len)?;
    #[cfg(all(test, unix))]
    sync_model::cut(&file, len);
    Ok(())
}

/// Cuts an append segment back to its last whole line; returns the new length. Bytes past
/// the last newline are a torn append (kill, full disk) that would swallow the next record;
/// they were never a record.
fn cut_torn_tail(file: &File, path: &Path) -> Result<u64> {
    use std::io::{Seek, SeekFrom};
    let len = file.metadata()?.len();
    if len == 0 {
        return Ok(0);
    }
    let mut reader = crate::config::private_state_file(path)?;
    let mut end = len;
    let mut chunk = vec![0u8; 64 * 1024];
    while end > 0 {
        let start = end.saturating_sub(chunk.len() as u64);
        // `end - start` never exceeds the chunk, so `get_mut` finds it.
        let want = usize::try_from(end - start)?;
        let Some(part) = chunk.get_mut(..want) else {
            anyhow::bail!("torn-tail read of {want} bytes is past its {} byte chunk", chunk.len());
        };
        reader.seek(SeekFrom::Start(start))?;
        reader.read_exact(part)?;
        if let Some(at) = part.iter().rposition(|b| *b == b'\n') {
            end = start + at as u64 + 1;
            break;
        }
        end = start;
    }
    if end < len {
        tracing::warn!(
            path = %path.display(),
            torn = len - end,
            "cutting a torn append from the end of an event log"
        );
        cut_back(path, end)?;
    }
    Ok(end)
}

#[cfg(debug_assertions)]
pub(crate) mod disk_fault;
#[cfg(test)]
pub(crate) mod test_write_fault;

/// [`LocalStore::history_writer`]'s segment `000000`.
struct SegmentZero {
    /// Taken by `commit`.
    file: Option<std::io::BufWriter<File>>,
    tmp: PathBuf,
    path: PathBuf,
    dir: PathBuf,
}

impl HistoryWriter for SegmentZero {
    fn write(&mut self, record: &EventRecord) -> Result<()> {
        let Some(file) = self.file.as_mut() else { anyhow::bail!("history segment committed") };
        serde_json::to_writer(&mut *file, record)?;
        file.write_all(b"\n")?;
        Ok(())
    }
    fn commit(mut self: Box<Self>) -> Result<()> {
        let Some(file) = self.file.take() else { anyhow::bail!("history segment committed") };
        let file = file.into_inner().map_err(|e| anyhow::anyhow!("{e}"))?;
        file.sync_all()?;
        crate::home_fs::rename(&self.tmp, &self.path)?;
        sync_directory(&self.dir)?;
        // `events/` and the chat folder may be new (a fork with no record yet): sync their
        // parents, or power loss could keep the meta and lose its history (review of #37020).
        for made in self.dir.ancestors().skip(1).take(2) {
            sync_directory(made)?;
        }
        Ok(())
    }
}

impl Drop for SegmentZero {
    /// One never committed leaves nothing; a committed one was renamed away.
    fn drop(&mut self) {
        let _ = crate::home_fs::remove_file(&self.tmp);
    }
}

impl Store for LocalStore {
    fn list(&self) -> Result<Vec<SessionMeta>> {
        // No sessions folder: no chat. An unreadable one is a failed list, never empty: an
        // empty list proves every chat gone (`hub/hosts.rs`).
        if !crate::home_fs::try_exists_nofollow(&self.root)? {
            return Ok(Vec::new());
        }
        let root = match crate::home_fs::PrivateDir::open(&self.root) {
            Ok(root) => root,
            Err(error) if is_not_found(&error) => return Ok(Vec::new()),
            Err(error) => return Err(error.context(format!("list {}", self.root.display()))),
        };
        // Only enumeration fails the pass. Entry checks belong to each worker.
        let entries = root.names()?;
        if entries.is_empty() {
            return Ok(Vec::new());
        }
        // The checked store is held for the pass; workers check only their chats' folders.
        let workers = std::thread::available_parallelism().map_or(1, usize::from).min(8);
        std::thread::scope(|scope| {
            let workers: Vec<_> = entries
                .chunks(entries.len().div_ceil(workers))
                .map(|chunk| {
                    let root = &root;
                    scope.spawn(move || {
                        let mut metas = Vec::new();
                        for name in chunk {
                            // A refused or unreadable chat is skipped (counted unread), never fails the list.
                            match self.list_entry(root, name) {
                                Ok(Some(meta)) => metas.push(meta),
                                Ok(None) => {}
                                Err(e) => {
                                    tracing::warn!(
                                        "skip {}: {e:#}",
                                        root.path().join(name).display()
                                    );
                                    let id = name.to_string_lossy().into_owned();
                                    self.mark_unlisted(&id, true);
                                }
                            }
                        }
                        Ok::<_, anyhow::Error>(metas)
                    })
                })
                .collect();
            let mut metas = Vec::new();
            for worker in workers {
                metas.extend(
                    worker.join().map_err(|_| anyhow::anyhow!("store list worker failed"))??,
                );
            }
            Ok(metas)
        })
    }

    fn unlisted(&self) -> Vec<String> {
        let unlisted = self.unlisted.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        unlisted.iter().cloned().collect()
    }

    fn load(&self, id: &str) -> Result<Option<SessionMeta>> {
        // An absent chat needs only search access, before opening folders for reading.
        if !crate::home_fs::try_exists_nofollow(self.dir(id))? {
            return Ok(None);
        }
        let root = match crate::home_fs::PrivateDir::open(&self.root) {
            Err(error) if is_not_found(&error) => return Ok(None),
            other => other?,
        };
        let held = match self.validate_session_dir(&root, std::ffi::OsStr::new(id)) {
            Err(error) if is_not_found(&error) => return Ok(None),
            other => other?,
        };
        let file = match held.private_file(std::ffi::OsStr::new("session.json")) {
            Err(error) if is_not_found(&error) => return Ok(None),
            other => other?,
        };
        let mut text = String::new();
        BufReader::new(file).read_to_string(&mut text)?;
        let mut meta: SessionMeta = serde_json::from_str(&text)?;
        self.parts.merge_held(&held, text.as_bytes(), &mut meta);
        Ok(Some(meta))
    }

    fn load_startup(&self, id: &str) -> Result<Option<SessionMeta>> {
        let Some(meta) = self.load(id)? else { return Ok(None) };
        if self.purged_startup_entry(id, meta.status)? {
            return Ok(None);
        }
        Ok(Some(meta))
    }

    fn save(&self, meta: &SessionMeta) -> Result<()> {
        #[cfg(test)]
        self.meta_saves.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let _open = self.writable()?;
        let dir = self.dir(&meta.id);
        crate::config::private_state_dir(&dir)?;
        // Changed large fields (`store/meta_parts.rs`), then the rest.
        let parts = self.parts.write(&dir, meta)?;
        let text = meta_parts::to_string_pretty(meta, &parts)?;
        meta_parts::note_written(text.len());
        write_atomic(&dir.join("session.json"), text.as_bytes())
    }

    fn flush_session(&self, id: &str) -> Result<()> {
        let writers = self.writers.lock_or_recover();
        if let Some(writer) = writers.open.get(id) {
            log_sync::sync_segment(writer.file(), true).map_err(SyncFailed)?;
        }
        let session = self.dir(id);
        sync_directory(&session.join("events"))?;
        sync_directory(&session)?;
        sync_directory(&self.root)?;
        Ok(())
    }

    fn append(&self, id: &str, record: &EventRecord) -> Result<()> {
        let mut line = serde_json::to_string(record)?;
        line.push('\n');
        note_write_budget(record, line.len());
        self.append_line(id, line.as_bytes())
    }

    fn read_log(
        &self,
        id: &str,
        from: u64,
        filter: LogFilter<'_>,
        stamp: u64,
        marks: &mut LogMarks,
        out: &mut Vec<u8>,
    ) -> Result<LogChunk> {
        self.read_log_bytes(id, from, filter, stamp, marks, out)
    }

    fn read_log_part(
        &self,
        id: &str,
        seq: u64,
        offset: u64,
        max: usize,
        stamp: u64,
        marks: &mut LogMarks,
        out: &mut Vec<u8>,
    ) -> Result<LogPart> {
        self.read_log_part_bytes(id, seq, offset, max, stamp, marks, out)
    }

    fn log_stamp(&self, id: &str) -> Result<u64> {
        self.read_stamp(id)
    }

    fn bump_log_stamp(&self, id: &str, by: u64) -> Result<()> {
        self.bump_stamp(id, by)
    }

    fn writes_history(&self) -> bool {
        true
    }

    /// Segment `000000`, written under a temp name and renamed whole.
    fn history_writer(&self, id: &str) -> Result<Option<Box<dyn HistoryWriter + '_>>> {
        // An archived log comes back before a segment is written beside it.
        self.rehydrate(id)?;
        #[cfg(test)]
        log_sync::hold(&cold::HOLD_AFTER_HISTORY_REHYDRATE);
        let _open = self.writable()?;
        let dir = self.dir(id).join("events");
        crate::config::private_state_dir(&self.dir(id))?;
        crate::config::private_state_dir(&dir)?;
        let path = dir.join("000000.ndjson");
        let tmp = dir.join("000000.ndjson.history");
        let _ = crate::home_fs::remove_file(&tmp);
        let file = std::io::BufWriter::with_capacity(256 * 1024, open_private_append(&tmp)?);
        Ok(Some(Box::new(SegmentZero { file: Some(file), tmp, path, dir })))
    }

    /// Reads only past `after`: skips segments wholly before it and passes earlier lines on
    /// `seq` alone, unparsed. A forward page costs its records, not the prefix (perf100: a
    /// 70 MB log in 10,000-record pages reparsed all earlier ones each page).
    fn scan(&self, id: &str, after: u64, visit: &mut dyn FnMut(EventRecord) -> bool) -> Result<()> {
        self.scan_lines(id, after, false, None, visit)
    }

    fn scan_matching(
        &self,
        id: &str,
        after: u64,
        may_match: &dyn Fn(&[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.scan_lines(id, after, false, Some(may_match), visit)
    }

    fn scan_raw(&self, id: &str, after: u64, visit: &mut dyn FnMut(&[u8]) -> bool) -> Result<()> {
        self.log_lines(id, after, false, &mut |line, _| Ok(visit(line)))
    }

    fn scan_strict(
        &self,
        id: &str,
        after: u64,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.scan_lines(id, after, true, None, visit)
    }

    /// Reads from `hint` if its line holds `from` (an adoption checkpoint), else from the
    /// segment holding `from`, passing earlier lines on `seq` alone.
    fn scan_heads_from(
        &self,
        id: &str,
        from: u64,
        hint: Option<LinePos>,
        visit: &mut dyn FnMut(&RecordHead<'_>, Option<LinePos>) -> bool,
    ) -> Result<()> {
        use std::io::{Seek, SeekFrom};
        let segments = self.segments(id)?;
        let mut line = Vec::new();
        let hinted = hint.and_then(|h| {
            let (index, (_, path)) =
                segments.iter().enumerate().find(|(_, (n, _))| *n == h.segment)?;
            let mut reader =
                BufReader::with_capacity(64 * 1024, crate::config::private_state_file(path).ok()?);
            reader.seek(SeekFrom::Start(h.offset)).ok()?;
            line.clear();
            reader.read_until(b'\n', &mut line).ok()?;
            (record_seq(&line) == Some(from)).then_some((index, h.offset, reader))
        });
        let (start, mut first) = match hinted {
            Some((index, offset, reader)) => (index, Some((offset, reader))),
            None => (self.segment_starts.start(id, &segments, from.saturating_sub(1))?, None),
        };
        for (index, path) in segments.get(start..).unwrap_or_default() {
            let (mut pos, mut reader) = match first.take() {
                Some((offset, reader)) => (offset, reader),
                None => {
                    line.clear();
                    let file = crate::config::private_state_file(path)?;
                    (0, BufReader::with_capacity(256 * 1024, file))
                }
            };
            loop {
                // The hinted line was read already.
                let n =
                    if line.is_empty() { reader.read_until(b'\n', &mut line)? } else { line.len() };
                if n == 0 {
                    break;
                }
                let at = LinePos { segment: *index, offset: pos };
                pos += n as u64;
                let more = if line.iter().all(u8::is_ascii_whitespace)
                    || record_seq(&line).is_some_and(|seq| seq < from)
                {
                    true
                } else {
                    match RecordHead::read(&line) {
                        Some(head) => visit(&head, Some(at)),
                        None => match parse_record(&line) {
                            Ok(rec) if rec.seq >= from => {
                                visit(&RecordHead::parsed(&rec), Some(at))
                            }
                            _ => true,
                        },
                    }
                };
                line.clear();
                if !more {
                    return Ok(());
                }
            }
        }
        Ok(())
    }

    /// None if compacted since saved: compaction cuts strings in place (`store/compact.rs`),
    /// changing a fold. The first line is the compaction marker's digest.
    fn adoption_checkpoint(&self, id: &str) -> Option<Vec<u8>> {
        let mut bytes = held_file_bytes(&self.dir(id).join(ADOPTION_CHECKPOINT))?;
        let nl = bytes.iter().position(|&b| b == b'\n')?;
        if bytes[..nl] != *self.compaction_digest(id).as_bytes() {
            return None;
        }
        // In place: a long chat's checkpoint is tens of MB, which a copy held twice.
        bytes.drain(..=nl);
        Some(bytes)
    }

    fn save_adoption_checkpoint(&self, id: &str, mut bytes: Vec<u8>) -> Result<()> {
        let _open = self.writable()?;
        let dir = self.dir(id);
        // As `save_restore_point`: a chat whose folder went away gets no file again.
        let folder = crate::home_fs::symlink_metadata(&dir).is_ok_and(|m| m.file_type().is_dir());
        anyhow::ensure!(folder, "no folder for {id}");
        // Prepend the digest in place (`serde_json::to_vec` leaves room), not via a second buffer.
        let mut head = self.compaction_digest(id).into_bytes();
        head.push(b'\n');
        bytes.splice(..0, head);
        write_atomic(&dir.join(ADOPTION_CHECKPOINT), &bytes)
    }

    /// Reads each line's head (`RecordHead::read`); parses only requested lines or bad heads.
    fn scan_heads(&self, id: &str, visit: &mut dyn FnMut(&RecordHead<'_>) -> bool) -> Result<()> {
        let mut line = Vec::new();
        let mut pass = crate::perf_watch::LogPass::start(id, true);
        for (_, path) in self.segments(id)? {
            let mut reader =
                BufReader::with_capacity(256 * 1024, cold_segments::open_segment(&path)?);
            loop {
                line.clear();
                if reader.read_until(b'\n', &mut line)? == 0 {
                    break;
                }
                crate::perf_watch::LogPass::line(&mut pass, line.len());
                if line.iter().all(u8::is_ascii_whitespace) {
                    continue;
                }
                let more = match RecordHead::read(&line) {
                    Some(head) => visit(&head),
                    None => {
                        let Ok(rec) = parse_record(&line) else { continue };
                        visit(&RecordHead::parsed(&rec))
                    }
                };
                if !more {
                    return Ok(());
                }
            }
        }
        Ok(())
    }

    fn tail_after(&self, id: &str, after: u64) -> Result<(u64, u64)> {
        let mut count = 0;
        let mut last = after;
        let mut done = false;
        for (_, path) in self.segments(id)?.into_iter().rev() {
            for_each_line_rev(&path, &mut |line| {
                let Ok(rec) = serde_json::from_slice::<EventRecord>(line) else { return true };
                if rec.seq <= after {
                    done = true;
                    return false;
                }
                count += 1;
                last = last.max(rec.seq);
                true
            })?;
            if done {
                break;
            }
        }
        Ok((count, last))
    }

    fn scan_kinds(
        &self,
        id: &str,
        kinds: &[&str],
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.scan_kinds_in(id, kinds, false, visit)
    }

    fn scan_kinds_strict(
        &self,
        id: &str,
        kinds: &[&str],
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.scan_kinds_in(id, kinds, true, visit)
    }

    /// Backward from `before`, segment by segment, by seq headers; parses only bad headers.
    fn newest_window(&self, id: &str, before: u64, n: u64) -> Result<NewestWindow> {
        let mut window = NewestWindow::default();
        let mut seen = 0u64;
        let mut done = false;
        for (_, path) in self.segments(id)?.into_iter().rev() {
            if first_seq(&path)?.is_some_and(|first| first >= before) {
                continue;
            }
            let mut file = crate::config::private_state_file(&path)?;
            let end = offset_of_seq(&mut file, before)?;
            for_each_line_rev_from(&mut file, end, &mut |line| {
                let Some(seq) = record_seq(line).or_else(|| parse_record(line).ok().map(|r| r.seq))
                else {
                    return true;
                };
                if seq >= before {
                    return true;
                }
                window.newest = window.newest.max(seq);
                seen += 1;
                if seen > n {
                    window.after = seq;
                    done = true;
                    return false;
                }
                true
            })?;
            if done {
                break;
            }
        }
        Ok(window)
    }

    /// Through the kind copies (`store/kind_index.rs`) from the segment holding `after + 1`
    /// (`scan_kinds_past`): a log scan parses that whole segment per fold, reading more
    /// (`a_restored_chats_log_load_reads_the_copies_not_its_log`).
    fn scan_kinds_after(
        &self,
        id: &str,
        after: u64,
        kinds: &[&str],
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.scan_kinds_past(id, after, kinds, false, visit)
    }

    fn scan_kinds_after_strict(
        &self,
        id: &str,
        after: u64,
        kinds: &[&str],
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.scan_kinds_past(id, after, kinds, true, visit)
    }

    fn scan_kinds_keyed(
        &self,
        id: &str,
        kinds: &[&str],
        keep: &mut dyn FnMut(&KindHead<'_>) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.scan_kinds_keyed_in(id, kinds, keep, visit)
    }

    fn restore_point(&self, id: &str) -> Option<Vec<u8>> {
        std::fs::read(self.dir(id).join(RESTORE_POINT)).ok()
    }

    fn save_restore_point(&self, id: &str, bytes: &[u8]) -> Result<()> {
        let _open = self.writable()?;
        let dir = self.dir(id);
        // A deleted chat's folder gets no file again. Checked in the held home, not by path
        // (#41721 review F1).
        let folder = crate::home_fs::symlink_metadata(&dir).is_ok_and(|m| m.file_type().is_dir());
        anyhow::ensure!(folder, "no folder for {id}");
        write_atomic(&dir.join(RESTORE_POINT), bytes)
    }

    fn inbox_point(&self, id: &str) -> Option<Vec<u8>> {
        std::fs::read(self.dir(id).join(INBOX_POINT)).ok()
    }

    fn save_inbox_point(&self, id: &str, bytes: &[u8]) -> Result<()> {
        let _open = self.writable()?;
        let dir = self.dir(id);
        // As the restore point (#41721 review F1).
        let folder = crate::home_fs::symlink_metadata(&dir).is_ok_and(|m| m.file_type().is_dir());
        anyhow::ensure!(folder, "no folder for {id}");
        write_atomic(&dir.join(INBOX_POINT), bytes)
    }

    fn text_entries(
        &self,
        id: &str,
        visit: &mut dyn FnMut(crate::session_search::Entry),
    ) -> Result<()> {
        self.text_entries_in(id, visit)
    }

    fn search_records(&self, id: &str, visit: &mut dyn FnMut(EventRecord)) -> Result<()> {
        if self.is_cold(id) {
            self.cold_search_records(id, visit)
        } else {
            self.scan_kinds(id, crate::session_search::KINDS, &mut |rec| {
                visit(rec);
                true
            })
        }
    }

    /// Segments newest first; a segment starting at or past `before` is skipped after one line.
    /// Reads backward in blocks from `before`'s offset (header search), never whole; lines in
    /// `skip` or at/past `before` pass unparsed. A page costs its bytes (perf100: each older
    /// page parsed its whole 8 MiB segment, and opening a chat read the log three times).
    fn scan_back(
        &self,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.scan_back_in(id, after, before, skip, None, visit, kind_index::ReadBackMode::Raw)
    }

    fn scan_back_matching(
        &self,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        may_match: &dyn Fn(&[u8], &[u8], &[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        let mode = kind_index::ReadBackMode::Raw;
        self.scan_back_in(id, after, before, skip, Some(may_match), visit, mode)
    }

    fn scan_back_indexed(
        &self,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        let mode = kind_index::ReadBackMode::Indexed;
        self.scan_back_in(id, after, before, skip, None, visit, mode)
    }

    fn scan_back_checked(
        &self,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        let mode = kind_index::ReadBackMode::Checked;
        self.scan_back_in(id, after, before, skip, None, visit, mode)
    }

    fn flush(&self) -> Result<()> {
        for w in self.writers.lock_or_recover().open.values() {
            log_sync::sync_segment(w.file(), false)?;
        }
        Ok(())
    }

    fn events(&self, id: &str, after: u64, limit: usize) -> Result<Vec<EventRecord>> {
        let mut out = Vec::new();
        self.scan(id, after, &mut |rec| {
            out.push(rec);
            out.len() < limit
        })?;
        Ok(out)
    }

    fn close_log(&self, id: &str) {
        let mut writers = self.writers.lock_or_recover();
        self.close_writer_locked(id, &mut writers);
    }

    fn compacted_seq(&self, id: &str) -> Option<u64> {
        LocalStore::compacted_seq(self, id)
    }

    fn log_written_at(&self, id: &str) -> Option<u64> {
        LocalStore::log_written_at(self, id)
    }

    fn stage_compaction(&self, id: &str, mode: CompactMode) -> Result<Option<Staged>> {
        // Unsealed: staging only writes copies, and a large stage would hold a shutdown's seal
        // (router review of #28503). The commit is sealed.
        LocalStore::stage_compaction(self, id, mode)
    }

    fn commit_compaction(&self, id: &str, staged: Staged) -> Result<bool> {
        let _open = self.writable()?;
        LocalStore::commit_compaction(self, id, staged)
    }

    fn stage_cold(&self, id: &str) -> Result<Option<StagedCold>> {
        LocalStore::stage_cold(self, id)
    }

    fn commit_cold(&self, id: &str, staged: StagedCold) -> Result<bool> {
        let _open = self.writable()?;
        LocalStore::commit_cold(self, id, staged)
    }

    fn rehydrate(&self, id: &str) -> Result<bool> {
        LocalStore::rehydrate(self, id)
    }

    fn is_cold(&self, id: &str) -> bool {
        LocalStore::is_cold(self, id)
    }

    fn offload_cold(&self, id: &str) -> Result<Option<u64>> {
        let _open = self.writable()?;
        LocalStore::offload_cold(self, id)
    }

    fn register_cloud_root(&self) -> Result<Option<usize>> {
        LocalStore::register_cloud_root(self)
    }

    fn cloud_configured(&self) -> bool {
        LocalStore::cloud_configured(self)
    }

    fn offloaded(&self, id: &str) -> bool {
        LocalStore::offloaded(self, id)
    }

    fn on_rehydrate(&self, hook: RehydrateHook) {
        let _ = self.rehydrate_hook.set(hook);
    }

    fn stage_cold_segments(
        &self,
        id: &str,
        max: usize,
        level: i32,
    ) -> Result<Option<StagedColdSegments>> {
        LocalStore::stage_cold_segments(self, id, max, level)
    }

    fn prepare_cold_segments(&self, _id: &str, _staged: &StagedColdSegments) -> Result<bool> {
        Ok(true)
    }

    fn commit_cold_segments(&self, id: &str, staged: StagedColdSegments) -> Result<ColdMoved> {
        LocalStore::commit_cold_segments(self, id, staged)
    }

    fn settle_cold_segments(&self, id: &str) -> Result<()> {
        LocalStore::settle_cold_segments(self, id)
    }

    fn warm_cold_segments(&self, id: &str) -> Result<ColdWarmed> {
        LocalStore::warm_cold_segments(self, id)
    }

    fn on_segment_sealed(&self, hook: SealHook) {
        let _ = self.seal_hook.set(hook);
    }

    fn on_log_grown(&self, hook: SealHook) {
        let _ = self.grow_hook.set(hook);
    }

    fn seal(&self) {
        *self.sealed.write().unwrap_or_else(std::sync::PoisonError::into_inner) = true;
    }

    /// `<id>/parked.json`: renamed whole, file and folder synced first. Never makes the
    /// chat folder: a purged chat keeps none.
    fn keep_parked(&self, id: &str, kept: Option<&[u8]>) -> Result<()> {
        let _open = self.writable()?;
        let path = self.dir(id).join(PARKED);
        match kept {
            Some(bytes) => compact::write_durably(&path, bytes),
            None => match crate::home_fs::remove_file(&path) {
                Ok(()) => sync_directory(&self.dir(id)),
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
                Err(e) => Err(e).with_context(|| format!("remove {}", path.display())),
            },
        }
    }

    fn kept_parked(&self, id: &str) -> Result<Option<Vec<u8>>> {
        #[cfg(test)]
        if fails_kept_read(id) {
            anyhow::bail!("a test failed this read of {id}'s kept records");
        }
        let path = self.dir(id).join(PARKED);
        match crate::config::private_state_file(&path) {
            Ok(file) => {
                let mut bytes = Vec::new();
                BufReader::new(file).read_to_end(&mut bytes)?;
                Ok(Some(bytes))
            }
            Err(_) if crate::home_fs::symlink_metadata(&path).is_err() => Ok(None),
            Err(e) => Err(e),
        }
    }

    /// `<id>/held/<slot>.json`: renamed whole, unsynced (a kill keeps it). Never makes the
    /// chat folder: a deleted chat gets no file again.
    fn keep_held(&self, id: &str, slot: &str, held: Option<&[u8]>) -> Result<()> {
        anyhow::ensure!(deferred::is_slot(slot), "{slot:?} names no held slot");
        let _open = self.writable()?;
        let dir = self.dir(id).join(HELD);
        let path = dir.join(format!("{slot}.json"));
        match held {
            Some(bytes) => {
                // Only `held/`, never its parent: fails if a delete removed the chat folder. Held home,
                // not path (#41721 review F1).
                if crate::home_fs::symlink_metadata(&dir).is_err() {
                    match crate::home_fs::create_dir(&dir, 0o700) {
                        Ok(()) => {}
                        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
                        Err(e) => {
                            return Err(e).with_context(|| format!("create {}", dir.display()));
                        }
                    }
                }
                crate::config::write_atomic_unsynced(&path, bytes)
            }
            None => match crate::home_fs::remove_file(&path) {
                Ok(()) => Ok(()),
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
                Err(e) => Err(e).with_context(|| format!("remove {}", path.display())),
            },
        }
    }

    /// Every `<id>/held/<slot>.json`; none without the folder. `<slot>.tmp-<pid>` is no slot.
    fn kept_held(&self, id: &str) -> Result<Vec<(String, Vec<u8>)>> {
        let dir = self.dir(id).join(HELD);
        let entries = match crate::home_fs::read_dir(&dir) {
            Ok(entries) => entries,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
            Err(e) => return Err(e).with_context(|| format!("list {}", dir.display())),
        };
        let mut out = Vec::new();
        for entry in entries {
            let name = entry.name.to_str().and_then(|n| n.strip_suffix(".json"));
            let Some(slot) = name.filter(|s| entry.is_file && deferred::is_slot(s)) else {
                continue;
            };
            let mut bytes = Vec::new();
            crate::home_fs::private_state_file(dir.join(&entry.name))?.read_to_end(&mut bytes)?;
            out.push((slot.to_owned(), bytes));
        }
        Ok(out)
    }

    fn delete(&self, id: &str) -> Result<()> {
        let _open = self.writable()?;
        if let Some(w) = self.writers.lock_or_recover().open.remove(id) {
            w.retire();
        }
        self.kind_heads.forget(id);
        self.kind_index_checks.forget(id);
        self.segment_starts.forget(id);
        self.segment_table.forget(id);
        let dir = self.dir(id);
        // macOS returns ENOTEMPTY when a file lands mid-removal; retry briefly.
        let mut last = None;
        for _ in 0..5 {
            if !crate::home_fs::try_exists_nofollow(&dir)? {
                return Ok(());
            }
            match crate::home_fs::remove_dir_all(&dir) {
                Ok(()) => return Ok(()),
                Err(e) => {
                    last = Some(e);
                    std::thread::sleep(std::time::Duration::from_millis(40));
                }
            }
        }
        match last {
            Some(e) => Err(e.into()),
            None => Ok(()),
        }
    }

    fn session_dir(&self, id: &str) -> Option<PathBuf> {
        Some(self.dir(id))
    }

    fn handoff_dir(&self) -> Option<PathBuf> {
        self.root.parent().map(|home| home.join("handoffs"))
    }

    fn peer_cache_dir(&self) -> Option<PathBuf> {
        self.root.parent().map(|home| home.join("peers"))
    }

    fn briefs_path(&self) -> Option<PathBuf> {
        self.root.parent().map(|home| home.join("briefs.json"))
    }

    fn audit_dir(&self) -> Option<PathBuf> {
        self.root.parent().map(|home| home.join("audit"))
    }

    fn usage_tracker_dir(&self) -> Option<PathBuf> {
        self.root.parent().map(|home| home.join("usage-trackers"))
    }
}

/// Sync a directory entry after a file or subdirectory was created or replaced.
#[cfg(unix)]
fn sync_directory(path: &Path) -> Result<()> {
    #[cfg(test)]
    if log_sync::fail_dir_sync(path) {
        return Err(SyncFailed(std::io::Error::other("a failed folder sync (a test)")).into());
    }
    // The held home's folder at `path` (`home_fs`), the one a rename changed.
    let dir = crate::home_fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
        .open(path)?;
    log_sync::sync_full(&dir).map_err(SyncFailed)?;
    #[cfg(test)]
    sync_model::folder_synced(path);
    Ok(())
}

#[cfg(not(unix))]
fn sync_directory(_path: &Path) -> Result<()> {
    Ok(())
}

/// Opens a segment for append, owner-only, fixing an older build's wider permissions.
#[cfg(unix)]
pub(crate) fn open_private_append(path: &Path) -> Result<File> {
    use std::os::unix::fs::PermissionsExt;
    crate::config::refuse_lost_home(path)?;

    // Via the held folder (`home_fs`): a home swapped after the check never gets it.
    let file = crate::home_fs::OpenOptions::new()
        .create(true)
        .append(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path)?;
    if file.metadata()?.permissions().mode() & 0o077 != 0 {
        file.set_permissions(std::fs::Permissions::from_mode(0o600))?;
    }
    Ok(file)
}

#[cfg(windows)]
pub(crate) fn open_private_append(path: &Path) -> Result<File> {
    crate::config::refuse_lost_home(path)?;
    Ok(crate::owner_only::open_append(path)?)
}

#[cfg(all(test, unix))]
mod permission_tests;

#[cfg(test)]
mod torn_tail_tests;

#[cfg(all(test, unix))]
mod list_entry_tests;

#[cfg(all(test, unix))]
mod line_rev_tests;

#[cfg(test)]
mod agent_session_history_tests;

fn is_zero(v: &u64) -> bool {
    *v == 0
}

#[cfg(test)]
mod head_tests;
#[cfg(test)]
mod no_rolling_summary_tests;

#[cfg(all(test, unix))]
mod journal_meta_tests;
#[cfg(all(test, unix))]
mod journal_pause_tests;
#[cfg(all(test, unix))]
mod journal_store_tests;
#[cfg(all(test, unix))]
mod journal_sync_tests;
#[cfg(all(test, unix))]
mod journal_write_back_tests;

#[cfg(test)]
mod torn_append_tests;

#[cfg(test)]
mod held_home_reads_tests;

impl LocalStore {
    /// `Store::scan`, and with `strict` `Store::scan_strict`.
    fn scan_lines(
        &self,
        id: &str,
        after: u64,
        strict: bool,
        may_match: Option<&dyn Fn(&[u8]) -> bool>,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.log_lines(id, after, strict, &mut |line, path| {
            if may_match.is_some_and(|may_match| !may_match(line)) {
                return Ok(true);
            }
            let rec = match parse_record(line) {
                Ok(rec) => rec,
                Err(e) if strict => {
                    anyhow::bail!("{}: a record could not be read: {e}", path.display())
                }
                Err(_) => return Ok(true),
            };
            Ok(rec.seq <= after || visit(rec))
        })
    }

    /// Raw log lines past `after` (no newline, blanks, or `seq` <= `after`), in order, with
    /// their segment, until `visit` stops.
    fn log_lines(
        &self,
        id: &str,
        after: u64,
        strict: bool,
        visit: &mut dyn FnMut(&[u8], &Path) -> Result<bool>,
    ) -> Result<()> {
        // Strict: fail if segments can't be listed (`segments` lists none then).
        if strict {
            self.rehydrate(id)?;
            std::fs::read_dir(self.dir(id).join("events"))?;
        }
        let segments = self.segments(id)?;
        let mut line = Vec::new();
        let mut pass = crate::perf_watch::LogPass::start(id, after == 0);
        // Start at the segment holding `after + 1` (`store/segment_starts.rs`).
        let start = self.segment_starts.start(id, &segments, after)?;
        for (n, (_, path)) in segments.get(start..).unwrap_or_default().iter().enumerate() {
            let mut file = cold_segments::open_segment(path)?;
            // Seek near `after + 1` by search (`log_line::start_of_seq`), not the segment start: a
            // settled attach's tail read cost the whole live segment. Cold segments read from start.
            if n == 0 && after > 0 && file.local().is_some() {
                let from = start_of_seq(&mut file, after.saturating_add(1))?;
                std::io::Seek::seek(&mut file, std::io::SeekFrom::Start(from))?;
            }
            let mut reader = BufReader::with_capacity(256 * 1024, file);
            loop {
                line.clear();
                if reader.read_until(b'\n', &mut line)? == 0 {
                    break;
                }
                crate::perf_watch::LogPass::line(&mut pass, line.len());
                #[cfg(test)]
                FORWARD_READ_BYTES.with(|n| n.set(n.get() + line.len() as u64));
                if line.iter().all(u8::is_ascii_whitespace) {
                    continue;
                }
                if record_seq(&line).is_some_and(|seq| seq <= after) {
                    continue;
                }
                let text = line.strip_suffix(b"\n").unwrap_or(&line);
                if !visit(text, path)? {
                    return Ok(());
                }
            }
        }
        Ok(())
    }
}

#[cfg(test)]
thread_local! {
    /// Tests only: bytes this thread's `scan_lines` read.
    pub(crate) static FORWARD_READ_BYTES: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
}

#[cfg(all(test, unix))]
#[path = "store/startup_tests.rs"]
mod startup_tests;

/// Tests only: chats whose next `compact.rs` `commit_compaction` fails after segments land,
/// before the completion record (review of #37284 at fd33a65b, F2).
#[cfg(test)]
static FAIL_BEFORE_MARKER: std::sync::Mutex<Vec<String>> = std::sync::Mutex::new(Vec::new());

/// Tests only: arms [`FAIL_BEFORE_MARKER`] for chat `id`, once.
#[cfg(test)]
pub(crate) fn fail_before_marker_once(id: &str) {
    FAIL_BEFORE_MARKER.lock().unwrap_or_else(|e| e.into_inner()).push(id.to_owned());
}

/// Tests only: runs in `compact.rs` `commit_compaction` between replacing the first and
/// second segment, simulating a crash (review of #37284 at b7496c3f, F2).
#[cfg(test)]
type Crash = Box<dyn FnOnce() + Send>;

// test-hook-allow: armed per chat id, and only that chat's run takes it
#[cfg(test)]
static BETWEEN_SEGMENTS: std::sync::Mutex<Vec<(String, Crash)>> = std::sync::Mutex::new(Vec::new());

/// Tests only: arms [`BETWEEN_SEGMENTS`] once for `id`. Process-wide hook, parallel tests:
/// use a unique `id`.
#[cfg(test)]
pub(crate) fn between_segments_once(id: &str, crash: Crash) {
    BETWEEN_SEGMENTS.lock().unwrap_or_else(|e| e.into_inner()).push((id.to_owned(), crash));
}

/// Runs [`between_segments_once`]'s crash for `id`.
#[cfg(test)]
fn between_segments(id: &str) {
    let crash = {
        let mut armed = BETWEEN_SEGMENTS.lock().unwrap_or_else(|e| e.into_inner());
        let at = armed.iter().position(|(at, _)| at == id);
        at.map(|at| armed.swap_remove(at).1)
    };
    if let Some(crash) = crash {
        crash();
    }
}

/// Tests only: chats whose `Store::kept_parked` reads fail until [`kept_reads_again`]
/// (review of #37284 at 23e76b07, F2). Per chat for parallel tests.
#[cfg(test)]
static FAIL_KEPT_READ: std::sync::Mutex<Vec<String>> = std::sync::Mutex::new(Vec::new());

/// Tests only: fails `id`'s kept reads ([`FAIL_KEPT_READ`]).
#[cfg(test)]
pub(crate) fn fail_kept_reads(id: &str) {
    FAIL_KEPT_READ.lock().unwrap_or_else(|e| e.into_inner()).push(id.to_owned());
}

/// Tests only: chat `id`'s kept records read again.
#[cfg(test)]
pub(crate) fn kept_reads_again(id: &str) {
    FAIL_KEPT_READ.lock().unwrap_or_else(|e| e.into_inner()).retain(|a| a != id);
}

#[cfg(test)]
fn fails_kept_read(id: &str) -> bool {
    FAIL_KEPT_READ.lock().unwrap_or_else(|e| e.into_inner()).iter().any(|a| a == id)
}

#[cfg(test)]
fn fails_before_marker(id: &str) -> bool {
    let mut armed = FAIL_BEFORE_MARKER.lock().unwrap_or_else(|e| e.into_inner());
    let at = armed.iter().position(|a| a == id);
    at.map(|at| armed.swap_remove(at)).is_some()
}
