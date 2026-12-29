use super::*;

impl StoreOps for JournalStore {
    fn unlisted(&self) -> Vec<String> {
        StoreOps::unlisted(&self.inner.local)
    }
    fn digest(&self, meta: &SessionMeta) -> Option<MetaDigest> {
        self.inner.meta_digest(meta).ok()
    }
    fn read_blob(&self, id: &str, blake3_hex: &str) -> Result<String> {
        self.inner.fenced(id, || StoreOps::read_blob(&self.inner.local, id, blake3_hex))
    }
    fn hydrate_record(&self, id: &str, record: &mut EventRecord) -> Result<usize> {
        self.inner.fenced(id, || StoreOps::hydrate_record(&self.inner.local, id, record))
    }
    fn bump_log_stamp(&self, id: &str, by: u64) -> Result<()> {
        StoreOps::bump_log_stamp(&self.inner.local, id, by)
    }
    fn adoption_checkpoint(&self, id: &str) -> Option<Vec<u8>> {
        StoreOps::adoption_checkpoint(&self.inner.local, id)
    }
    fn save_adoption_checkpoint(&self, id: &str, bytes: Vec<u8>) -> Result<()> {
        StoreOps::save_adoption_checkpoint(&self.inner.local, id, bytes)
    }
    fn stop_reason(&self) -> Option<tokio::sync::watch::Receiver<Option<String>>> {
        Some(self.inner.stop.subscribe())
    }
    fn appended_lsn(&self) -> Option<u64> {
        Some(self.inner.journal.last_lsn())
    }
    fn durability(&self) -> Option<Durability> {
        let inner = Arc::downgrade(&self.inner);
        let asker = Arc::downgrade(&self.inner);
        let full = Arc::downgrade(&self.inner);
        Some(Durability {
            acked: Arc::clone(&self.inner.acked),
            durable: self.inner.durable.clone(),
            kept: Arc::clone(&self.inner.kept),
            written: self.inner.written.clone(),
            ask: Arc::new(move |lsn| {
                if let Some(inner) = asker.upgrade() {
                    inner.journal.ask_durable(lsn);
                }
            }),
            stalled: Arc::new(move |waited: Duration| {
                let Some(inner) = inner.upgrade() else { return false };
                let stats = inner.journal.stats();
                // A full disk: no restart (it would find the disk as full); the reply waits
                // for the writer's retry, which the freed reserve lets write ([`space`]), at
                // most [`FULL_WAIT`] (`full` below answers it then).
                if stats.out_of_space || inner.space.is_full() {
                    return false;
                }
                match stats.failing {
                    Some(failing) => {
                        inner.ask_to_stop(format!(
                            "a reply waited {waited:.0?} for the event journal, whose writer is failing ({failing})"
                        ));
                        true
                    }
                    None => {
                        tracing::warn!(
                            waited = ?waited,
                            durable_lsn = stats.durable_lsn,
                            "a reply waits for the event journal on a slow disk; it keeps waiting (no restart)"
                        );
                        false
                    }
                }
            }),
            full: Arc::new(move || {
                let inner = full.upgrade()?;
                inner.space.refuse().err().map(|refusal| refusal.to_string())
            }),
        })
    }
    fn close_log(&self, id: &str) {
        StoreOps::close_log(&self.inner.local, id);
    }
    fn compacted_seq(&self, id: &str) -> Option<u64> {
        StoreOps::compacted_seq(&self.inner.local, id)
    }
    fn log_written_at(&self, id: &str) -> Option<u64> {
        StoreOps::log_written_at(&self.inner.local, id)
    }
    fn stage_compaction(&self, id: &str, mode: CompactMode) -> Result<Option<Staged>> {
        StoreOps::stage_compaction(&self.inner.local, id, mode)
    }
    /// Beside the log, not in the journal: what it keeps takes no seq (`hub/restore_writer.rs`).
    /// Not while a delete or a checkpoint works on the chat's folder.
    fn keep_parked(&self, id: &str, kept: Option<&[u8]>) -> Result<()> {
        let _folder = self.inner.folders.lock_or_recover();
        StoreOps::keep_parked(&self.inner.local, id, kept)
    }
    fn kept_parked(&self, id: &str) -> Result<Option<Vec<u8>>> {
        StoreOps::kept_parked(&self.inner.local, id)
    }
    /// No journal record of the chat may be past the checkpoint: a replay must never write the
    /// lines a retention rewrite cut back into its log. A chat whose newest log record is at or
    /// below it (`Order::log_lsn`; retention takes chats untouched for days) needs no checkpoint;
    /// any other runs one first, and a frozen or failed checkpoint stops the rewrite. The caller
    /// holds the chat's append lock (no record of it lands meanwhile), so a checkpoint in flight
    /// (the one after a restart's replay takes seconds with many chats) never holds that lock for
    /// an old chat. The commit (its record before and after the renames, the renames, the
    /// folder's sync after them) runs in `counted_sync`, so a failed sync in it freezes the store,
    /// as a failed log sync does (#35905): a later sync of the folder may report success for the
    /// renames a failed one dropped, so no checkpoint may go past it. The rewritten copies are
    /// synced earlier, in `stage_compaction`, before any rename: a failure there only fails the
    /// pass and changes no log.
    fn commit_compaction(&self, id: &str, staged: Staged) -> Result<bool> {
        let inner = &self.inner;
        let covered = {
            let order = inner.order.lock_or_recover();
            !order.frozen
                && order.log_lsn.get(id).is_none_or(|newest| *newest <= order.checkpointed)
        };
        if !covered {
            inner.checkpoint()?;
        }
        inner.counted_sync("a rewritten event log failed to sync", || {
            StoreOps::commit_compaction(&inner.local, id, staged)
        })
    }
    fn stage_cold(&self, id: &str) -> Result<Option<StagedCold>> {
        self.inner.fenced(id, || StoreOps::stage_cold(&self.inner.local, id))
    }
    /// As `commit_compaction`: no journal record of the chat may be past the checkpoint, or a
    /// replay would write its lines into an `events/` beside the archive. The caller holds the
    /// chat's append lock. The renames and folder syncs run in `counted_sync`.
    fn commit_cold(&self, id: &str, staged: StagedCold) -> Result<bool> {
        let inner = &self.inner;
        let covered = {
            let order = inner.order.lock_or_recover();
            !order.frozen
                && order.log_lsn.get(id).is_none_or(|newest| *newest <= order.checkpointed)
        };
        if !covered {
            inner.checkpoint()?;
        }
        inner.counted_sync("a cold-archived event log failed to sync", || {
            StoreOps::commit_cold(&inner.local, id, staged)
        })
    }
    fn rehydrate(&self, id: &str) -> Result<bool> {
        self.inner.fenced(id, || StoreOps::rehydrate(&self.inner.local, id))
    }
    fn is_cold(&self, id: &str) -> bool {
        StoreOps::is_cold(&self.inner.local, id)
    }
    fn offload_cold(&self, id: &str) -> Result<Option<u64>> {
        self.inner.fenced(id, || StoreOps::offload_cold(&self.inner.local, id))
    }
    fn register_cloud_root(&self) -> Result<Option<usize>> {
        StoreOps::register_cloud_root(&self.inner.local)
    }
    fn cloud_configured(&self) -> bool {
        StoreOps::cloud_configured(&self.inner.local)
    }
    fn offloaded(&self, id: &str) -> bool {
        StoreOps::offloaded(&self.inner.local, id)
    }
    fn on_rehydrate(&self, hook: RehydrateHook) {
        StoreOps::on_rehydrate(&self.inner.local, hook)
    }
    /// The chat's newest journal record, read after the segments were listed, goes with the
    /// archives: every line of a segment sealed before the listing was journaled at or before
    /// it. A segment goes cold only once the checkpoint covers it (`prepare_cold_segments`), so
    /// a replay (`journal_store/repair.rs`, `hub/journal_restore.rs`) rewrites only the tail past
    /// it, never a cold segment.
    fn stage_cold_segments(
        &self,
        id: &str,
        max: usize,
        level: i32,
    ) -> Result<Option<StagedColdSegments>> {
        let staged = self
            .inner
            .fenced(id, || StoreOps::stage_cold_segments(&self.inner.local, id, max, level))?;
        let lsn = self.inner.order.lock_or_recover().log_lsn.get(id).copied();
        Ok(staged.map(|mut staged| {
            staged.lsn = lsn;
            staged
        }))
    }
    /// A checkpoint through the staged pass's newest record, with no lock of the chat held.
    /// False while frozen, or when the checkpoint stopped short of it.
    fn prepare_cold_segments(&self, _id: &str, staged: &StagedColdSegments) -> Result<bool> {
        let covered = |inner: &Inner| {
            let order = inner.order.lock_or_recover();
            !order.frozen && staged.lsn.is_none_or(|lsn| lsn <= order.checkpointed)
        };
        if covered(&self.inner) {
            return Ok(true);
        }
        self.inner.checkpoint()?;
        Ok(covered(&self.inner))
    }
    /// Only once the checkpoint covers the pass (it runs one when the caller did not). The
    /// renames, the removals and the folder syncs run in `counted_sync`: a failed sync freezes
    /// the store, as a failed log sync does.
    fn commit_cold_segments(&self, id: &str, staged: StagedColdSegments) -> Result<ColdMoved> {
        if !self.prepare_cold_segments(id, &staged)? {
            return Ok(ColdMoved::default());
        }
        let inner = &self.inner;
        inner.counted_sync("a cold log segment failed to sync", || {
            StoreOps::commit_cold_segments(&inner.local, id, staged)
        })
    }
    fn settle_cold_segments(&self, id: &str) -> Result<()> {
        StoreOps::settle_cold_segments(&self.inner.local, id)
    }
    /// The renames, removals and folder syncs run in `counted_sync`, as a move's do. The bytes
    /// are the archive's, which the checkpoint already covered when it went cold.
    fn warm_cold_segments(&self, id: &str) -> Result<ColdWarmed> {
        let inner = &self.inner;
        inner.counted_sync("a warmed log segment failed to sync", || {
            StoreOps::warm_cold_segments(&inner.local, id)
        })
    }
    fn on_segment_sealed(&self, hook: SealHook) {
        StoreOps::on_segment_sealed(&self.inner.local, hook)
    }
    fn on_log_grown(&self, hook: SealHook) {
        StoreOps::on_log_grown(&self.inner.local, hook)
    }
    fn forget_evicted(&self, id: &str) {
        let keep_fp = {
            let mut order = self.inner.order.lock_or_recover();
            if let Some(pending) = order.metas.get_mut(id) {
                pending.evicted = true;
                !matches!(pending.parts, meta::PendingParts::Written(_))
            } else {
                order.images.remove(id);
                false
            }
        };
        if keep_fp {
            self.inner.local.parts.release_handles(id);
        } else {
            self.inner.local.parts.forget(id);
        }
        self.inner.local.forget_stamp(id);
        self.inner.local.forget_log_caches(id);
    }
    /// The log's own segment `000000` (`LocalStore::history_writer`): synced and renamed in whole
    /// at its commit, so it needs no record of its own. Its lines are all below the fork's first
    /// own `seq`, where a replay's repair of the fork's log starts (`journal_store/repair.rs`
    /// `read_from`). Without it every fork on this store, the only disk store since #37118,
    /// copied its history again (review of #37020, F2).
    fn writes_history(&self) -> bool {
        StoreOps::writes_history(&self.inner.local)
    }
    fn history_writer(&self, id: &str) -> Result<Option<Box<dyn HistoryWriter + '_>>> {
        StoreOps::history_writer(&self.inner.local, id)
    }
    fn handoff_dir(&self) -> Option<PathBuf> {
        StoreOps::handoff_dir(&self.inner.local)
    }
    fn briefs_path(&self) -> Option<PathBuf> {
        StoreOps::briefs_path(&self.inner.local)
    }
    fn usage_tracker_dir(&self) -> Option<PathBuf> {
        StoreOps::usage_tracker_dir(&self.inner.local)
    }
}
