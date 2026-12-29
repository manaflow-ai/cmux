//! `LocalStore` definition and inherent filesystem helpers, split from `store/mod.rs`.

use super::*;

pub struct LocalStore {
    pub(super) root: PathBuf,
    pub(super) segment_bytes: u64,
    pub(super) writers: std::sync::RwLock<Writers>,
    /// The most logs held open ([`open_logs`]).
    pub(super) open_logs: usize,
    /// Read-held by every write, true once `seal` ran: a write either lands before the seal
    /// returns or not at all.
    pub(super) sealed: std::sync::RwLock<bool>,
    /// A log's sync on its close failed (`SegmentWriter::close`): its lines may be lost on the
    /// disk. The journal store then keeps every line in its journal (`store/journal_store.rs`).
    pub(super) sync_failed: std::sync::atomic::AtomicBool,
    /// The closes an append syncs after the writers' lock (`store/segment_writer.rs`).
    pub(super) closes: segment_writer::ClosesUnderWay,
    /// [`StoreOps::unlisted`]: folders whose `session.json` is there and did not read.
    pub(super) unlisted: Mutex<std::collections::BTreeSet<String>>,
    /// One lock per chat ([`cold::ChatLocks`]), held by every change that removes one of the
    /// chat's log's copies: a cold archive's commit, a rehydrate and its settle
    /// (`store/cold.rs`), and a cold segment's commit, warm and settle
    /// (`store/cold_segments.rs`). Always after the writers' lock when both are taken: two reads
    /// of an archived chat rehydrate it once.
    pub(super) cold: cold::ChatLocks,
    /// What this store's temporary cold-segment files carry in their names
    /// (`store/cold_segments.rs`): a settle removes only those of another store, a crash's,
    /// never one a move or warm of this store is writing (#43562 review F1).
    pub(super) cold_tag: String,
    /// [`StoreOps::on_rehydrate`].
    pub(super) rehydrate_hook: std::sync::OnceLock<RehydrateHook>,
    /// [`StoreOps::on_segment_sealed`].
    pub(super) seal_hook: std::sync::OnceLock<SealHook>,
    /// [`StoreOps::on_log_grown`].
    pub(super) grow_hook: std::sync::OnceLock<SealHook>,
    /// The parts files written or read (`store/meta_parts.rs`).
    pub(super) parts: meta_parts::PartsMemo,
    /// The segments' record heads a keyed scan read (`store/kind_heads.rs`).
    pub(super) kind_heads: kind_heads::KindHeads,
    /// The copies of segments' indexed kinds the reads checked (`store/kind_index.rs`).
    pub(super) kind_index_checks: kind_index::Checked,
    /// Where each copy's lines are, by kind (`store/kind_lines.rs`).
    pub(super) kind_lines: kind_lines::KindLines,
    /// Per-segment turn-to-byte-offset index cache (`store/turn_index.rs`).
    pub(super) turn_index: turn_index::TurnIndexCache,
    /// Each segment's first seq, once read (`store/segment_starts.rs`).
    pub segment_starts: segment_starts::SegmentStarts,
    /// The kinds of the segments a read back walked whole (`store/segment_kinds.rs`).
    pub(super) segment_kinds: segment_kinds::SegmentKinds,
    pub(super) segment_table: segment_table::SegmentTable,
    /// Minimum string byte length to offload to `<session>/blobs/` (`0` disables).
    pub(super) blob_offload_min_bytes: std::sync::atomic::AtomicUsize,
    #[cfg(any(test, feature = "test-support"))]
    pub meta_saves: std::sync::Arc<std::sync::atomic::AtomicU64>,
}

/// The logs held open, at most `LocalStore::open_logs` (`store/open_logs.rs`): the least
/// recently written one is closed for a new one.
#[derive(Default)]
pub(super) struct Writers {
    pub(super) open: HashMap<String, SegmentWriter>,
    /// Counts appends; a writer's `used` is the count at its last one. Atomic, so an append to
    /// an open segment counts under the map's read lock (`LocalStore::segment_for`).
    pub(super) clock: std::sync::atomic::AtomicU64,
    /// Each chat's count of changes to lines already written, once read (`store/log_bytes.rs`):
    /// read and bumped only under this lock.
    pub(super) stamps: HashMap<String, u64>,
}

