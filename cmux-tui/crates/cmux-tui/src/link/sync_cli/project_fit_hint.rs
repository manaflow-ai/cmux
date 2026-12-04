//! What the last whole listing of a folder left on this Mac ([`super::fit`]), kept so the next
//! listing never walks those folders, and one walk of a folder at a time.
//!
//! A folder holding 111 checkouts walked 10 to 13 million entries and sorted them twice, only to
//! keep 3.6 million: 5 to 10 minutes per Cloud chat, every tool in the chat waiting on it, and two
//! chats started together walking side by side for over an hour (2026-12-03, 2026-12-04).
//!
//! A hint is only a head start: a listing still past the budget leaves more ([`super::fit`]), one
//! whose hinted folders would all have fitted forgets the hint, and a hint goes unused
//! [`MOST_AGE`] after the walk that made it. [`prewarm`] walks a folder whole and fits it afresh
//! while the person types, so the Send finds a fresh hint.

use std::fs::File;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use super::fit;

/// Set to `0` to list every folder whole, never from a hint.
pub(super) const ENV: &str = "CMUX_PROJECTION_FIT_HINT";

/// A hint older than this is not used: what it says of folders it keeps the listing from walking
/// goes stale (a checkout removed stays left on the Mac until then).
const MOST_AGE: Duration = Duration::from_secs(7 * 24 * 60 * 60);

/// [`prewarm`] walks a folder afresh once its hint is this old.
const REWALK_AFTER: Duration = Duration::from_secs(24 * 60 * 60);

const VERSION: u32 = 1;

/// One folder a listing left on this Mac: its path from the top, its files and links, and the
/// manifest bytes leaving it saved.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(super) struct Folder {
    pub path: String,
    pub entries: u64,
    pub bytes: u64,
}

#[derive(Serialize, Deserialize)]
struct Saved {
    version: u32,
    folder: String,
    budget: u64,
    /// When the walk that chose these folders ran.
    walked_at_ms: u64,
    folders: Vec<Folder>,
}

/// Where hints live: one small JSON file per listed folder, and its walk lock.
#[derive(Clone, Debug)]
pub(super) struct Store {
    dir: PathBuf,
}

impl Store {
    /// This Mac's store, unless [`ENV`] turned hints off.
    pub(super) fn user() -> Option<Self> {
        if matches!(std::env::var(ENV).ok().as_deref(), Some("0" | "false")) {
            return None;
        }
        super::registry::servers_dir().ok().map(|dir| Self { dir: dir.join("fit-hints") })
    }

    #[cfg(test)]
    pub(super) fn at(dir: &Path) -> Self {
        Self { dir: dir.to_path_buf() }
    }

    fn stem(&self, folder: &Path) -> PathBuf {
        let mut hash = 0xcbf2_9ce4_8422_2325_u64;
        for &byte in folder.as_os_str().as_encoded_bytes() {
            hash = (hash ^ u64::from(byte)).wrapping_mul(0x0100_0000_01b3);
        }
        self.dir.join(format!("{hash:016x}"))
    }

    fn path(&self, folder: &Path) -> PathBuf {
        self.stem(folder).with_extension("json")
    }

    fn read(&self, folder: &Path, budget: u64) -> Option<Saved> {
        let bytes = std::fs::read(self.path(folder)).ok()?;
        let saved = serde_json::from_slice::<Saved>(&bytes).ok()?;
        (saved.version == VERSION
            && saved.folder == folder.to_string_lossy()
            && saved.budget == budget)
            .then_some(saved)
    }

    /// The folders the last listing of `folder` under `budget` left on this Mac that may still be
    /// left: still a real folder there (not a link), never a head's ([`fit::may_leave`]).
    pub(super) fn load(&self, folder: &Path, budget: u64) -> Vec<Folder> {
        let Some(saved) = self.read(folder, budget) else {
            return Vec::new();
        };
        if age(&saved) > MOST_AGE {
            return Vec::new();
        }
        saved
            .folders
            .into_iter()
            .filter(|left| {
                !left.path.is_empty()
                    && left
                        .path
                        .split('/')
                        .all(|part| !part.is_empty() && part != "." && part != "..")
                    && fit::may_leave(&left.path)
                    && std::fs::symlink_metadata(folder.join(&left.path))
                        .is_ok_and(|meta| meta.is_dir())
            })
            .collect()
    }

    /// Whether `folder` has a hint under `budget` walked within `within`.
    fn walked_within(&self, folder: &Path, budget: u64, within: Duration) -> bool {
        self.read(folder, budget).is_some_and(|saved| age(&saved) <= within)
    }

