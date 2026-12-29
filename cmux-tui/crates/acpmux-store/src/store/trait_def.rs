//! Core storage trait (`Store`), split from `store/mod.rs`.

use super::*;

pub trait Store: StoreOps {
    fn list(&self) -> Result<Vec<SessionMeta>>;
    fn load(&self, id: &str) -> Result<Option<SessionMeta>>;
    /// One startup entry, with the same visibility rules as `list`. Raw `load` may still
    /// return a purged chat's late metadata save for recovery/maintenance callers.
    fn load_startup(&self, id: &str) -> Result<Option<SessionMeta>> {
        self.load(id)
    }
    fn save(&self, meta: &SessionMeta) -> Result<()>;
    /// `save` of a kept change ([`ShowAfter::Written`]: a draft, a name): with the event journal, a
    /// line that shows it waits only for its record's write, not its sync. Without the journal
    /// there is no gate, and this is `save`.
    fn save_kept(&self, meta: &SessionMeta) -> Result<()> {
        self.save(meta)
    }
    /// `save` (`ShowAfter::Durable`) or `save_kept` (`Written`), and the digest of what it wrote
    /// when the store keeps one ([`StoreOps::digest`]): the metadata writer compares memory with it
    /// at shutdown instead of serializing and hashing every chat again after each save
    /// (`hub/meta_save.rs`). None: the caller makes its own.
    fn save_digest(&self, meta: &SessionMeta, keep: ShowAfter) -> Result<Option<MetaDigest>> {
        match keep {
            ShowAfter::Durable => self.save(meta)?,
            ShowAfter::Written => self.save_kept(meta)?,
        }
        Ok(None)
    }
    fn append(&self, id: &str, record: &EventRecord) -> Result<()>;
    /// Flush one session's event log and metadata to stable storage.
    ///
    /// The default is sufficient for memory stores and older implementations; local stores
    /// override it to sync the segment and its containing directories.
    fn flush_session(&self, _id: &str) -> Result<()> {
        self.flush()
    }
    /// v2's raw source (`hub/v1_source.rs`, `store/log_bytes.rs`): chat `id`'s lines from seq
    /// `from` that `filter` keeps, whole and as written, at most one chunk of them (or one line
    /// when a line is larger), into `out`, read under count `stamp` with `marks`. A store that
    /// holds parsed records writes each as its line.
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
            if !out.is_empty()
                && out.len().saturating_add(line.len()).saturating_add(1) > CHUNK_BYTES
            {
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
    /// Chat `id`'s count of changes to lines already written (`store/log_bytes.rs`): 0 for a
    /// store whose lines never change.
    fn log_stamp(&self, _id: &str) -> Result<u64> {
        Ok(0)
    }
    /// Chat `id`'s log durable through `seq`: v2's book is never ahead of its raw.
    fn sync_log_through(&self, id: &str, _seq: u64) -> Result<()> {
        self.flush_session(id)
    }
    /// Events with `seq > after`, at most `limit`.
    fn events(&self, id: &str, after: u64, limit: usize) -> Result<Vec<EventRecord>>;
    /// Lazy preview scan: visits records with `seq > after` without decompressing offloaded
    /// `$acpmuxBlob` payloads (keeps bounded inline head/tail previews and BLAKE3 references).
    fn scan_preview(
        &self,
        id: &str,
        after: u64,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.scan(id, after, visit)
    }
    /// Visit records with `seq > after` in order until `visit` returns false.
    fn scan(&self, id: &str, after: u64, visit: &mut dyn FnMut(EventRecord) -> bool) -> Result<()> {
        for rec in self.events(id, after, usize::MAX)? {
            if !visit(rec) {
                break;
            }
        }
        Ok(())
    }
    /// `scan` for a reader that wants only some records: a line `may_match` is false for holds
    /// none of them, and a file store passes it without parsing it (a store that holds parsed
    /// records may ignore it; `visit` still decides on the rest). A subagent pane's read of an
    /// old subagent passed a long chat's every later line through a parse, on each of its pages.
    fn scan_matching(
        &self,
        id: &str,
        after: u64,
        _may_match: &dyn Fn(&[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.scan(id, after, visit)
    }
    /// `scan` as lines: each record past `after` as its log line, without its newline, until
    /// `visit` returns false. A file store hands over the bytes it read, unparsed, so a reader
    /// that copies most lines as they are (a pack's lines, `hub/transfer_history.rs`
    /// `emit_lines`) parses only those it changes; a line may then be one `scan` would skip (a
    /// torn line, a `seq` at or before `after` it could not read without parsing), and the
    /// reader decides on it as `scan` does. A store that holds parsed records serializes each.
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
    /// `scan`, but a record that cannot be read (a torn or malformed line) is an error instead of
    /// being skipped: a reader that must see every record (the full-access bound's readback of a
    /// left host, #23322) learns that it did not. A memory store holds only whole records.
    fn scan_strict(
        &self,
        id: &str,
        after: u64,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.scan(id, after, visit)
    }
    /// [`Store::scan_back`] for a read whose `skip` passes only kinds in [`INDEXED_KINDS`] (a
    /// page of prompts, the queue, turn results): a file store reads a segment's copy of those
    /// kinds where the copy is good (`store/kind_index.rs`), and the segment itself back from its
    /// end where it is not, so the read never costs more than `scan_back`'s and stops where it
    /// does. Every other store reads as `scan_back`.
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
    /// Visit records with `after < seq < before` newest first until `visit`
    /// returns false: the reverse of `scan`, for pages taken from the end.
    /// `skip(dir, kind)` true says a record is surely not wanted: a file store
    /// passes such a line without parsing it (a store that holds parsed
    /// records may ignore it; `visit` still decides on the rest).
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
    /// How many records follow `after`, and the last one's `seq` (`after` when none): the
    /// catch-up of a log that ran ahead of its saved meta. A file store reads only the tail
    /// past `after`, never the whole log (daemon start, 2026-10-20).
    fn tail_after(&self, id: &str, after: u64) -> Result<(u64, u64)> {
        let mut count = 0u64;
        let mut last = after;
        self.scan(id, after, &mut |rec| {
            count = count.saturating_add(1);
            last = last.max(rec.seq);
            true
        })?;
        Ok((count, last))
    }
    /// [`Self::tail_after`] that stops when a caller's shutdown fence is raised. `None` means
    /// the scan was cancelled before it could publish a count.
    fn tail_after_cancelled(
        &self,
        id: &str,
        after: u64,
        cancelled: &mut dyn FnMut() -> bool,
    ) -> Result<Option<(u64, u64)>> {
        let mut count = 0u64;
        let mut last = after;
        let mut stopped = false;
        self.scan(id, after, &mut |rec| {
            if cancelled() {
                stopped = true;
                return false;
            }
            count = count.saturating_add(1);
            last = last.max(rec.seq);
            true
        })?;
        Ok((!stopped).then_some((count, last)))
    }
    /// Where the newest `n` records before seq `before` start ([`NewestWindow`]): a replay that
    /// may send only `n` records sends the newest ones (`session/load`), not the oldest. A file
    /// store reads the lines' seqs back from the end and parses none, so the answer costs `n`
    /// lines however long the log is.
    fn newest_window(&self, id: &str, before: u64, n: u64) -> Result<NewestWindow> {
        newest_window_by_scan(self, id, before, n)
    }
    /// `scan` from the start, visiting only records whose `kind` is in `kinds`. A file store
    /// parses no other line (the queue restore at daemon start reads its few kinds out of
    /// logs that are mostly agent output).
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
    /// `scan_kinds`, but strict as `scan_strict` is: a record that cannot be read is an error. A
    /// file store reads a segment's copy of its kinds (`store/kind_index.rs`) only when every line
    /// the copy covers read whole.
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
    /// `scan_kinds` of the records past `after` only: a log load that begins at a restore point
    /// (`hub/restore_point.rs`). A file store reads from the segment that holds `after + 1`.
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
    /// `scan_kinds`, visiting only the records whose head (`store/kind_heads.rs`) `keep` keeps,
    /// shown in order: a caller that wants one prompt's few records out of a chat's many says so,
    /// and a file store reads and parses no other once it knows the chat's heads. `keep` may
    /// keep more than the caller needs (an unread head, a list of prompts), never fewer, and may
    /// be shown a head more than once (a fork's join, a segment read again whole).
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
    /// The restore point `id`'s last log load saved (`hub/restore_point.rs`), as saved. None in a
    /// store that keeps none.
    fn restore_point(&self, _id: &str) -> Option<Vec<u8>> {
        None
    }
    /// Saves `bytes` as `id`'s restore point, whole or not at all. A store that keeps none
    /// drops it.
    fn save_restore_point(&self, _id: &str, _bytes: &[u8]) -> Result<()> {
        Ok(())
    }
    /// The inbox point `id`'s last inbox restore saved (`hub/inbox_point.rs`), as saved. None in
    /// a store that keeps none.
    fn inbox_point(&self, _id: &str) -> Option<Vec<u8>> {
        None
    }
    /// Saves `bytes` as `id`'s inbox point, whole or not at all. A store that keeps none drops it.
    fn save_inbox_point(&self, _id: &str, _bytes: &[u8]) -> Result<()> {
        Ok(())
    }
    /// Records used by the whole-store search, including an archive without thawing it.
    fn search_records(&self, id: &str, visit: &mut dyn FnMut(EventRecord)) -> Result<()> {
        self.scan_kinds(id, crate::session_search::KINDS, &mut |rec| {
            visit(rec);
            true
        })
    }

    /// `scan` from the start, passing each record's head ([`RecordHead`]) until `visit` returns
    /// false; the reader parses only the records it needs (`RecordHead::record`). A file store
    /// reads a head without parsing its line: adopting a host after a restart reads its whole
    /// log four times, and parsing every line held the daemon at a full core for minutes.
    fn scan_heads(&self, id: &str, visit: &mut dyn FnMut(&RecordHead<'_>) -> bool) -> Result<()> {
        self.scan(id, 0, &mut |rec| visit(&RecordHead::parsed(&rec)))
    }
    /// The log's messages (`session_search.rs`), oldest first. A file store reads each segment's
    /// text copy (`store/text_index.rs`) and only the bytes appended past it.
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
    /// Waits up to `timeout` until every record appended so far is durable; false when the time
    /// ran out. For tests and tools: a request never blocks on the disk. The Local and Memory
    /// stores do not sync an append, so they return true at once (their appends are as durable
    /// as they will be until `flush`).
    fn wait_durable(&self, timeout: std::time::Duration) -> Result<bool> {
        let _ = timeout;
        Ok(true)
    }
    /// The daemon's shutdown is done: from now on every write is refused. It lets go of
    /// `daemon.lock` before its process exits, so the next daemon may already read this store;
    /// what it reads is the old daemon's last word (`Hub::shutdown_all`). Waits for writes under
    /// way.
    fn seal(&self) {}
    /// Leaves out every record of chat `id` past `after`, in place (`CompactMode::Truncate`):
    /// false when the log changed meanwhile, or the store cannot. Its caller holds the chat's
    /// append lock. A journal restore's only (`hub/journal_restore.rs`).
    fn truncate_after(&self, id: &str, after: u64) -> Result<bool> {
        match self.stage_compaction(id, CompactMode::Truncate { after })? {
            Some(staged) => self.commit_compaction(id, staged),
            None => Ok(false),
        }
    }
    /// Keeps `held`, the body of a tool output snapshot or turn diff chat `id` holds back from
    /// its log (`store/deferred.rs`), as slot `slot` (lowercase hex, `Deferral::slot`) beside the
    /// log, in place of what the slot kept; None removes it, and a slot with nothing is Ok. The
    /// body is kept before its stub is logged, so the next start stores what a killed daemon held
    /// (`Hub::take_back_held`). Not synced: a kill keeps it, a power cut may not. Never makes a
    /// chat's folder that is gone. A store that keeps nothing across a restart keeps nothing here.
    fn keep_held(&self, _id: &str, _slot: &str, _held: Option<&[u8]>) -> Result<()> {
        Ok(())
    }
    /// What [`Store::keep_held`] keeps for chat `id`: each slot and its bytes, in no order.
    fn kept_held(&self, _id: &str) -> Result<Vec<(String, Vec<u8>)>> {
        Ok(Vec::new())
    }
    fn delete(&self, id: &str) -> Result<()>;
    fn session_dir(&self, _id: &str) -> Option<PathBuf> {
        None
    }
    /// The chat's folder path only, for a caller that needs the path or its parent and reads or
    /// moves none of the chat's own files: no lock, no wait, no write. `session_dir` is for code
    /// that reads or moves them (the journal store writes the chat's metadata first).
    fn session_path(&self, id: &str) -> Option<PathBuf> {
        self.session_dir(id)
    }
    /// Where each peer's last-known sessions are saved: `peers/` beside
    /// `sessions/`, or none (in memory) for the memory store.
    fn peer_cache_dir(&self) -> Option<PathBuf> {
        None
    }
    /// Where the approvals audit trail is kept (`hub/audit_log.rs`): `audit/` beside
    /// `sessions/`, or none (in memory) for the memory store.
    fn audit_dir(&self) -> Option<PathBuf> {
        None
    }
    /// v2's `RawSource::read_at`: at most `max` bytes of chat `id`'s line at seq `seq`, from
    /// `offset` in it, into `out`, read under count `stamp` with `marks`; and whether the line
    /// ends there. A store whose lines are files reads that part alone; this default reads the
    /// line whole through `read_log`.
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
        out.truncate(end.saturating_sub(start));
        Ok(LogPart { ends: end == line, read: chunk.read })
    }
    /// Lazy preview read of up to `limit` records with `seq > after` (no blob decompression).
    fn events_preview(&self, id: &str, after: u64, limit: usize) -> Result<Vec<EventRecord>> {
        let mut out = Vec::new();
        self.scan_preview(id, after, &mut |rec| {
            out.push(rec);
            out.len() < limit
        })?;
        Ok(out)
    }
    /// [`Store::scan_back_indexed`] for a read a strict scan follows (a log load's first read
    /// back, `Hub::catch_up_locked`): a file store makes a segment's copy by reading every line,
    /// so the strict scans take it instead of reading the segment again (`ReadBackMode::Checked`).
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
    /// [`Store::scan_back_checked`] when `checked`, else [`Store::scan_back_indexed`].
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
    /// Up to `max_turns` newest turn-opening prompts with `seq < before`, oldest first (`store/turn_index.rs`).
    fn turn_offsets_before(
        &self,
        id: &str,
        before: u64,
        max_turns: usize,
    ) -> Result<Vec<TurnOffset>> {
        turn_index::default_turn_offsets_before(self, id, before, max_turns)
    }
    /// [`Self::turn_offsets_before`] from turn indexes already built only: `None` when a segment
    /// it would walk has more than a few KB of log no index covers yet (the newest segment after
    /// a restart, whose `.tidx` only a full segment or a read writes). The caller then reads back
    /// some other way instead of indexing the segment whole (`Hub::turn_opener_before`).
    fn warm_turn_offsets_before(
        &self,
        _id: &str,
        _before: u64,
        _max_turns: usize,
    ) -> Result<Option<Vec<TurnOffset>>> {
        Ok(None)
    }
    /// Newest turn-opening prompt with `turn.seq <= seq` (`store/turn_index.rs`).
    fn turn_offset_at_or_before(&self, id: &str, seq: u64) -> Result<Option<TurnOffset>> {
        Ok(self.turn_offsets_before(id, seq.saturating_add(1), 1)?.pop())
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

    /// `scan_heads` of the records from `from` on, each with where its line is ([`LinePos`]) in
    /// a store that knows: an adoption that resumes from its checkpoint
    /// (`hub/hosts/checkpoint.rs`). `hint` is where the line of `from` was; a file store reads
    /// from there, when that line still holds `from`, and from the segment that holds `from`
    /// otherwise. Never more records than `scan_heads`, never fewer past `from`.
    fn scan_heads_from(
        &self,
        id: &str,
        from: u64,
        _hint: Option<LinePos>,
        visit: &mut dyn FnMut(&RecordHead<'_>, Option<LinePos>) -> bool,
    ) -> Result<()> {
        self.scan_heads(id, &mut |head| head.seq < from || visit(head, None))
    }

    /// Reads `after < seq < before` starting from a [`TurnOffset`] hint (`store/turn_index.rs`).
    #[allow(clippy::too_many_arguments)]
    fn scan_from_offset(
        &self,
        id: &str,
        _segment: u32,
        _offset: u64,
        after: u64,
        before: u64,
        may_match: Option<&dyn Fn(&[u8]) -> bool>,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        turn_index::default_scan_from_offset(self, id, after, before, may_match, visit)
    }
    /// The heads a fold of an adoption whose host has not started yet steps
    /// (`hub/hosts/journal.rs`): before `raw_from`, the records of
    /// [`kind_index::ADOPTION_KINDS`] and the tool calls that name a subagent, with no place,
    /// which a file store reads from its segments' kind copies; from `raw_from` on (and in the
    /// open segment), every head with its place, as `scan_heads_from`. A store with no copies
    /// shows every head, which such a fold passes as it is.
    fn scan_adoption_heads(
        &self,
        id: &str,
        raw_from: u64,
        visit: &mut dyn FnMut(&RecordHead<'_>, Option<LinePos>) -> bool,
    ) -> Result<()> {
        let _ = raw_from;
        self.scan_heads_from(id, 0, None, visit)
    }
}
