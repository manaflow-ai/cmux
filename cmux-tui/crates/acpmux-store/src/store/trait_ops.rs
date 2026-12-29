//! Extended storage operations supertrait (`StoreOps`), split from `store/trait_def.rs`.

use super::*;

pub trait StoreOps: Send + Sync {
    /// The chats whose metadata the last `list` found and could not read, so left out. A caller
    /// that must know every chat (a delete that writes each fork's history in first) reads these
    /// again. None for a store that leaves none out.
    fn unlisted(&self) -> Vec<String> {
        Vec::new()
    }
    /// What `save_digest` returns for metadata equal to `meta`, from `meta` alone; None for a
    /// store that keeps no digest.
    fn digest(&self, _meta: &SessionMeta) -> Option<MetaDigest> {
        None
    }
    /// Adds `by` to chat `id`'s count: its lines read differently from now.
    fn bump_log_stamp(&self, _id: &str, _by: u64) -> Result<()> {
        Ok(())
    }
    /// Lossless on-demand read of a single offloaded blob by its 64-char hex BLAKE3 digest.
    fn read_blob(&self, id: &str, blake3_hex: &str) -> Result<String> {
        anyhow::bail!("blob {blake3_hex} not available in this store for session {id}")
    }
    /// Lossless on-demand hydration of all `$acpmuxBlob` references inside `record.msg`.
    /// Returns the number of blob references hydrated.
    fn hydrate_record(&self, _id: &str, _record: &mut EventRecord) -> Result<usize> {
        Ok(0)
    }
    /// The adoption checkpoint of `id` (`hub/hosts/checkpoint.rs`), as saved. None in a store
    /// that keeps none.
    fn adoption_checkpoint(&self, _id: &str) -> Option<Vec<u8>> {
        None
    }
    /// Saves `bytes` as `id`'s adoption checkpoint, whole or not at all. A store that keeps none
    /// drops it. Owned: a long chat's checkpoint is MBs, and a copy of it beside the one the
    /// caller serialized was the restart's peak (`restartPeakRss`, infinite-chats).
    fn save_adoption_checkpoint(&self, _id: &str, _bytes: Vec<u8>) -> Result<()> {
        Ok(())
    }
    /// How durable its appends are (`server/durable_gate.rs`). None: appends are not journaled,
    /// and no connection waits for them.
    fn durability(&self) -> Option<Durability> {
        None
    }
    /// The LSN of the last record appended so far, which [`Durability::durable`] passes once it
    /// and every record before it is durable (a new chat's folder synced too). None: appends are
    /// not journaled, and `flush_session` is the only way to make a chat's log durable.
    fn appended_lsn(&self) -> Option<u64> {
        None
    }
    /// Why the store asks the daemon to stop with a restart, as it changes: `Some(reason)` once
    /// the store cannot go on safely (the journal store's frozen checkpoint, whose logs only a
    /// restart's replay writes again). None: a store that never asks.
    fn stop_reason(&self) -> Option<tokio::sync::watch::Receiver<Option<String>>> {
        None
    }
    /// Close the session's log until it is next written (a closed session's).
    fn close_log(&self, _id: &str) {}
    /// Retention (`store/compact.rs`): the log's last `seq` when it was last compacted.
    fn compacted_seq(&self, _id: &str) -> Option<u64> {
        None
    }
    /// Retention: when the log was last written, in ms, from its newest segment. None: the store
    /// keeps no log on disk, or the chat has none.
    fn log_written_at(&self, _id: &str) -> Option<u64> {
        None
    }
    /// Reads the log and, unless a dry run, writes its compacted segments beside it. None: the
    /// store keeps no log on disk, or the chat has none.
    fn stage_compaction(&self, _id: &str, _mode: CompactMode) -> Result<Option<Staged>> {
        Ok(None)
    }
    /// Puts a staged compaction in place unless the log changed since (false). The caller holds
    /// the chat's append lock.
    fn commit_compaction(&self, _id: &str, _staged: Staged) -> Result<bool> {
        Ok(false)
    }
    /// Keeps `kept`, the records chat `id` keeps while a journal restore holds it
    /// (`hub/restore_writer.rs`), whole and durably beside its log, in place of what it kept
    /// before; None removes them. They take no seq: the restore needs the seqs past the log's
    /// end. Done only when it answers Ok. A store that keeps nothing across a restart keeps
    /// nothing here.
    fn keep_parked(&self, _id: &str, _kept: Option<&[u8]>) -> Result<()> {
        Ok(())
    }
    /// What [`StoreOps::keep_parked`] last kept for chat `id`.
    fn kept_parked(&self, _id: &str) -> Result<Option<Vec<u8>>> {
        Ok(None)
    }
    /// Writes a cold archive of `id`'s log beside it and checks it (`store/cold.rs`); None
    /// without a log to archive, or for a store that keeps none.
    fn stage_cold(&self, _id: &str) -> Result<Option<StagedCold>> {
        Ok(None)
    }
    /// Puts `staged` in place of the log, unless the log changed since (false). The caller holds
    /// the chat's append lock.
    fn commit_cold(&self, _id: &str, _staged: StagedCold) -> Result<bool> {
        Ok(false)
    }
    /// Puts a cold-archived chat's log back; false when it was not archived. Any read of the log
    /// does this on its own; the hub calls it to open a chat on purpose.
    fn rehydrate(&self, _id: &str) -> Result<bool> {
        Ok(false)
    }
    /// The chat's log is in its cold archive. A few `lstat`s, no read.
    fn is_cold(&self, _id: &str) -> bool {
        false
    }
    /// Moves a cold-archived chat's archive to the person's cloud history store (opt-in,
    /// `cmux-session-cloud`), leaving a stub; its next read fetches it back. The bytes freed, or
    /// None when the chat is not archived here, cloud history is off, or the archive changed.
    fn offload_cold(&self, _id: &str) -> Result<Option<u64>> {
        Ok(None)
    }
    /// Registers this machine's cloud history GC root: one tree naming the blob of every chat
    /// offloaded here, so the store keeps them (roots expire unless registered again within 90
    /// days). Call it after a batch of offloads, not per chat. The blobs named, or None when cloud
    /// history is off.
    fn register_cloud_root(&self) -> Result<Option<usize>> {
        Ok(None)
    }
    /// Cloud history is set up for this store's home (its config reads; no request).
    fn cloud_configured(&self) -> bool {
        false
    }
    /// The chat's archive went to cloud history: its stub is here and no `cold.zst`.
    fn offloaded(&self, _id: &str) -> bool {
        false
    }
    /// Called with a chat's id each time its log comes back from its cold archive, on any path
    /// (a read, an append, a fork's history): the hub drops the chat's preview
    /// (`hub/cold_archive.rs`). Called inside the store's own locks: it must take none of its
    /// own that a store caller may hold. Set once.
    fn on_rehydrate(&self, _hook: RehydrateHook) {}
    /// Writes and checks the archives of at most `max` of `id`'s sealed segments still hot, at
    /// zstd `level`, beside them (`store/cold_segments.rs`). None: nothing to move, or a store
    /// that keeps no segments.
    fn stage_cold_segments(
        &self,
        _id: &str,
        _max: usize,
        _level: i32,
    ) -> Result<Option<StagedColdSegments>> {
        Ok(None)
    }
    /// Readies the store for a cold segments' commit, with no lock of the chat held: the journal
    /// store's checkpoint must cover every line of them. False: not now.
    fn prepare_cold_segments(&self, _id: &str, _staged: &StagedColdSegments) -> Result<bool> {
        Ok(true)
    }
    /// Puts staged archives in place of their segments, each unless it changed since. The caller
    /// holds the chat's append lock. What it moved.
    fn commit_cold_segments(&self, _id: &str, _staged: StagedColdSegments) -> Result<ColdMoved> {
        Ok(ColdMoved::default())
    }
    /// Finishes what a crash left of a move of `id`'s segments (`store/cold_segments.rs`).
    fn settle_cold_segments(&self, _id: &str) -> Result<()> {
        Ok(())
    }
    /// Brings every cold segment of `id` back to a plain `.ndjson`, each checked against its
    /// index's SHA-256 before it goes in place (`store/cold_segments.rs`, `cmux chats warm`).
    fn warm_cold_segments(&self, _id: &str) -> Result<ColdWarmed> {
        Ok(ColdWarmed::default())
    }
    /// Called with a chat's id when its log seals a segment (rolls over to the next), under the
    /// store's writers' lock: it may only note the id and wake a worker. Set once.
    fn on_segment_sealed(&self, _hook: SealHook) {}
    /// Called with a chat's id each time its log grows past another [`GROWN_EVERY`] bytes
    /// (`hub/pack_as_it_grows.rs`), on the appending thread after the write, outside the store's
    /// writers' and segment's locks (the caller's append lock may be held): it may only note the
    /// id and wake a worker. Set once.
    fn on_log_grown(&self, _hook: SealHook) {}
    /// Drops per-session in-memory caches held by the store when `id` leaves memory (`hub/evict.rs`).
    fn forget_evicted(&self, _id: &str) {}
    /// Where handoff records live: `handoffs/` beside `sessions/`, or none
    /// (in memory) for the memory store.
    fn handoff_dir(&self) -> Option<PathBuf> {
        None
    }
    /// Where the brief and task ledger is saved (`hub/dispatch.rs`): `briefs.json` beside
    /// `sessions/`, or none (in memory) for the memory store, so a hub's tasks always name
    /// sessions of its own store.
    fn briefs_path(&self) -> Option<PathBuf> {
        None
    }
    /// Whether [`StoreOps::history_writer`] can write a fork's history into its log
    /// (`store/fork_view.rs`). False: forks copy their history as records.
    fn writes_history(&self) -> bool {
        false
    }
    /// Names `fork` a fork of `reference` before its meta is saved, so a delete or compaction of
    /// the chat from now on writes the history into it first (`store/fork_view.rs`). An error:
    /// the chat is gone.
    fn reserve_reference(&self, _fork: &str, _reference: &HistoryRef) -> Result<()> {
        Ok(())
    }
    /// Takes back a [`StoreOps::reserve_reference`] of a fork that was not made.
    fn forget_reference(&self, _fork: &str) {}
    /// Before `id`'s folder is replaced whole (a chat moved back here) or removed: every fork that
    /// references its history holds that history itself first, and no new fork references it
    /// until [`StoreOps::end_release`] (review of #37020). Use [`fence_history`].
    fn release_history(&self, _id: &str) -> Result<()> {
        Ok(())
    }
    /// Ends one [`StoreOps::release_history`].
    fn end_release(&self, _id: &str) {}
    /// A writer of the history a fork referenced, as its log's first segment. None: this store
    /// writes none ([`StoreOps::writes_history`]).
    fn history_writer(&self, _id: &str) -> Result<Option<Box<dyn HistoryWriter + '_>>> {
        Ok(None)
    }
    /// Where each chat's usage tracker is saved (`hub/usage_view.rs`): `usage-trackers/` beside
    /// `sessions/`, or none (in memory, read over by each daemon) for the memory store.
    fn usage_tracker_dir(&self) -> Option<PathBuf> {
        None
    }
}