/// What a chat keeps while a journal restore holds it (`StoreOps::keep_parked`), beside its log.
pub(super) const PARKED: &str = "parked.json";
/// The folder of a chat's held tool output bodies (`Store::keep_held`), beside its log.
pub(super) const HELD: &str = "held";

impl LocalStore {
    /// The writers' map to change it (open, evict, rotate, close, cut, stamp) or to hold every
    /// append off: all but an append to an open segment with room, which reads it
    /// (`LocalStore::segment_for`).
    pub(super) fn lock_writers(&self) -> std::sync::RwLockWriteGuard<'_, Writers> {
        self.writers.write().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    pub fn new(root: PathBuf, segment_bytes: u64) -> Result<Self> {
        crate::config::private_state_dir(&root)
            .with_context(|| format!("create private store {}", root.display()))?;
        Ok(Self {
            root,
            segment_bytes: segment_bytes.max(64 * 1024),
            writers: std::sync::RwLock::new(Writers::default()),
            open_logs: open_logs::now(),
            sealed: Default::default(),
            sync_failed: Default::default(),
            closes: Default::default(),
            unlisted: Default::default(),
            cold: Default::default(),
            cold_tag: format!("{}x{}", std::process::id(), uuid::Uuid::now_v7().simple()),
            rehydrate_hook: Default::default(),
            seal_hook: Default::default(),
            grow_hook: Default::default(),
            parts: Default::default(),
            kind_heads: Default::default(),
            kind_index_checks: Default::default(),
            kind_lines: Default::default(),
            turn_index: Default::default(),
            segment_starts: Default::default(),
            segment_kinds: Default::default(),
            segment_table: Default::default(),
            blob_offload_min_bytes: std::sync::atomic::AtomicUsize::new(
                blob_offload::default_min_bytes(),
            ),
            #[cfg(any(test, feature = "test-support"))]
            meta_saves: Default::default(),
        })
    }