    /// Remembers what a walk of `folder` left: none, for a folder a machine takes whole, so a
    /// [`prewarm`] does not walk it again until [`REWALK_AFTER`].
    pub(super) fn save(&self, folder: &Path, budget: u64, folders: &[Folder]) {
        let saved = Saved {
            version: VERSION,
            folder: folder.to_string_lossy().into_owned(),
            budget,
            walked_at_ms: now_ms(),
            folders: folders.to_vec(),
        };
        let path = self.path(folder);
        let result = (|| -> std::io::Result<()> {
            std::fs::create_dir_all(&self.dir)?;
            let body = serde_json::to_vec(&saved).map_err(std::io::Error::other)?;
            let staged = path.with_extension(format!("json.{}", std::process::id()));
            std::fs::write(&staged, body)?;
            std::fs::rename(&staged, &path)
        })();
        if let Err(error) = result {
            eprintln!("cmux link project: what stayed on the Mac is not remembered: {error}");
        }
    }

    pub(super) fn forget(&self, folder: &Path) {
        let _ = std::fs::remove_file(self.path(folder));
    }

    fn lock_file(&self, folder: &Path) -> Option<File> {
        std::fs::create_dir_all(&self.dir).ok()?;
        std::fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .write(true)
            .open(self.stem(folder).with_extension("lock"))
            .ok()
    }

    /// Holds `folder`'s walk lock, waiting for a walk of it already out (another chat's, or a
    /// [`prewarm`]), so the walk that follows starts from that one's hint. None when the lock
    /// cannot be had: the walk goes on unlocked.
    pub(super) fn walk_lock(&self, folder: &Path) -> Option<File> {
        let file = self.lock_file(folder)?;
        file.lock().ok()?;
        Some(file)
    }

    /// `folder`'s walk lock if no walk of it is out now.
    fn try_walk_lock(&self, folder: &Path) -> Option<File> {
        let file = self.lock_file(folder)?;
        file.try_lock().ok()?;
        Some(file)
    }
}

fn age(saved: &Saved) -> Duration {
    Duration::from_millis(now_ms().saturating_sub(saved.walked_at_ms))
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |since| u64::try_from(since.as_millis()).unwrap_or(u64::MAX))
}

/// `cmux link project prewarm FOLDER`: walks `FOLDER` whole and fits it afresh, so the next Cloud
/// chat started in it walks only what a machine takes. Run while the person types in a Cloud
/// composer; it gives way to a walk already out, and does nothing for a folder walked in the last
/// [`REWALK_AFTER`].
pub(super) fn prewarm(args: &[String]) -> anyhow::Result<Value> {
    let [folder] = args else {
        anyhow::bail!("usage: cmux link project prewarm FOLDER");
    };
    let folder = std::fs::canonicalize(folder)?;
    anyhow::ensure!(folder.is_dir(), "{} is not a folder", folder.display());
    let Some(store) = Store::user().filter(|_| super::enabled()) else {
        return Ok(json!({"ok": true, "warm": "off"}));
    };
    if too_broad(&folder) {
        return Ok(json!({"ok": true, "warm": "too_broad"}));
    }
    // A repository lists from git, never from a hint.
    if super::super::local::GitDirs::of(&folder)?.is_some() {
        return Ok(json!({"ok": true, "warm": "repository"}));
    }
    prewarm_with(&store, &folder, fit::budget(), REWALK_AFTER)
}

pub(super) fn prewarm_with(
    store: &Store,
    folder: &Path,
    budget: u64,
    rewalk_after: Duration,
) -> anyhow::Result<Value> {
    if store.walked_within(folder, budget, rewalk_after) {
        return Ok(json!({"ok": true, "warm": "fresh"}));
    }
    // A walk of it is out: that one leaves the hint.
    let Some(lock) = store.try_walk_lock(folder) else {
        return Ok(json!({"ok": true, "warm": "busy"}));
    };
    drop(lock);
    let started = std::time::Instant::now();
    let built = super::build::build_fresh(folder, budget, store)?;
    Ok(json!({
        "ok": true,
        "warm": "walked",
        "entries": built.entries,
        "left": store.load(folder, budget).len(),
        "ms": u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX),
    }))
}

/// The home folder or one above it: a chat never projects it, and a walk of it reads everything.
fn too_broad(folder: &Path) -> bool {
    let Some(home) = std::env::var_os("HOME").map(PathBuf::from) else {
        return folder.parent().is_none();
    };
    let home = std::fs::canonicalize(&home).unwrap_or(home);
    home.starts_with(folder)
}

#[cfg(test)]
#[path = "project_fit_hint_tests.rs"]
mod tests;
