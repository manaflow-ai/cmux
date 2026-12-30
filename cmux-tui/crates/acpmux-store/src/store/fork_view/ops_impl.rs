use super::*;

impl StoreOps for ForkView {
    fn unlisted(&self) -> Vec<String> {
        self.inner.unlisted()
    }
    fn digest(&self, meta: &SessionMeta) -> Option<MetaDigest> {
        self.inner.digest(meta)
    }
    /// What a chat keeps while a journal restore holds it (`hub/restore_writer.rs`): the
    /// store's own, beside its log. The trait's default keeps nothing across a restart.
    fn keep_parked(&self, id: &str, kept: Option<&[u8]>) -> Result<()> {
        self.inner.keep_parked(id, kept)
    }
    fn kept_parked(&self, id: &str) -> Result<Option<Vec<u8>>> {
        self.inner.kept_parked(id)
    }
    fn bump_log_stamp(&self, id: &str, by: u64) -> Result<()> {
        self.inner.bump_log_stamp(id, by)
    }
    fn read_blob(&self, id: &str, blake3_hex: &str) -> Result<String> {
        self.read_blob_fork(id, blake3_hex)
    }
    fn hydrate_record(&self, id: &str, record: &mut EventRecord) -> Result<usize> {
        self.hydrate_record_fork(id, record)
    }
    /// A fork's view joins two logs: an adoption of it reads it whole (`hub/hosts/checkpoint.rs`).
    fn adoption_checkpoint(&self, id: &str) -> Option<Vec<u8>> {
        match self.read_access(id) {
            Ok((_held, None)) => self.inner.adoption_checkpoint(id),
            _ => None,
        }
    }
    fn save_adoption_checkpoint(&self, id: &str, bytes: Vec<u8>) -> Result<()> {
        let (_held, r) = self.read_access(id)?;
        match r {
            None => self.inner.save_adoption_checkpoint(id, bytes),
            Some(_) => Ok(()),
        }
    }
    fn durability(&self) -> Option<Durability> {
        self.inner.durability()
    }
    fn appended_lsn(&self) -> Option<u64> {
        self.inner.appended_lsn()
    }
    fn stop_reason(&self) -> Option<tokio::sync::watch::Receiver<Option<String>>> {
        self.inner.stop_reason()
    }
    fn close_log(&self, id: &str) {
        self.inner.close_log(id)
    }
    fn compacted_seq(&self, id: &str) -> Option<u64> {
        self.inner.compacted_seq(id)
    }
    fn log_written_at(&self, id: &str) -> Option<u64> {
        self.inner.log_written_at(id)
    }
    fn stage_compaction(&self, id: &str, mode: CompactMode) -> Result<Option<Staged>> {
        self.inner.stage_compaction(id, mode)
    }
    /// Retention trims a chat's records in place: the forks that show them get them first, as
    /// they were (review of #37020: a fork lost the long tool output a copy had kept).
    fn commit_compaction(&self, id: &str, staged: Staged) -> Result<bool> {
        self.warm_forks_of(id)?;
        let _dropping = self.exclusive();
        for fork in self.forks_of(id)? {
            self.materialize_locked(&fork)?;
        }
        self.inner.commit_compaction(id, staged)
    }
    fn stage_cold(&self, id: &str) -> Result<Option<StagedCold>> {
        self.inner.stage_cold(id)
    }
    /// A cold archive keeps every byte (`store/cold.rs`): a fork that shows the chat's records
    /// keeps its reference, and its read brings the chat's log back. Under `dropping`, as a
    /// compaction's commit is: a write of `id`'s own history (`materialize`, its chat's delete)
    /// rehydrates its log and then writes segment `000000` into `events/`, and a commit between
    /// the two moved `events/` into the archive, so the write made a new `events/` with the
    /// history alone and the fork's own turns stayed in an archive never read again (third review
    /// of #39141, F2). After a write, the commit finds the log changed and refuses.
    ///
    /// The archive is background work a later pass does again, so it never waits for `dropping`:
    /// held by anyone (a read, a write), the commit leaves the log as it is (false) and the
    /// staged archive is removed ([`Self::try_exclusive`]).
    fn commit_cold(&self, id: &str, staged: StagedCold) -> Result<bool> {
        let Some(_dropping) = self.try_exclusive() else { return Ok(false) };
        let _committing = ColdCommitting::enter(&self.cold_committing);
        if self.active_reads.load(std::sync::atomic::Ordering::SeqCst) > 0 {
            return Ok(false);
        }
        self.inner.commit_cold(id, staged)
    }
    fn rehydrate(&self, id: &str) -> Result<bool> {
        self.inner.rehydrate(id)
    }
    fn is_cold(&self, id: &str) -> bool {
        self.inner.is_cold(id)
    }
    /// No `dropping` needed: the offload's commit runs under the inner store's cold lock and
    /// skips a chat that has a segment again, so a fork's write of `id`'s history (which
    /// rehydrates it first) between the upload and the commit leaves the archive in place.
    fn offload_cold(&self, id: &str) -> Result<Option<u64>> {
        self.inner.offload_cold(id)
    }
    fn register_cloud_root(&self) -> Result<Option<usize>> {
        self.inner.register_cloud_root()
    }
    fn cloud_configured(&self) -> bool {
        self.inner.cloud_configured()
    }
    fn offloaded(&self, id: &str) -> bool {
        self.inner.offloaded(id)
    }
    fn on_rehydrate(&self, hook: RehydrateHook) {
        self.inner.on_rehydrate(hook)
    }
    /// A cold segment keeps every byte and reads back in place (`store/cold_segments.rs`): a fork
    /// that shows the chat's records keeps its reference and reads them through the archive.
    /// Segment `000000`, a fork's history, goes cold too (`agents.chats.coldSegmentsHistory`).
    fn stage_cold_segments(
        &self,
        id: &str,
        max: usize,
        level: i32,
    ) -> Result<Option<StagedColdSegments>> {
        self.inner.stage_cold_segments(id, max, level)
    }
    fn prepare_cold_segments(&self, id: &str, staged: &StagedColdSegments) -> Result<bool> {
        self.inner.prepare_cold_segments(id, staged)
    }
    fn commit_cold_segments(&self, id: &str, staged: StagedColdSegments) -> Result<ColdMoved> {
        self.inner.commit_cold_segments(id, staged)
    }
    fn settle_cold_segments(&self, id: &str) -> Result<()> {
        self.inner.settle_cold_segments(id)
    }
    fn warm_cold_segments(&self, id: &str) -> Result<ColdWarmed> {
        self.inner.warm_cold_segments(id)
    }
    fn on_segment_sealed(&self, hook: SealHook) {
        self.inner.on_segment_sealed(hook)
    }
    fn on_log_grown(&self, hook: SealHook) {
        self.inner.on_log_grown(hook)
    }
    /// Under `dropping`, as a reservation is: one that came first is written in here (or, still
    /// being made, fails this), and one after is refused until `end_release`.
    fn release_history(&self, id: &str) -> Result<()> {
        self.warm_forks_of(id)?;
        self.exclusive_awaiting_forks(|| {
            for fork in self.forks_of(id)? {
                self.materialize_locked(&fork)?;
            }
            // Under the same hold as the writes: no fork reserves between them and the fence.
            let mut refs = self.refs.write().unwrap_or_else(|e| e.into_inner());
            let entry = refs.fenced.entry(id.to_owned()).or_default();
            *entry = entry.saturating_add(1);
            Ok(())
        })
    }
    fn end_release(&self, id: &str) {
        let mut refs = self.refs.write().unwrap_or_else(|e| e.into_inner());
        if let Some(held) = refs.fenced.get_mut(id) {
            *held = held.saturating_sub(1);
            if *held == 0 {
                refs.fenced.remove(id);
            }
        }
    }
    /// A chat that forks reference goes only once each holds its history itself. Under
    /// `dropping`, as a reservation is: a fork being made is either known here or refused.
    fn forget_evicted(&self, id: &str) {
        self.inner.forget_evicted(id);
    }
    fn handoff_dir(&self) -> Option<PathBuf> {
        self.inner.handoff_dir()
    }
    fn briefs_path(&self) -> Option<PathBuf> {
        self.inner.briefs_path()
    }
    fn usage_tracker_dir(&self) -> Option<PathBuf> {
        self.inner.usage_tracker_dir()
    }
    fn writes_history(&self) -> bool {
        self.inner.writes_history()
    }
    /// Under `dropping`, as a delete or compaction of the chat is: one that came first is seen
    /// here (the chat is gone, or its records trimmed as a copy made now would read them), and
    /// one after writes the history into the fork first (review of #37020: the reference was
    /// known only once the fork's meta was saved, after a delete or compaction could pass it).
    fn reserve_reference(&self, fork: &str, reference: &HistoryRef) -> Result<()> {
        // Its folder is being replaced or removed: a fork now would read what comes after. A
        // move ends in moments, so the fork waits for it; after a delete the chat is gone.
        let _dropping = self.exclusive_unfenced(&reference.session)?;
        anyhow::ensure!(self.inner.load(&reference.session)?.is_some(), "the chat is gone");
        let mut refs = self.refs.write().unwrap_or_else(|e| e.into_inner());
        anyhow::ensure!(
            !refs.fenced.contains_key(&reference.session),
            "the chat is being moved or deleted, so it cannot be forked now"
        );
        refs.known.insert(fork.to_owned());
        refs.by_fork.insert(fork.to_owned(), reference.clone());
        Ok(())
    }
    fn forget_reference(&self, fork: &str) {
        self.refs.write().unwrap_or_else(|e| e.into_inner()).by_fork.remove(fork);
    }
    fn history_writer(&self, id: &str) -> Result<Option<Box<dyn HistoryWriter + '_>>> {
        self.inner.history_writer(id)
    }
}