    /// Held through a write; refused once the store is sealed (`Store::seal`).
    pub(super) fn writable(&self) -> Result<std::sync::RwLockReadGuard<'_, bool>> {
        let sealed = self.sealed.read().unwrap_or_else(std::sync::PoisonError::into_inner);
        if *sealed {
            anyhow::bail!("the store is sealed: the daemon has shut down");
        }
        Ok(sealed)
    }

    pub fn dir(&self, id: &str) -> PathBuf {
        self.root.join(id)
    }

    #[cfg(any(test, feature = "test-support"))]
    pub fn root(&self) -> &Path {
        &self.root
    }

    pub(super) fn mark_unlisted(&self, id: &str, unread: bool) {
        let mut unlisted = self.unlisted.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if unread {
            unlisted.insert(id.to_owned());
        } else {
            unlisted.remove(id);
        }
    }

    /// Exact on-demand reads use the same directory checks as the background list before
    /// trusting metadata or reading any log. In particular, neither directory may be a link.
    pub(super) fn validate_session_dir(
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

    pub(super) fn purged_startup_entry(&self, id: &str, status: SessionStatus) -> Result<bool> {
        Ok(status == SessionStatus::Closed && !self.has_records(id)?)
    }

    /// Whether the session's log holds a record: a segment with a byte in it (no line
    /// is read), or a compaction's record (`store/compact.rs`), which keeps a closed
    /// chat's log however little of it stays. Every session the hub creates logs `created`
    /// right after its first save, so a record without a log is a purged session's that a
    /// late save wrote back.
    /// A cold archive (`store/cold.rs`) is a log too, and is not opened; so is its cloud stub
    /// (an archive offloaded to cloud history), and a segment zstd'd in place
    /// (`store/sealed_segments.rs`), which its first read decodes back.
    pub(super) fn has_records(&self, id: &str) -> Result<bool> {
        // A home that is no longer the held one is an error, never "no record" (#41721
        // review F1): a closed chat with no record reads as purged.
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

    pub(super) fn open_writer(&self, id: &str) -> Result<SegmentWriter> {
        let dir = self.dir(id).join("events");
        crate::config::private_state_dir(&self.dir(id))?;
        crate::config::private_state_dir(&dir)?;
        // Under the writers' lock (`append_line`), which finished any cut left halfway first.
        let (segs, _) = self.list_segments(id)?;
        // Never segment `000000`: it holds only a fork's history, written whole and renamed in
        // place (`history_writer`), which would replace a record appended to it (review of
        // #37020). A log whose only segment it is goes on in `000001`.
        // Nor a cold segment's archive (`store/cold_segments.rs`): the log goes on in the next.
        let (index, path) = match segs.last().filter(|(i, _)| *i > 0) {
            Some((i, p)) if cold_segments::is_cold(p) => {
                let next = i.saturating_add(1);
                (next, dir.join(format!("{next:06}.ndjson")))
            }
            Some((i, p)) => (*i, p.clone()),
            None => (1, dir.join("000001.ndjson")),
        };
        let file = open_private_append(&path)?;
        let written = cut_torn_tail(&file, &path)?;
        Ok(SegmentWriter::new(index, file, written, 0))
    }
}

pub(super) fn is_not_found(error: &anyhow::Error) -> bool {
    error.downcast_ref::<std::io::Error>().is_some_and(|e| e.kind() == std::io::ErrorKind::NotFound)
}

/// A session record's status alone, read without the rest of the record.
#[derive(Deserialize)]
pub(super) struct StatusOnly {
    pub(super) status: SessionStatus,
}

/// The event logs' write budget per kind (`cmux_tui_platform::write_budget`): a kind past 8 MiB
/// or 20,000 records an hour, or one whose records mostly repeat, is a writer to fix.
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

/// Counts `record`, `bytes` on disk, against [`EVENT_LOG_BUDGET`] where budgets count (debug
/// builds, tests, `CMUX_WRITE_BUDGET=1`), and warns once a kind is over.
pub(super) fn note_write_budget(record: &EventRecord, bytes: usize) {
    if !cmux_tui_platform::write_budget::WriteBudget::enabled() {
        return;
    }
    if let Some(warning) = EVENT_LOG_BUDGET.note(&record.kind, bytes, &record.msg, now_ms()) {
        tracing::warn!("{warning}");
    }
}

/// Cuts the log segment at `path` to `len` bytes, through its own handle opened to write: the
/// writer's handle may only append (Windows grants it `FILE_APPEND_DATA` alone, and a truncate
/// needs `FILE_WRITE_DATA`). The handle gets the same owner-only, no-link checks as every other
/// open of a segment (`journal_store::repair::open_segment_to_write`).
pub(super) fn cut_back(path: &Path, len: u64) -> Result<()> {
    #[cfg(any(test, feature = "test-support"))]
    if test_write_fault::take_cut_failure() {
        anyhow::bail!("a failed cut (a test)");
    }
    let file = journal_store::repair::open_segment_to_write(path)?;
    file.set_len(len)?;
    #[cfg(all(any(test, feature = "test-support"), unix))]
    sync_model::cut(&file, len);
    Ok(())
}

/// Cuts a segment opened for appending back to its last whole line and returns its length
/// after. Every record is written with its newline, so bytes after the last one are a torn
/// append (a process killed mid-write, a full disk): left there, the next record would be glued
/// onto them and lost. They never were a record, so nothing kept is cut.
pub(super) fn cut_torn_tail(file: &File, path: &Path) -> Result<u64> {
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
        // `end - start` is at most the chunk length, so `get_mut` always finds the part.
        let want = usize::try_from(end.saturating_sub(start))?;
        let Some(part) = chunk.get_mut(..want) else {
            anyhow::bail!("torn-tail read of {want} bytes is past its {} byte chunk", chunk.len());
        };
        reader.seek(SeekFrom::Start(start))?;
        reader.read_exact(part)?;
        if let Some(at) = part.iter().rposition(|b| *b == b'\n') {
            end = start.saturating_add(u64::try_from(at).unwrap_or(u64::MAX)).saturating_add(1);
            break;
        }
        end = start;
    }
    if end < len {
        tracing::warn!(
            path = %path.display(),
            torn = len.saturating_sub(end),
            "cutting a torn append from the end of an event log"
        );
        cut_back(path, end)?;
    }
    Ok(end)
}
