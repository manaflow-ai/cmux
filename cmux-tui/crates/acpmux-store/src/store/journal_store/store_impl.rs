use super::*;

impl Store for JournalStore {
    fn list(&self) -> Result<Vec<SessionMeta>> {
        self.inner.list_metas()
    }
    /// The overlay's image first ([`meta`]), then `session.json`: a checkpoint drops an image
    /// only after its file holds it.
    fn load(&self, id: &str) -> Result<Option<SessionMeta>> {
        match self.inner.pending_meta(id) {
            Some(meta) => Ok(Some(meta)),
            None => Store::load(&self.inner.local, id),
        }
    }
    fn load_startup(&self, id: &str) -> Result<Option<SessionMeta>> {
        match self.inner.pending_meta(id) {
            Some(meta) => Ok(Some(meta)),
            None => Store::load_startup(&self.inner.local, id),
        }
    }
    /// A `meta` record and the overlay; the checkpoint writes `session.json` ([`meta`]).
    fn save(&self, meta: &SessionMeta) -> Result<()> {
        self.inner.save_meta(meta, ShowAfter::Durable).map(drop)
    }
    /// A `Stream` `meta` record: written in the journal's next batch, synced after
    /// ([`super::durability`]).
    fn save_kept(&self, meta: &SessionMeta) -> Result<()> {
        self.inner.save_meta(meta, ShowAfter::Written).map(drop)
    }
    /// The digest of the image's fields, from the hashes the save makes for its patch anyway.
    fn save_digest(&self, meta: &SessionMeta, keep: ShowAfter) -> Result<Option<MetaDigest>> {
        self.inner.save_meta(meta, keep).map(Some)
    }
    /// The line to the log first, then its record ([module docs](self)). Under the chat's
    /// stripe lock, not a store-wide one: the journal's room is reserved first (so the record
    /// is taken once its line is written), and `order` is taken only for the bookkeeping after.
    fn append(&self, id: &str, record: &EventRecord) -> Result<()> {
        let kind = record_class(record);
        let class = if kind == RecordClass::Acked { Class::Ack } else { Class::Stream };
        let inner = &self.inner;
        let _chat = inner.chat(id).lock_or_recover();
        let _appending = inner.appending.read().unwrap_or_else(std::sync::PoisonError::into_inner);
        // A full disk: refused before anything is written ([`space`]).
        inner.space.refuse()?;
        let line = inner.local.encode_record_line(id, record)?;
        super::note_write_budget(record, line.len());
        let payload = encode_log(id, line.as_bytes());
        // The record's room in the journal's queue, held until its append: refused here, before
        // the log write, never after it unless the writer stops in between.
        let room = inner.journal.reserve(payload.len()).map_err(JournalStore::journal_error)?;
        // Refused once the store is sealed (the seal waits out this append: `Inner::quiet`).
        inner.local.append_line(id, line.as_bytes())?;
        #[cfg(any(test, feature = "test-support"))]
        pause_after_log_write();
        // Refused only if the writer stopped since the reservation: the line is in the log
        // without its record, as after a crash between the two.
        // A kept change's line is synced in the journal's idle time (`cmux_journal` crate docs).
        let lsn = if kind == RecordClass::Kept {
            room.append_kept(KIND_LOG, &payload)
        } else {
            room.append(KIND_LOG, class, &payload)
        }
        .map_err(JournalStore::journal_error)?;
        // Raised, never lowered: another chat's append may have taken a later LSN and noted it
        // first.
        match kind {
            RecordClass::Acked => {
                inner.acked.fetch_max(lsn, std::sync::atomic::Ordering::SeqCst);
            }
            RecordClass::Kept => {
                inner.kept.fetch_max(lsn, std::sync::atomic::Ordering::SeqCst);
            }
            RecordClass::Stream => {}
        }
        let mut order = inner.order.lock_or_recover();
        if !order.dirty.contains(id) {
            order.dirty.insert(id.to_owned());
        }
        order.applied = order.applied.max(lsn);
        // A chat's first line in this process allocates its entry; every later one reuses it.
        match order.log_lsn.get_mut(id) {
            Some(newest) => *newest = lsn,
            None => {
                order.log_lsn.insert(id.to_owned(), lsn);
            }
        }
        let durable = inner.journal.durable_lsn();
        match order.log_lsns.get_mut(id) {
            Some(held) => held.note(record.seq, lsn, durable),
            None => order.log_lsns.entry(id.to_owned()).or_default().note(record.seq, lsn, durable),
        }
        order.bytes = order.bytes.saturating_add(u64::try_from(payload.len()).unwrap_or(u64::MAX));
        let full = order.bytes > CHECKPOINT_BYTES && !order.frozen;
        drop(order);
        if full {
            inner.want_checkpoint();
        }
        inner.touched();
        Ok(())
    }
    /// The chat's log and metadata durable on disk: its overlay image written to `session.json`
    /// first ([`meta`]), then the log, its folders and the sessions folder synced. A failed file
    /// sync freezes the checkpoint, as one in a checkpoint or at a log's close does: a later sync
    /// may report success for the pages it dropped.
    fn flush_session(&self, id: &str) -> Result<()> {
        let inner = &self.inner;
        inner.settle_meta(id)?;
        inner.counted_sync("an event log failed to sync", || Store::flush_session(&inner.local, id))
    }
    // Every read of the logs ends with a fence on the appends' lock (`Inner::fenced`): a line
    // the read saw has its record appended, and its acknowledged LSN set, when the read returns,
    // so a reply built from the read raises its connection's gate past that record (review of
    // #35400, F1). A read that sends as it reads stops at the chat's `last_seq` instead
    // (`Hub::scan_events`).
    fn events(&self, id: &str, after: u64, limit: usize) -> Result<Vec<EventRecord>> {
        self.inner.fenced(id, || Store::events(&self.inner.local, id, after, limit))
    }
    fn scan_preview(
        &self,
        id: &str,
        after: u64,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.inner.fenced(id, || Store::scan_preview(&self.inner.local, id, after, visit))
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
        self.inner
            .fenced(id, || Store::read_log(&self.inner.local, id, from, filter, stamp, marks, out))
    }
    fn log_stamp(&self, id: &str) -> Result<u64> {
        Store::log_stamp(&self.inner.local, id)
    }
    /// A line is durable once its journal record is: a power loss's replay writes it into the
    /// log again. So a sync through a seq waits for the journal, never syncs the log itself.
    /// Waits for the record that holds `id`'s line `seq`, not for the lines appended after it
    /// ([`log_lsns`]).
    fn sync_log_through(&self, id: &str, seq: u64) -> Result<()> {
        let durable = self.inner.journal.durable_lsn();
        let lsn = {
            let mut order = self.inner.order.lock_or_recover();
            let Some(held) = order.log_lsns.get_mut(id) else { return Ok(()) };
            let lsn = held.through(seq, durable);
            if held.done(durable) {
                order.log_lsns.remove(id);
            }
            lsn
        };
        let Some(lsn) = lsn else { return Ok(()) };
        // In slices of [`FULL_WAIT`]: while the disk is full, a record the writer did not write
        // within one may never be, and the caller gets the store's `disk.full` refusal at once
        // instead of waiting out the 30 s (the gate's lines are answered the same way).
        let limit = Duration::from_secs(30);
        let started = Instant::now();
        loop {
            let left = limit.saturating_sub(started.elapsed());
            match self.inner.journal.wait_durable(lsn, left.min(FULL_WAIT)) {
                Ok(()) => return Ok(()),
                Err(cmux_journal::WaitError::Timeout) => {
                    self.inner.space.refuse()?;
                    if started.elapsed() >= limit {
                        anyhow::bail!("the event journal did not sync within 30 s");
                    }
                }
                Err(error) => return Err(anyhow::anyhow!("the event journal: {error}")),
            }
        }
    }
    fn scan(&self, id: &str, after: u64, visit: &mut dyn FnMut(EventRecord) -> bool) -> Result<()> {
        self.inner.fenced(id, || Store::scan(&self.inner.local, id, after, visit))
    }
    fn scan_matching(
        &self,
        id: &str,
        after: u64,
        may_match: &dyn Fn(&[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.inner
            .fenced(id, || Store::scan_matching(&self.inner.local, id, after, may_match, visit))
    }
    fn scan_raw(&self, id: &str, after: u64, visit: &mut dyn FnMut(&[u8]) -> bool) -> Result<()> {
        self.inner.fenced(id, || Store::scan_raw(&self.inner.local, id, after, visit))
    }
    fn scan_strict(
        &self,
        id: &str,
        after: u64,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.inner.fenced(id, || Store::scan_strict(&self.inner.local, id, after, visit))
    }
    fn scan_back(
        &self,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.inner
            .fenced(id, || Store::scan_back(&self.inner.local, id, after, before, skip, visit))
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
        self.inner.fenced(id, || {
            Store::scan_back_matching(&self.inner.local, id, after, before, skip, may_match, visit)
        })
    }
    fn scan_back_indexed(
        &self,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.inner.fenced(id, || {
            Store::scan_back_indexed(&self.inner.local, id, after, before, skip, visit)
        })
    }
    fn tail_after(&self, id: &str, after: u64) -> Result<(u64, u64)> {
        self.inner.fenced(id, || Store::tail_after(&self.inner.local, id, after))
    }
    fn tail_after_cancelled(
        &self,
        id: &str,
        after: u64,
        cancelled: &mut dyn FnMut() -> bool,
    ) -> Result<Option<(u64, u64)>> {
        self.inner
            .fenced(id, || Store::tail_after_cancelled(&self.inner.local, id, after, cancelled))
    }
    fn newest_window(&self, id: &str, before: u64, n: u64) -> Result<NewestWindow> {
        self.inner.fenced(id, || Store::newest_window(&self.inner.local, id, before, n))
    }
    fn restore_point(&self, id: &str) -> Option<Vec<u8>> {
        Store::restore_point(&self.inner.local, id)
    }
    fn save_restore_point(&self, id: &str, bytes: &[u8]) -> Result<()> {
        Store::save_restore_point(&self.inner.local, id, bytes)
    }
    fn inbox_point(&self, id: &str) -> Option<Vec<u8>> {
        Store::inbox_point(&self.inner.local, id)
    }
    fn save_inbox_point(&self, id: &str, bytes: &[u8]) -> Result<()> {
        Store::save_inbox_point(&self.inner.local, id, bytes)
    }
    fn scan_kinds(
        &self,
        id: &str,
        kinds: &[&str],
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.inner.fenced(id, || Store::scan_kinds(&self.inner.local, id, kinds, visit))
    }
    fn scan_kinds_strict(
        &self,
        id: &str,
        kinds: &[&str],
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.inner.fenced(id, || Store::scan_kinds_strict(&self.inner.local, id, kinds, visit))
    }
    // The local store reads these from its kind and text copies; the trait's defaults would
    // scan the log (`journal_store_forwards_every_local_store_override`).
    fn search_records(&self, id: &str, visit: &mut dyn FnMut(EventRecord)) -> Result<()> {
        self.inner.fenced(id, || self.inner.local.search_records(id, visit))
    }

    fn text_entries(
        &self,
        id: &str,
        visit: &mut dyn FnMut(crate::session_search::Entry),
    ) -> Result<()> {
        self.inner.fenced(id, || Store::text_entries(&self.inner.local, id, visit))
    }
    fn scan_kinds_after(
        &self,
        id: &str,
        after: u64,
        kinds: &[&str],
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.inner
            .fenced(id, || Store::scan_kinds_after(&self.inner.local, id, after, kinds, visit))
    }
    fn scan_kinds_after_strict(
        &self,
        id: &str,
        after: u64,
        kinds: &[&str],
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.inner.fenced(id, || {
            Store::scan_kinds_after_strict(&self.inner.local, id, after, kinds, visit)
        })
    }
    fn scan_kinds_keyed(
        &self,
        id: &str,
        kinds: &[&str],
        keep: &mut dyn FnMut(&super::KindHead<'_>) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.inner.fenced(id, || Store::scan_kinds_keyed(&self.inner.local, id, kinds, keep, visit))
    }
    fn scan_heads(&self, id: &str, visit: &mut dyn FnMut(&RecordHead<'_>) -> bool) -> Result<()> {
        self.inner.fenced(id, || Store::scan_heads(&self.inner.local, id, visit))
    }
    /// A checkpoint: every log written so far is synced and the journal before it retired.
    fn flush(&self) -> Result<()> {
        self.inner.checkpoint()
    }
    fn wait_durable(&self, timeout: Duration) -> Result<bool> {
        let lsn = self.inner.journal.last_lsn();
        if lsn == 0 {
            return Ok(true);
        }
        match self.inner.journal.wait_durable(lsn, timeout) {
            Ok(()) => Ok(true),
            Err(cmux_journal::WaitError::Timeout) => Ok(false),
            Err(error) => Err(anyhow::anyhow!("the event journal: {error}")),
        }
    }
    /// No write lands after this returns; then the shutdown's last checkpoint, while the journal is
    /// still open, and the store sealed (`Inner::last_checkpoint`): every later checkpoint, image
    /// write or retirement does nothing; then the journal closes, every record fully synced, and
    /// hands the home over: its writer ends and its lock goes. So the next daemon opens the store
    /// at once while this process still exits: its hub, which owns this store, lives until then
    /// (a restart in one process, as the tests run, too). The last checkpoint runs here and not
    /// after (delta review of #35866, D1): a log sync that fails in it, or in a sync under way that
    /// it waits for, freezes the store, and its `frozen` record must reach the journal. A sync that
    /// fails after the handover (a request's `flush_session`) still leaves its fallback marker:
    /// fail closed, a later open writes the logs again.
    fn seal(&self) {
        {
            // With no append under way (`quiet`) and no delete or meta save (`order`, which they
            // hold across their record): a write lands in the log and the journal, or in neither.
            let _quiet = self.inner.quiet();
            let _order = self.inner.order.lock_or_recover();
            Store::seal(&self.inner.local);
        }
        self.inner.sealing.store(true, std::sync::atomic::Ordering::SeqCst);
        self.inner.last_checkpoint();
        // Its threads end on their own (the drop joins them): the checkpointer and the folder
        // syncer have nothing left to do once the last checkpoint synced the logs and folders.
        self.inner.timer.lock_or_recover().stop = true;
        self.inner.wake.notify_all();
        self.inner.new_folders.stop();
        // The writer's end at the handover is the seal's, not a failure (`WriterEnded`).
        self.inner.ending.store(true, std::sync::atomic::Ordering::SeqCst);
        let order = self.inner.order.lock_or_recover();
        // The last checkpoint covered everything (nothing frozen, no work left): the journal is
        // handed over holding no record, so the next start reads none of it again (a clean
        // restart read the newest segment whole, up to 64 MiB: cmux-next-degenerate-lab's god
        // chat, 22.7 MB at store open for a 20.9 MB log).
        let compacted = if order.frozen || order.has_work() { 0 } else { order.checkpointed };
        if let Err(error) = self.inner.journal.seal_compacted(SEAL_WAIT, compacted) {
            tracing::error!("seal the event journal: {error}");
            // Fail closed: a frozen store's record may not be durable.
            let frozen = order.frozen;
            drop(order);
            if frozen {
                self.inner.keep_frozen_marker(
                    "the event journal did not close with its frozen record durable",
                );
            }
        }
    }
    /// Beside the log, not in the journal, as `keep_parked`: a held body takes no seq, and the
    /// journal is what the deferral keeps it out of (`store/deferred.rs`). Without the folders'
    /// lock, which a checkpoint holds across the sync of another chat's `session.json`: this is
    /// on a chat's append. It needs none: the hub writes no body once its chat is purged (under
    /// the chat's append lock, which the purge waits out before the delete), the local store
    /// never makes a chat's folder for one, and a sealed store refuses it.
    fn keep_held(&self, id: &str, slot: &str, held: Option<&[u8]>) -> Result<()> {
        Store::keep_held(&self.inner.local, id, slot, held)
    }
    fn kept_held(&self, id: &str) -> Result<Vec<(String, Vec<u8>)>> {
        Store::kept_held(&self.inner.local, id)
    }
    /// The `forget` record under the appends' lock, then the folder's removal off it, without a
    /// wait for the record: the replay never makes a folder that is gone again. Then the chat's
    /// repair file, if its repair failed at the open (after the folder: a crash between the two
    /// leaves the file of a folder that is gone, which no open applies; the other order could
    /// lose the lines of a chat whose delete a crash took back). The file is the store's to
    /// remove until that removal succeeds, so a delete that fails and is tried again still
    /// removes it (review of #35562, D3).
    fn delete(&self, id: &str) -> Result<()> {
        let inner = &self.inner;
        let repair = {
            // After the chat's append under way, and before its next one.
            let _chat = inner.chat(id).lock_or_recover();
            let mut order = inner.order.lock_or_recover();
            drop(inner.local.writable()?);
            inner.space.refuse()?;
            let lsn = inner
                .journal
                .append(KIND_FORGET, Class::Ack, id.as_bytes())
                .map_err(JournalStore::journal_error)?;
            inner.acked.fetch_max(lsn, std::sync::atomic::Ordering::SeqCst);
            order.applied = order.applied.max(lsn);
            order.metas.remove(id);
            order.images.remove(id);
            order.repairs.get(id).cloned()
        };
        inner.touched();
        {
            // Not while a checkpoint writes this chat's `session.json` (`journal_store/meta.rs`).
            let _folder = inner.folders.lock_or_recover();
            #[cfg(any(test, feature = "test-support"))]
            if FAIL_NEXT_FOLDER_REMOVAL.with(|fail| fail.replace(false)) {
                anyhow::bail!("a failed folder removal (a test)");
            }
            Store::delete(&inner.local, id)?;
        }
        // Its folder is gone: the segments the open wrote back need no sync. A handle the open
        // kept for one is closed here, off the appends' lock (a close can start disk work).
        let dir = inner.local.dir(id);
        let gone: Vec<repair::WrittenBack> = {
            let mut order = inner.order.lock_or_recover();
            let paths: Vec<PathBuf> =
                order.read_segments.keys().filter(|path| path.starts_with(&dir)).cloned().collect();
            paths.iter().filter_map(|path| order.read_segments.remove(path)).collect()
        };
        drop(gone);
        if let Some(path) = repair {
            inner.remove_repair(&path)?;
            inner.order.lock_or_recover().repairs.remove(id);
        }
        Ok(())
    }
    /// The chat's folder, for code that reads or moves its files directly: its overlay image is
    /// written to `session.json` first ([`meta`]).
    fn session_dir(&self, id: &str) -> Option<PathBuf> {
        if let Err(error) = self.inner.settle_meta(id) {
            tracing::warn!(session = %id, "write the chat's metadata before handing out its folder: {error:#}");
        }
        Store::session_dir(&self.inner.local, id)
    }
    /// The folder's path only: no lock, no wait, no write (review of #35483, P3 1).
    fn session_path(&self, id: &str) -> Option<PathBuf> {
        Store::session_dir(&self.inner.local, id)
    }
    fn peer_cache_dir(&self) -> Option<PathBuf> {
        Store::peer_cache_dir(&self.inner.local)
    }
    fn audit_dir(&self) -> Option<PathBuf> {
        Store::audit_dir(&self.inner.local)
    }
    fn events_preview(&self, id: &str, after: u64, limit: usize) -> Result<Vec<EventRecord>> {
        self.inner.fenced(id, || Store::events_preview(&self.inner.local, id, after, limit))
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
        self.inner.fenced(id, || {
            Store::read_log_part(&self.inner.local, id, seq, offset, max, stamp, marks, out)
        })
    }
    fn turn_offsets_before(
        &self,
        id: &str,
        before: u64,
        max_turns: usize,
    ) -> Result<Vec<TurnOffset>> {
        self.inner
            .fenced(id, || Store::turn_offsets_before(&self.inner.local, id, before, max_turns))
    }
    fn warm_turn_offsets_before(
        &self,
        id: &str,
        before: u64,
        max_turns: usize,
    ) -> Result<Option<Vec<TurnOffset>>> {
        self.inner.fenced(id, || {
            Store::warm_turn_offsets_before(&self.inner.local, id, before, max_turns)
        })
    }
    fn turn_offset_at_or_before(&self, id: &str, seq: u64) -> Result<Option<TurnOffset>> {
        self.inner.fenced(id, || Store::turn_offset_at_or_before(&self.inner.local, id, seq))
    }
    fn scan_back_checked(
        &self,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.inner.fenced(id, || {
            Store::scan_back_checked(&self.inner.local, id, after, before, skip, visit)
        })
    }
    fn scan_heads_from(
        &self,
        id: &str,
        from: u64,
        hint: Option<LinePos>,
        visit: &mut dyn FnMut(&RecordHead<'_>, Option<LinePos>) -> bool,
    ) -> Result<()> {
        self.inner.fenced(id, || Store::scan_heads_from(&self.inner.local, id, from, hint, visit))
    }

    fn scan_from_offset(
        &self,
        id: &str,
        segment: u32,
        offset: u64,
        after: u64,
        before: u64,
        may_match: Option<&dyn Fn(&[u8]) -> bool>,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        self.inner.fenced(id, || {
            Store::scan_from_offset(
                &self.inner.local,
                id,
                segment,
                offset,
                after,
                before,
                may_match,
                visit,
            )
        })
    }
    fn scan_adoption_heads(
        &self,
        id: &str,
        raw_from: u64,
        visit: &mut dyn FnMut(&RecordHead<'_>, Option<LinePos>) -> bool,
    ) -> Result<()> {
        self.inner.fenced(id, || Store::scan_adoption_heads(&self.inner.local, id, raw_from, visit))
    }
}
