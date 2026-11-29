//! Activity: what other machines did here, one JSON line each
//! (docs/multi-machine-sessions.md, "Audit and revoke").
//!
//! Append only, 0600, never content: who, what, the target and the decision.
//! Bounded: at [`ROTATE_AT`] the file becomes `<name>.1.jsonl` (one previous
//! file kept), so a peer repeating refused requests cannot fill the disk.
//! Phones are not logged here; their lanes keep their own records.

use std::io::Write;
use std::path::PathBuf;
use std::sync::Mutex;

use serde::Serialize;

/// One request a machine made here.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Entry {
    /// Epoch milliseconds.
    pub at_ms: i64,
    /// The peer's device id (backend-stamped) and its name as it gave it at `auth`.
    pub peer: String,
    pub kind: &'static str,
    /// `in`: the peer asked this Mac; `out`: this Mac asked the peer.
    pub direction: &'static str,
    /// The link service (`machine`, `daemon`, `install`, ...).
    pub service: String,
    /// `allowed`, or the refusal code (`not_granted`, `not_offered`, `revoked`, `unpaired`).
    pub decision: String,
    /// What it touched, when the service names one (a bundle id and sha256, a workspace id).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub target: Option<String>,
}

/// Where entries go.
#[derive(Debug)]
pub struct Activity {
    path: Option<PathBuf>,
    /// The size at which the file rotates.
    rotate_at: u64,
    /// Kept in memory as well, newest last, for tests and `machine activity`.
    recent: Mutex<Vec<Entry>>,
}

/// How many entries stay in memory.
const RECENT: usize = 512;
/// The file's size bound before it rotates (two files, so twice this on disk).
pub const ROTATE_AT: u64 = 4 * 1024 * 1024;

impl Activity {
    /// Kept in memory only (tests, unsupervised hostd).
    pub fn memory() -> Self {
        Self { path: None, rotate_at: ROTATE_AT, recent: Mutex::default() }
    }

    /// Appended to `path` as well.
    pub fn file(path: PathBuf) -> Self {
        Self { path: Some(path), rotate_at: ROTATE_AT, recent: Mutex::default() }
    }

    /// The same, rotating at `bytes` (tests).
    pub fn rotating_at(mut self, bytes: u64) -> Self {
        self.rotate_at = bytes;
        self
    }

    pub fn record(&self, entry: Entry) {
        // One lock over the size check, rotation and write, so two requests at
        // once never both rotate or write into a file another just moved.
        let mut recent = self.recent.lock().expect("activity");
        if let Some(path) = &self.path
            && let Err(error) = append(path, &entry, self.rotate_at)
        {
            tracing::warn!(path = %path.display(), %error, "could not write machine activity");
        }
        recent.push(entry);
        let excess = recent.len().saturating_sub(RECENT);
        recent.drain(..excess);
    }

    pub fn recent(&self) -> Vec<Entry> {
        self.recent.lock().expect("activity").clone()
    }
}

/// Appends `entry` as one JSON line to `path` (0600), first moving a file of `rotate_at` bytes or
/// more to `<name>.1.jsonl`: never more than the file and one previous on disk. Also the
/// `phone-frames` log's writer (`phone_frames.rs`).
pub(crate) fn append<T: Serialize>(path: &std::path::Path, entry: &T, rotate_at: u64) -> std::io::Result<()> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    if std::fs::metadata(path).is_ok_and(|meta| meta.len() >= rotate_at) {
        std::fs::rename(path, path.with_extension("1.jsonl"))?;
    }
    let mut options = std::fs::OpenOptions::new();
    options.create(true).append(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let mut file = options.open(path)?;
    let mut line = serde_json::to_vec(entry).map_err(std::io::Error::other)?;
    line.push(b'\n');
    file.write_all(&line)
}

pub fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
        .unwrap_or_default()
}

#[cfg(test)]
#[path = "activity_tests.rs"]
mod tests;
