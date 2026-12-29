//! Persistence tiers for session metadata and the event log.
//!
//! `Local` writes `sessions/<id>/session.json` and append-only
//! `events/NNNNNN.ndjson` segments. `Memory` keeps the same data in RAM.
//! Both expose the same API so the hub does not care which is active.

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

pub mod blob_offload;
pub use blob_offload::{
    BlobRef, DEFAULT_MIN_BYTES as BLOB_OFFLOAD_DEFAULT_MIN_BYTES, has_blob_refs, list_blob_hashes,
    parse_blob_ref,
};
mod local_io;
use local_io::{held_file_bytes, is_zero, sync_directory};
pub mod compact;
pub use compact::{
    ChatDigest, CompactMode, Compaction, ReadBackFolder, Staged, register_read_back_factory,
};
pub mod deferred;
pub use deferred::{Deferral, HeldBack, Keep, held_file};
pub mod cold;
#[cfg(any(test, feature = "test-support"))]
pub use cold::REHYDRATE_PAUSES;
pub mod cold_segments;
pub use cold::{COLD_FILE, ColdStats, RehydrateHook, StagedCold};
pub use cold_segments::{ColdMoved, ColdWarmed, SealHook, StagedColdSegments};
pub mod superseded;
mod write_if_changed;
pub use superseded::{Superseded, SupersededVerdict, starts_prompt};
mod forward_scan;
mod kind_heads;
pub mod kind_index;
mod kind_lines;
mod sealed_segments;
mod segment_kinds;
mod segment_starts;
mod turn_index;
#[cfg(any(test, feature = "test-support"))]
pub use kind_heads::KEYED_KINDS;
mod segment_table;
pub use kind_heads::KindHead;
pub use kind_index::{DIR as KIND_INDEX_DIR, INDEXED_KINDS, carry_copy as carry_kind_index};
pub use segment_table::SegmentList;
pub use turn_index::{DIR as TURN_INDEX_DIR, TurnOffset};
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
pub use meta_parts::to_writer_without_parts;
pub mod shared_value;
pub mod text_index;
pub use shared_value::{CompactJson, SharedRows, SharedText, SharedValue};
use shared_value::{cj_meta, cj_opt};

mod session_records;
pub use session_records::ClaudeTokenRecovery;
pub use session_records::{
    ApprovedPlan, AwayRecap, CapacityFallback, EventRecord, ForkBefore, ForkRequest, ForkStart,
    HeldMode, LastReturn, NewestWindow, SessionStatus, TerminalDriver, TerminalInput, WaitReason,
    WatchedTurn, Watching,
};

mod created_by;
mod session_meta;
pub use session_meta::{
    AuthChange, ColdPreview, CreatedBy, CreatorKind, Lineage, PreviewMessage,
    RETIRED_AGENT_SESSION_IDS, SessionMeta, StartLevel, SubagentForkOf, SubsessionLimits,
    SubsessionLink, ToolInventory, ToolRow, TurnUsage,
};

/// One chat store root a spawn's env named: `harness` is a chat index
/// adapter id (`claude-code`, `codex`, ...) or, for a profile's own `sessions`
/// roots, the profile id. Never carries other env values.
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
    #[cfg(any(test, feature = "test-support"))]
    if let Some(now) = test_clock::followed_now_ms() {
        return now;
    }
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0);
    #[cfg(any(test, feature = "test-support"))]
    let now = now + test_clock::ahead_ms();
    now
}

/// Compressed time for tests (`stress/`): this thread's [`now_ms`] runs ahead of the wall clock
/// by what it was moved, so a day of timestamps passes in a loop. Other threads see wall time.
/// Followed (`follow_tokio`), it is the wall time at the follow plus tokio's ticked time, never
/// the real time since.
#[cfg(any(test, feature = "test-support"))]
pub mod test_clock;

mod trait_ops;
pub use trait_ops::StoreOps;
mod trait_def;
pub use trait_def::Store;

/// [`Store::newest_window`] by `scan_back`, for a store with no cheaper read of its seqs.
pub fn newest_window_by_scan<S: Store + ?Sized>(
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
pub use log_line::{Needle, SPAWN_AGENT, SUBAGENT_OBJECT, SUBAGENTS_ARRAY, line_names_subagent};
pub use log_line::{RecordHead, line_head};

/// Where a log line is: its segment's number and the byte offset its line starts at
/// (`Store::scan_heads_from`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct LinePos {
    pub segment: u32,
    pub offset: u64,
}

