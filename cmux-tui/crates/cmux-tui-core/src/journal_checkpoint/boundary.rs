//! Boundary checkpoints: a row that marks a journal sequence and stores no session state.
//!
//! A checkpoint row does two jobs. Its `source_sequence` is the boundary that sealing, pruning
//! and the checkpoint list read. Its `state_json` has one reader, the restore preview. The
//! daemon's own checkpoints (journal maintenance, a terminal host's reconnect, shutdown) are
//! taken for the boundary and for the terminal screens the output store writes with them, and
//! they stored the snapshot of the whole session for a reader that seldom comes. Past the
//! terminal limit no such row could be written at all, so the journal of a large session was
//! never sealed or trimmed (15,000 workspaces with 9,000 parked terminals, 2026-12-07).
//!
//! A boundary row has `reducer_version` [`JOURNAL_BOUNDARY_VERSION`] and the state
//! `{"boundary":true}`: the same bytes for a session of any size, and no terminal limit. A
//! restore preview of one builds the state when it is asked for ([`built_state`]): the
//! session's snapshot at the journal's head, which is what a stored state and the records
//! after it reduce to. A checkpoint a client asks for (`session.journal.checkpoint.create`)
//! keeps its stored state and version 1.
//!
//! Mixed builds, both ways. This build reads a version 1 row as before. A build from before
//! this one lists, seals and prunes boundary rows like any other (those read no state) and
//! starts on a registry that holds them; it refuses only a restore preview of one
//! ("unsupported checkpoint reducer version 2") until its own next checkpoint, which stores a
//! state again.

use serde_json::{Value, json};

use super::{CapturedCheckpoint, JOURNAL_REDUCER_VERSION, MAX_CHECKPOINT_CAPTURE_ATTEMPTS};
use crate::{JournalCheckpoint, Mux};

/// The `reducer_version` of a boundary row.
pub(crate) const JOURNAL_BOUNDARY_VERSION: u32 = 2;

/// What a boundary row stores as its state: nothing of the session.
fn boundary_state() -> Value {
    json!({"boundary":true})
}

/// The cut of a boundary row: the journal's head, with every output frame that reached
/// ingress drained into the journal before it and the terminal screens written beside it
/// (the output store keeps them, `output_store.rs`; a respawn after a reboot shows them).
/// It reads no workspace, screen, pane, tab or terminal: two reads of the head.
///
/// A record that lands while the screens are written moves the head, and the capture is
/// refused as one to try again; the insert refuses a head that moved after it the same way.
pub(crate) fn capture_boundary(mux: &Mux) -> anyhow::Result<CapturedCheckpoint> {
    mux.flush_terminal_journal()?;
    let head_before = mux.session_journal_head()?;
    mux.output_store.write_now(mux);
    let head_after = mux.session_journal_head()?;
    anyhow::ensure!(head_before == head_after, "session journal changed during checkpoint capture");
    Ok(CapturedCheckpoint {
        source_sequence: head_after,
        state: boundary_state(),
        blobs: Vec::new(),
    })
}

/// The session's state now, for a restore preview of a boundary row: a full capture (the one
/// a client's own checkpoint stores), tried again while the session changes under it.
pub(crate) fn built_state(mux: &Mux) -> anyhow::Result<CapturedCheckpoint> {
    let mut attempt = 0usize;
    loop {
        attempt = attempt.saturating_add(1);
        match super::capture(mux) {
            Ok(built) => return Ok(built),
            Err(error)
                if super::capture_error_is_retryable(&error)
                    && attempt < MAX_CHECKPOINT_CAPTURE_ATTEMPTS =>
            {
                std::thread::yield_now();
            }
            Err(error) => {
                // The whole reason reaches the client: a session past the terminal limit has
                // no preview, and the caller should read that and not "operation failed".
                return Err(anyhow::Error::new(RestorePreviewRefused::new(format!(
                    "the session's state could not be built for this preview: {error:#}"
                ))));
            }
        }
    }
}

/// A restore preview this daemon does not give, with the reason and what to do. Its text is
/// the answer's reason as it is (`server/journal_stream.rs`, `journal_extension_error`).
#[derive(Debug)]
pub(crate) struct RestorePreviewRefused {
    message: String,
}

impl RestorePreviewRefused {
    fn new(message: String) -> Self {
        Self { message }
    }
}

impl std::fmt::Display for RestorePreviewRefused {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(&self.message)
    }
}

impl std::error::Error for RestorePreviewRefused {}

/// The refusal of a checkpoint whose version this build does not read as a stored state.
/// The build from before boundary rows said only "unsupported checkpoint reducer version N".
pub(super) fn unreadable_version(checkpoint: &JournalCheckpoint) -> anyhow::Error {
    anyhow::Error::new(RestorePreviewRefused::new(format!(
        "checkpoint {} has reducer version {}, and this cmux reads versions \
         {JOURNAL_REDUCER_VERSION} and {JOURNAL_BOUNDARY_VERSION}: a newer cmux wrote it. \
         Preview it with that cmux, or make a checkpoint with this one \
         (session.journal.checkpoint.create) and preview that",
        checkpoint.checkpoint_id, checkpoint.reducer_version
    )))
}
