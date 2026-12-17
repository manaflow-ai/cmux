//! The next log append on this thread writes only its first `kept` bytes and then fails as a
//! full disk does (`ENOSPC`), the partial write a full disk or a killed process leaves.

use std::cell::Cell;

thread_local!(static NEXT: Cell<Option<usize>> = const { Cell::new(None) });
thread_local!(static FAIL_CUT: Cell<bool> = const { Cell::new(false) });

pub(crate) fn partial(kept: usize) {
    NEXT.with(|n| n.set(Some(kept)));
}

/// `partial`, and the cut back after it fails too (the disk refuses the truncate).
pub(crate) fn partial_and_failed_cut(kept: usize) {
    partial(kept);
    FAIL_CUT.with(|f| f.set(true));
}

pub(super) fn take() -> Option<usize> {
    NEXT.with(Cell::take)
}

pub(super) fn take_cut_failure() -> bool {
    FAIL_CUT.with(|f| f.replace(false))
}

/// Tests only: the chat whose next commit (`compact.rs` `commit_compaction`) fails once its
/// segments are in place, before its record says it is complete, as a failed write of that
/// record does: the log is the shorter one already, and the call fails (review of #37284 at
/// fd33a65b, F2).
static FAIL_BEFORE_MARKER: std::sync::Mutex<Vec<String>> = std::sync::Mutex::new(Vec::new());

/// Tests only: arms [`FAIL_BEFORE_MARKER`] for chat `id`, once.
pub(crate) fn fail_before_marker_once(id: &str) {
    FAIL_BEFORE_MARKER.lock().unwrap_or_else(|e| e.into_inner()).push(id.to_owned());
}

/// Tests only: what runs once a commit of chat `id`'s staged log (`compact.rs`
/// `commit_compaction`) replaced its first segment, before its second: a crash there, as a test
/// copies what the disk holds then (review of #37284 at b7496c3f, F2).
pub(crate) type Crash = Box<dyn FnOnce() + Send>;

// test-hook-allow: armed per chat id, and only that chat's run takes it
static BETWEEN_SEGMENTS: std::sync::Mutex<Vec<(String, Crash)>> = std::sync::Mutex::new(Vec::new());

/// Tests only: arms [`BETWEEN_SEGMENTS`] for chat `id`, once. The hook is process-wide and tests
/// run in parallel: `id` is a chat no other test uses, or another test's commit takes the crash.
pub(crate) fn between_segments_once(id: &str, crash: Crash) {
    BETWEEN_SEGMENTS.lock().unwrap_or_else(|e| e.into_inner()).push((id.to_owned(), crash));
}

/// Runs [`between_segments_once`]'s crash of chat `id`, on the committing thread.
pub(super) fn between_segments(id: &str) {
    let crash = {
        let mut armed = BETWEEN_SEGMENTS.lock().unwrap_or_else(|e| e.into_inner());
        let at = armed.iter().position(|(at, _)| at == id);
        at.map(|at| armed.swap_remove(at).1)
    };
    if let Some(crash) = crash {
        crash();
    }
}

/// Tests only: the chats whose reads of their kept records (`parked.json`, `Store::kept_parked`)
/// fail, as a transient read error does, until [`kept_reads_again`] (review of #37284 at
/// 23e76b07, F2). Per chat: tests run at once.
static FAIL_KEPT_READ: std::sync::Mutex<Vec<String>> = std::sync::Mutex::new(Vec::new());

/// Tests only: every read of chat `id`'s kept records fails from now ([`FAIL_KEPT_READ`]).
pub(crate) fn fail_kept_reads(id: &str) {
    FAIL_KEPT_READ.lock().unwrap_or_else(|e| e.into_inner()).push(id.to_owned());
}

/// Tests only: chat `id`'s kept records read again.
pub(crate) fn kept_reads_again(id: &str) {
    FAIL_KEPT_READ.lock().unwrap_or_else(|e| e.into_inner()).retain(|a| a != id);
}

pub(super) fn fails_kept_read(id: &str) -> bool {
    FAIL_KEPT_READ.lock().unwrap_or_else(|e| e.into_inner()).iter().any(|a| a == id)
}

pub(super) fn fails_before_marker(id: &str) -> bool {
    let mut armed = FAIL_BEFORE_MARKER.lock().unwrap_or_else(|e| e.into_inner());
    let at = armed.iter().position(|a| a == id);
    at.map(|at| armed.swap_remove(at)).is_some()
}