#[cfg(any(test, feature = "test-support"))]
pub use log_line::{HEADS_READ, PARSED_BYTES, PARSED_LINES};

use log_line::{
    first_seq, for_each_line_rev, for_each_line_rev_between, for_each_line_rev_from, offset_of_seq,
    parse_record, record_dir, record_kind, record_reads, record_seq,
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

/// Writes the event journal a run left in `home`, if any, into that home's logs and
/// `session.json` files, checkpoints it and retires its records: afterwards the home's `sessions/`
/// hold every acknowledged change on their own. For code that moves or merges a home's chat
/// folders without a daemon (the build adoption, `cmux-tui`'s `build_adopt`): a daemon that
/// stopped without a shutdown leaves changes only its journal holds (a new chat's `session.json`
/// is written by a checkpoint). Nothing to do without a journal. No daemon may run in `home`: the
/// caller holds its `daemon.lock`.
pub fn catch_up_journal(config: &StoreConfig, home: &Path) -> Result<()> {
    journal_store::catch_up(config, home)
}

mod durability;
pub use durability::{Durability, FULL_WAIT, ShowAfter};

/// A saved image's digest ([`Store::save_digest`]): equal metadata gives an equal one.
pub type MetaDigest = [u8; 32];
pub use durability::{RecordClass, record_class, streamed};
mod journal_store;
#[cfg(any(test, feature = "test-support"))]
pub use journal_store::open_with_journal;
#[cfg(any(test, feature = "test-support"))]
pub use journal_store::{CHECKPOINT_BYTES, DISK_RESERVE, set_test_free};
pub mod log_sync;
mod segment_writer;
pub use segment_writer::GROWN_EVERY;
use segment_writer::SegmentWriter;
pub mod open_logs;
#[cfg(any(test, feature = "test-support"))]
pub use journal_store::{hold_next_read_fence_on_this_thread, pause_next_log_write_on_this_thread};
pub use log_sync::SyncFailed;
#[cfg(all(any(test, feature = "test-support"), unix))]
pub mod sync_model;

mod memory;
pub use memory::MemoryStore;
#[cfg(any(test, feature = "test-support"))]
pub use memory::{COPY_FORKS, REFUSE_APPENDS};

// ----------------------------------------------------------------- local

/// A chat's restore point, beside its `session.json` (`hub/restore_point.rs`).
const RESTORE_POINT: &str = "restore-point.json";
const INBOX_POINT: &str = "inbox-point.json";
/// A chat's adoption checkpoint, beside its `session.json` (`hub/hosts/checkpoint.rs`).
const ADOPTION_CHECKPOINT: &str = "adoption-checkpoint.json";

mod local_store;
pub use local_store::LocalStore;
use local_store::{HELD, PARKED, StatusOnly, Writers, cut_back, is_not_found, note_write_budget};
#[cfg(debug_assertions)] // dev-nightly: debug-only test seam
pub mod disk_fault;
mod local_store_impl;
mod local_store_ops;
mod segment_zero;
#[cfg(any(test, feature = "test-support"))]
pub mod test_write_fault;

/// Open one event segment for append, owner-only from creation and after an
/// older build left it with wider permissions.
#[cfg(unix)]
pub fn open_private_append(path: &Path) -> Result<File> {
    use std::os::unix::fs::PermissionsExt;
    crate::config::refuse_lost_home(path)?;

    // Through the folder this daemon holds (`home_fs`): a home replaced after the check never
    // gets the segment.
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
pub fn open_private_append(path: &Path) -> Result<File> {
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

#[cfg(test)]
mod head_tests;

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
mod deferred_close_tests;
#[cfg(test)]
mod held_home_reads_tests;

#[cfg(any(test, feature = "test-support"))]
thread_local! {
    /// Tests only: the bytes of the lines this thread's forward reads (`scan_lines`) read.
    pub static FORWARD_READ_BYTES: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
}

#[cfg(all(test, unix))]
#[path = "startup_tests.rs"]
mod startup_tests;

#[cfg(any(test, feature = "test-support"))]
use test_write_fault::{between_segments, fails_before_marker, fails_kept_read};
#[cfg(any(test, feature = "test-support"))]
pub use test_write_fault::{
    between_segments_once, fail_before_marker_once, fail_kept_reads, kept_reads_again,
};
