//! `StoreOps` implementation for `LocalStore`, split from `store/mod.rs`.

use super::segment_zero::SegmentZero;
use super::*;

impl StoreOps for LocalStore {
    fn unlisted(&self) -> Vec<String> {
        let unlisted = self.unlisted.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        unlisted.iter().cloned().collect()
    }

    fn bump_log_stamp(&self, id: &str, by: u64) -> Result<()> {
        self.bump_stamp(id, by)
    }

    fn writes_history(&self) -> bool {
        true
    }

    /// Segment `000000`, written beside the log under a temporary name and renamed in whole.
    fn history_writer(&self, id: &str) -> Result<Option<Box<dyn HistoryWriter + '_>>> {
        // An archived log comes back before a segment is written beside it.
        self.rehydrate(id)?;
        #[cfg(any(test, feature = "test-support"))]
        log_sync::hold(&cold::HOLD_AFTER_HISTORY_REHYDRATE);
        let _open = self.writable()?;
        let dir = self.dir(id).join("events");
        crate::config::private_state_dir(&self.dir(id))?;
        crate::config::private_state_dir(&dir)?;
        let path = dir.join("000000.ndjson");
        let tmp = dir.join(format!("000000.ndjson.history.{}", uuid::Uuid::now_v7()));
        let file = std::io::BufWriter::with_capacity(256 * 1024, open_private_append(&tmp)?);
        Ok(Some(Box::new(SegmentZero { store: self, file: Some(file), tmp, path, dir })))
    }

    fn read_blob(&self, id: &str, blake3_hex: &str) -> Result<String> {
        blob_offload::read_blob_str(&self.dir(id), blake3_hex, None)
    }

    fn hydrate_record(&self, id: &str, record: &mut EventRecord) -> Result<usize> {
        blob_offload::hydrate_record_with_cache(&self.dir(id), record, None)
    }

    /// None once the log was compacted since it was saved: a compaction cuts records' strings
    /// in place (`store/compact.rs`), which a fold of them would read differently. The file's
    /// first line is the digest of the compaction marker it was saved under.
    fn adoption_checkpoint(&self, id: &str) -> Option<Vec<u8>> {
        let path = self.dir(id).join(ADOPTION_CHECKPOINT);
        let mut bytes = write_if_changed::read_noted(&path, held_file_bytes)?;
        let nl = bytes.iter().position(|&b| b == b'\n')?;
        if bytes.get(..nl) != Some(self.compaction_digest(id).as_bytes()) {
            return None;
        }
        // In place: a long chat's checkpoint is tens of MB, which a copy held twice.
        bytes.drain(..=nl);
        Some(bytes)
    }

    fn save_adoption_checkpoint(&self, id: &str, mut bytes: Vec<u8>) -> Result<()> {
        let _open = self.writable()?;
        let dir = self.dir(id);
        // As `save_restore_point`: a chat whose folder went away gets no file of its own again.
        let folder = crate::home_fs::symlink_metadata(&dir).is_ok_and(|m| m.file_type().is_dir());
        anyhow::ensure!(folder, "no folder for {id}");
        // The digest line goes in front in place (`serde_json::to_vec` leaves room as it
        // grows), not into a second buffer the size of the checkpoint.
        let mut head = self.compaction_digest(id).into_bytes();
        head.push(b'\n');
        bytes.splice(..0, head);
        write_if_changed::write_atomic_if_changed(&dir.join(ADOPTION_CHECKPOINT), &bytes)
    }

    fn close_log(&self, id: &str) {
        let mut writers = self.lock_writers();
        self.close_writer_locked(id, &mut writers);
    }

    fn compacted_seq(&self, id: &str) -> Option<u64> {
        LocalStore::compacted_seq(self, id)
    }

    fn log_written_at(&self, id: &str) -> Option<u64> {
        LocalStore::log_written_at(self, id)
    }

    fn stage_compaction(&self, id: &str, mode: CompactMode) -> Result<Option<Staged>> {
        // Not under the seal: staging writes only copies beside the log, and a large log's
        // stage would hold a shutdown's seal for as long as it reads (router review of #28503).
        // The commit that puts them in place is sealed.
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

    /// `<id>/parked.json`, beside the chat's `events/`: written whole by a rename, its file and
    /// folder synced before it answers. Never makes the chat's folder: a purged chat keeps none.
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
        #[cfg(any(test, feature = "test-support"))]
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

    fn forget_evicted(&self, id: &str) {
        self.parts.forget(id);
        self.forget_stamp(id);
        self.forget_log_caches(id);
    }

    fn handoff_dir(&self) -> Option<PathBuf> {
        self.root.parent().map(|home| home.join("handoffs"))
    }

    fn briefs_path(&self) -> Option<PathBuf> {
        self.root.parent().map(|home| home.join("briefs.json"))
    }

    fn usage_tracker_dir(&self) -> Option<PathBuf> {
        self.root.parent().map(|home| home.join("usage-trackers"))
    }
}

#[cfg(test)]
mod history_writer_tests {
    use super::*;

    #[test]
    fn concurrent_history_writers_use_distinct_temp_files_without_corrupting_segment_zero() {
        let root = tempfile::tempdir().unwrap();
        let store = LocalStore::new(root.path().to_path_buf(), 1 << 20).unwrap();
        let id = "hist-concurrent";
        let meta: SessionMeta = serde_json::from_value(serde_json::json!({
            "schema": "acpmux.session.v1",
            "id": id,
            "name": "hist",
            "harness": "fake",
            "cwd": "/tmp",
            "status": "idle",
            "createdAt": 1,
            "updatedAt": 1,
        }))
        .unwrap();
        store.save(&meta).unwrap();

        let mut w1 = store.history_writer(id).unwrap().unwrap();
        let mut w2 = store.history_writer(id).unwrap().unwrap();
        let rec = |seq: u64, text: &str| EventRecord {
            seq,
            at: seq,
            dir: "in".into(),
            kind: "user_message".into(),
            msg: serde_json::json!({"text": text}),
            host_seq: None,
        };
        w1.write(&rec(1, "from-w1-a")).unwrap();
        w2.write(&rec(1, "from-w2-a")).unwrap();
        w1.write(&rec(2, "from-w1-b")).unwrap();

        // Committing w1 must not be broken by w2 having opened earlier, and dropping w2 cleans
        // up its own temp file without disturbing segment 000000.
        w1.commit().unwrap();
        drop(w2);

        let events = store.events(id, 0, 100).unwrap();
        let texts: Vec<&str> =
            events.iter().filter_map(|e| e.msg.get("text").and_then(|v| v.as_str())).collect();
        assert_eq!(texts, vec!["from-w1-a", "from-w1-b"]);

        let events_dir = root.path().join(id).join("events");
        let leftover: Vec<_> = std::fs::read_dir(&events_dir)
            .unwrap()
            .flatten()
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .filter(|n| n.contains(".history"))
            .collect();
        assert!(leftover.is_empty(), "leftover history temp files: {leftover:?}");
    }
}
