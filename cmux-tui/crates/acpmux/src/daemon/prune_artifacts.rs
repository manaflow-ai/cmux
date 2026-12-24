//! Prunes stale auxiliary files inside an acpmux home:
//! - Unlocked `acpmux.bg-*.lock` files (and any dead sibling/orphaned `acpmux.bg-*.sock`) left
//!   behind after binary updates or crashed task supervisors (`bg_supervisor.rs`).
//! - Expired or excess `ssh-ls-cache/*` files (`cli/ls_ssh.rs`).

use std::collections::HashSet;
use std::io::ErrorKind;
use std::os::unix::fs::FileTypeExt;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use cmux_file_lock::{FileLock, Kind, LockError};
use serde_json::{Value, json};

/// How long an unlocked `acpmux.bg-*.lock` or orphaned `acpmux.bg-*.sock` must sit unmodified
/// before pruning removes it.
pub(crate) const BG_STALE_AFTER: Duration = Duration::from_secs(10 * 60);
/// Per-pass cap on `ssh-ls-cache` removals so a large backlog drains smoothly without stalling.
pub(crate) const MAX_SSH_CACHE_REMOVALS: usize = 4_096;
/// Per-pass cap on `acpmux.bg-*` entries scanned in one home.
const MAX_BG_ENTRIES: usize = 2_048;

const BG_PREFIX: &str = "acpmux.bg-";

/// Stale auxiliary files found and removed in one acpmux home.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct HomeArtifacts {
    pub home: PathBuf,
    pub bg_locks_stale: usize,
    pub bg_locks_removed: usize,
    pub bg_socks_stale: usize,
    pub bg_socks_removed: usize,
    pub ssh_cache_stale: usize,
    pub ssh_cache_removed: usize,
}

impl HomeArtifacts {
    pub(crate) fn any_stale(&self) -> bool {
        self.bg_locks_stale > 0 || self.bg_socks_stale > 0 || self.ssh_cache_stale > 0
    }

    pub(crate) fn any_removed(&self) -> bool {
        self.bg_locks_removed > 0 || self.bg_socks_removed > 0 || self.ssh_cache_removed > 0
    }

    pub(crate) fn log_line(&self) -> String {
        format!(
            "pruned stale acpmux home artifacts: home {} bg_locks={} bg_socks={} ssh_ls_cache={}",
            self.home.display(),
            self.bg_locks_removed,
            self.bg_socks_removed,
            self.ssh_cache_removed
        )
    }

    pub(crate) fn line(&self, applied: bool) -> String {
        let verb = if applied { "pruned" } else { "would prune" };
        let (locks, socks, cache) = if applied {
            (self.bg_locks_removed, self.bg_socks_removed, self.ssh_cache_removed)
        } else {
            (self.bg_locks_stale, self.bg_socks_stale, self.ssh_cache_stale)
        };
        format!(
            "{verb} {} artifacts: {locks} bg lock(s), {socks} bg socket(s), {cache} ssh-ls-cache file(s)",
            self.home.display()
        )
    }

    pub(crate) fn json(&self) -> Value {
        json!({
            "home": self.home,
            "bgLocksStale": self.bg_locks_stale,
            "bgLocksRemoved": self.bg_locks_removed,
            "bgSocketsStale": self.bg_socks_stale,
            "bgSocketsRemoved": self.bg_socks_removed,
            "sshLsCacheStale": self.ssh_cache_stale,
            "sshLsCacheRemoved": self.ssh_cache_removed,
        })
    }
}

fn is_socket(path: &Path) -> bool {
    crate::home_fs::symlink_metadata(path).is_ok_and(|m| m.file_type().is_socket())
}

fn modified_older_than(meta: &std::fs::Metadata, now: SystemTime, min_age: Duration) -> bool {
    meta.modified().ok().and_then(|t| now.duration_since(t).ok()).is_some_and(|age| age >= min_age)
}

fn dead_socket(path: &Path) -> bool {
    // bounded: this is a local AF_UNIX probe used only to distinguish a live listener from a stale inode.
    match std::os::unix::net::UnixStream::connect(path) {
        Ok(_) => false,
        Err(e) => matches!(e.kind(), ErrorKind::ConnectionRefused | ErrorKind::NotFound),
    }
}

