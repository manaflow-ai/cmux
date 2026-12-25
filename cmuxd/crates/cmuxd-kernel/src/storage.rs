use crate::journal::{
    SnapshotEnvelope, read_journal_records_tolerant, replay_from_snapshot, write_journal_record,
};
use crate::model::KernelState;
use cmuxd_proto::EventRecord;
use std::fs::{self, File, OpenOptions};
use std::io::{self, BufReader, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

static ATOMIC_TMP_SEQ: AtomicU64 = AtomicU64::new(1);

/// Number of appended journal records before automatic snapshot compaction.
pub const DEFAULT_COMPACT_THRESHOLD: usize = 256;

/// Crash-safe durable storage for `cmuxd-kernel` state using atomic snapshot + fsynced NDJSON WAL.
pub struct DurableKernelStore {
    dir: PathBuf,
    snapshot_path: PathBuf,
    journal_path: PathBuf,
    journal_file: File,
    uncompacted: usize,
    compact_threshold: usize,
}

impl DurableKernelStore {
    /// Open or create durable storage under `dir`, restoring snapshot + crash-tolerant journal tail.
    pub fn open(dir: &Path) -> io::Result<(Self, KernelState, Vec<EventRecord>)> {
        Self::open_with_threshold(dir, DEFAULT_COMPACT_THRESHOLD)
    }

    pub fn open_with_threshold(
        dir: &Path,
        compact_threshold: usize,
    ) -> io::Result<(Self, KernelState, Vec<EventRecord>)> {
        fs::create_dir_all(dir)?;
        let snapshot_path = dir.join("kernel.snapshot.json");
        let journal_path = dir.join("kernel.journal.ndjson");

        let snapshot = if snapshot_path.is_file() {
            let bytes = fs::read(&snapshot_path)?;
            if bytes.is_empty() {
                None
            } else {
                Some(
                    SnapshotEnvelope::from_json_bytes(&bytes)
                        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?,
                )
            }
        } else {
            None
        };

        let mut records = Vec::new();
        let mut had_torn_tail = false;
        if journal_path.is_file() {
            let file = File::open(&journal_path)?;
            let (parsed, torn) = read_journal_records_tolerant(BufReader::new(file))?;
            records = parsed;
            had_torn_tail = torn;
        }

        let state = replay_from_snapshot(snapshot, &records)
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;

        // Rewrite clean journal if a torn crash tail was discarded so subsequent appends start on a newline.
        if had_torn_tail {
            rewrite_journal_atomic(&journal_path, &records)?;
        }

        let journal_file = OpenOptions::new()
            .create(true)
            .append(true)
            .open(&journal_path)?;

        let store = Self {
            dir: dir.to_path_buf(),
            snapshot_path,
            journal_path,
            journal_file,
            uncompacted: records.len(),
            compact_threshold: compact_threshold.max(1),
        };
        Ok((store, state, records))
    }

    /// Durably append one committed event record, compacting automatically at threshold.
    pub fn append(&mut self, record: &EventRecord, state: &KernelState) -> io::Result<()> {
        write_journal_record(&mut self.journal_file, record)?;
        self.journal_file.flush()?;
        self.journal_file.sync_data()?;
        self.uncompacted += 1;
        if self.uncompacted >= self.compact_threshold {
            self.compact(state)?;
        }
        Ok(())
    }

    /// Atomically persist a full snapshot and truncate the journal tail.
    pub fn compact(&mut self, state: &KernelState) -> io::Result<()> {
        let env = SnapshotEnvelope::capture(state);
        let bytes = env
            .to_json_bytes()
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;
        atomic_write_file(&self.snapshot_path, &bytes)?;

        // Truncate journal after snapshot is durably renamed into place.
        let fresh = OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(true)
            .open(&self.journal_path)?;
        fresh.sync_data()?;
        self.journal_file = OpenOptions::new()
            .create(true)
            .append(true)
            .open(&self.journal_path)?;
        self.uncompacted = 0;
        Ok(())
    }

    pub fn dir(&self) -> &Path {
        &self.dir
    }

    pub fn uncompacted_count(&self) -> usize {
        self.uncompacted
    }
}

/// Write `bytes` to a sibling temp file, fsync, and atomically rename into `target`.
pub fn atomic_write_file(target: &Path, bytes: &[u8]) -> io::Result<()> {
    let parent = target
        .parent()
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "target path has no parent"))?;
    fs::create_dir_all(parent)?;
    let file_name = target
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("state");
    let seq = ATOMIC_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp_path = parent.join(format!(".{file_name}.{}.{seq}.tmp", std::process::id()));
    {
        let mut f = OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(true)
            .open(&tmp_path)?;
        f.write_all(bytes)?;
        f.flush()?;
        f.sync_all()?;
    }
    #[cfg(windows)]
    if target.exists() {
        let _ = fs::remove_file(target);
    }
    fs::rename(&tmp_path, target)?;
    #[cfg(unix)]
    if let Ok(dir_f) = File::open(parent) {
        let _ = dir_f.sync_all();
    }
    Ok(())
}

fn rewrite_journal_atomic(path: &Path, records: &[EventRecord]) -> io::Result<()> {
    let mut buf = Vec::new();
    for rec in records {
        write_journal_record(&mut buf, rec)?;
    }
    atomic_write_file(path, &buf)
}
