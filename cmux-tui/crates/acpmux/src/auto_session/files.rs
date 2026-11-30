//! The chat's folder kept equal on the laptop and on the Cloud machine that holds the chat, in
//! both directions, while it is held there (Leo, 2026-11-27: "you mark as autocloud, it starts
//! instantly and works like dropbox to sync your thing"; "all we need obv is storage reliable
//! sync SO MAKE IT RELIABLE AND FAST").
//!
//! The snapshot ([`super::export`]) moves the folder once, at a move. After it, this keeps the
//! working tree level file by file, so an edit on either side is on the other within a second or
//! two, and a handback finds the laptop's folder as the machine left it.
//!
//! - [`engine`]: one round on RFD 0140's three-tree rule (`cmux_sync::two_way`): the laptop's
//!   folder, the machine's and the tree both last agreed on (kept beside the chat's record, so a
//!   restart does not forget it). Each side gets only what the other changed. Two edits of one
//!   file keep both: the machine's at the path, the laptop's as `NAME.cmux-sync-conflict` on both
//!   sides; an edit beats a delete. Nothing a person wrote is replaced unseen: a file that moved
//!   under the round is left for the next one, and a side that suddenly looks wiped is refused.
//! - [`local`]: the laptop's folder: what is in it (git's own list, secrets left behind, a stat
//!   cache so a scan hashes only what changed), and writing into it without following links.
//! - [`remote`]: the machine's folder through [`remote::Remote`]: the Cloud machine's file API
//!   and a shell on it (`cmux_cloud_api::machine_io`), signed in as the owner. One exec lists and
//!   hashes what changed, one waits for a change (`inotifywait`, else a cheap poll) and answers
//!   the moment there is one, one applies a round's writes: a quiet chat costs one held request
//!   every 20 s, an edit a few round trips.
//! - [`task`]: the loop of one chat: it wakes on the laptop's own watcher, on the machine's
//!   answer, or on a slow safety timer, and runs rounds until the chat leaves the machine.
//!
//! Only the working tree moves here. Commits, the index and the chat's own log stay with the
//! snapshot and the events.

pub(crate) mod engine;
pub(crate) mod local;
pub(crate) mod remote;
pub(crate) mod task;

#[cfg(all(test, acpmux_tests_rest, unix))]
#[path = "files/engine_tests.rs"]
mod engine_tests;

use std::path::PathBuf;
use std::sync::Arc;

use crate::hub::Hub;

/// The largest file that is synced. A larger one stays where it is, on both sides.
pub const MAX_FILE_BYTES: u64 = 16 << 20;

/// The most files of one folder. Past it the folder is not synced (the snapshot still moves it).
pub const MAX_FILES: usize = 50_000;

/// A file in a tree is its content's SHA-256 in hex, and `x` after it when it is executable: a
/// change of the mode is a change of the file.
pub(crate) fn file_key(sha: &str, executable: bool) -> String {
    if executable { format!("{sha}x") } else { sha.to_owned() }
}

/// The content hash of a [`file_key`].
pub(crate) fn sha_of(key: &str) -> &str {
    key.strip_suffix('x').unwrap_or(key)
}

/// The mode a [`file_key`] asks for.
pub(crate) fn is_executable(key: &str) -> bool {
    key.ends_with('x')
}

/// What one chat's sync is told.
#[derive(Clone)]
pub struct Job {
    pub hub: Arc<Hub>,
    pub chat: String,
    /// The Cloud machine that holds the chat.
    pub machine: String,
    /// The chat's folder here (the top of its checkout).
    pub root: PathBuf,
    /// Where the tree both sides last agreed on is kept.
    pub state: Option<PathBuf>,
}

/// A running chat sync. Dropping it ends the sync.
pub struct Running(pub(crate) tokio::task::JoinHandle<()>);

impl Drop for Running {
    fn drop(&mut self) {
        self.0.abort();
    }
}

/// Starts the sync of one chat on the machine that holds it. Implemented by the laptop, which
/// has the owner's sign-in the machine's file API needs.
pub trait Starter: Send + Sync {
    fn start(&self, job: Job) -> Running;
}