/// Scans `home` for stale unlocked `acpmux.bg-*.lock`, dead `acpmux.bg-*.sock`, and expired or
/// excess `ssh-ls-cache/*` files. With `apply`, removes them safely under their file locks.
pub(crate) fn prune_home(
    home: &Path,
    now: SystemTime,
    bg_stale_after: Duration,
    apply: bool,
) -> HomeArtifacts {
    let mut out = HomeArtifacts { home: home.to_owned(), ..Default::default() };
    prune_bg_files(home, now, bg_stale_after, apply, &mut out);
    let cache = crate::ls_ssh::prune_cache_dir(
        &home.join(crate::ls_ssh::CACHE_DIR),
        now,
        crate::ls_ssh::CACHE_PRUNE_AFTER,
        crate::ls_ssh::MAX_CACHE_FILES,
        MAX_SSH_CACHE_REMOVALS,
        apply,
    );
    out.ssh_cache_stale = cache.stale;
    out.ssh_cache_removed = cache.removed;
    out
}

fn prune_bg_files(
    home: &Path,
    now: SystemTime,
    stale_after: Duration,
    apply: bool,
    out: &mut HomeArtifacts,
) {
    let Ok(entries) = std::fs::read_dir(home) else {
        return;
    };
    let mut locks: Vec<(String, PathBuf)> = Vec::new();
    let mut socks: Vec<(String, PathBuf)> = Vec::new();
    let mut seen = 0usize;
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        if !name_str.starts_with(BG_PREFIX) {
            continue;
        }
        seen += 1;
        if seen > MAX_BG_ENTRIES {
            break;
        }
        if let Some(stem) = name_str.strip_suffix(".lock") {
            locks.push((stem.to_owned(), entry.path()));
        } else if let Some(stem) = name_str.strip_suffix(".sock") {
            socks.push((stem.to_owned(), entry.path()));
        }
    }

    let mut handled_socks = HashSet::with_capacity(locks.len());
    for (stem, lock_path) in locks {
        handled_socks.insert(stem.clone());
        let Ok(meta) = crate::home_fs::symlink_metadata(&lock_path) else {
            continue;
        };
        if !meta.is_file() || !modified_older_than(&meta, now, stale_after) {
            continue;
        }
        let Ok(file) = crate::home_fs::OpenOptions::new().read(true).open(&lock_path) else {
            continue;
        };
        let _held = match FileLock::try_take(file, Kind::Exclusive) {
            Ok(held) => held,
            Err(LockError::Busy(_)) | Err(LockError::Io(_)) => continue,
        };
        // Re-check age after acquiring the lock so a supervisor starting right before is untouched.
        let Ok(meta_again) = crate::home_fs::symlink_metadata(&lock_path) else {
            continue;
        };
        if !meta_again.is_file() || !modified_older_than(&meta_again, now, stale_after) {
            continue;
        }
        let sock_path = home.join(format!("{stem}.sock"));
        let has_sock = is_socket(&sock_path);
        out.bg_locks_stale += 1;
        if has_sock {
            out.bg_socks_stale += 1;
        }
        if apply {
            if has_sock && crate::home_fs::remove_file(&sock_path).is_ok() {
                out.bg_socks_removed += 1;
            }
            if crate::home_fs::remove_file(&lock_path).is_ok() {
                out.bg_locks_removed += 1;
            }
        }
    }

    // Orphaned `acpmux.bg-*.sock` with no corresponding `.lock` file.
    for (stem, sock_path) in socks {
        if handled_socks.contains(&stem) {
            continue;
        }
        let Ok(meta) = crate::home_fs::symlink_metadata(&sock_path) else {
            continue;
        };
        if !meta.file_type().is_socket() || !modified_older_than(&meta, now, stale_after) {
            continue;
        }
        if !dead_socket(&sock_path) {
            continue;
        }
        out.bg_socks_stale += 1;
        if apply && crate::home_fs::remove_file(&sock_path).is_ok() {
            out.bg_socks_removed += 1;
        }
    }
}
