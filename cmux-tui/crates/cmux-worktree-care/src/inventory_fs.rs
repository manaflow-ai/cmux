//! Filesystem scanning and reflog tail-reading helpers for [`crate::inventory`].

use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::time::{Instant, UNIX_EPOCH};

/// The most entries of a private git folder whose times are read.
const MAX_GIT_DIR_ENTRIES: usize = 2000;

/// The bytes of `entries` (relative files or folders under `root`), and
/// the first nested repository among them.
pub(crate) fn data_bytes<'a>(
    root: &Path,
    entries: impl Iterator<Item = &'a String>,
    deadline: Instant,
) -> (u64, Option<String>) {
    let mut total = 0u64;
    let mut nested = None;
    let mut visited = 0u64;
    let mut dir_stack: Vec<PathBuf> = Vec::new();
    for entry in entries {
        if (visited & 255) == 0 && Instant::now() >= deadline {
            // Unknown is too much: refuse rather than archive blind.
            return (u64::MAX, nested);
        }
        visited += 1;
        let path = root.join(entry.trim_end_matches('/'));
        let Ok(meta) = std::fs::symlink_metadata(&path) else { continue };
        if meta.is_dir() {
            dir_stack.push(path);
        } else {
            total = total.saturating_add(meta.len());
        }
    }
    while let Some(dir) = dir_stack.pop() {
        if Instant::now() >= deadline {
            return (u64::MAX, nested);
        }
        let Ok(children) = std::fs::read_dir(&dir) else { continue };
        for child in children.flatten() {
            if (visited & 255) == 0 && Instant::now() >= deadline {
                return (u64::MAX, nested);
            }
            visited += 1;
            if nested.is_none() && child.file_name() == ".git" && dir.join(".git").exists() {
                nested = dir.strip_prefix(root).ok().map(|p| p.display().to_string());
            }
            let Ok(ft) = child.file_type() else { continue };
            if ft.is_dir() {
                dir_stack.push(child.path());
            } else if let Ok(meta) = child.metadata() {
                total = total.saturating_add(meta.len());
            }
        }
    }
    (total, nested)
}

/// The newest file anywhere in a worktree's private git folder (`HEAD`,
/// `index`, `ORIG_HEAD`, its own refs, the owner record). Files only:
/// folder times move with lock files any git run makes and removes, gc's
/// included. `logs/` is left out for the same reason (gc rewrites reflogs);
/// `logs/HEAD`'s last entry counts by its own time.
pub(crate) fn newest_file_under(git_dir: &Path) -> u64 {
    let mut newest = 0;
    let logs_dir = git_dir.join("logs");
    let mut stack = vec![git_dir.to_path_buf()];
    let mut read = 0;
    while let Some(dir) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&dir) else { continue };
        for entry in entries.flatten() {
            read += 1;
            if read > MAX_GIT_DIR_ENTRIES {
                return newest;
            }
            let Ok(kind) = entry.file_type() else { continue };
            if kind.is_dir() {
                let path = entry.path();
                if path != logs_dir {
                    stack.push(path);
                }
            } else if kind.is_file()
                && let Ok(meta) = entry.metadata()
            {
                let ms = meta
                    .modified()
                    .ok()
                    .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                    .and_then(|d| u64::try_from(d.as_millis()).ok())
                    .unwrap_or(0);
                newest = newest.max(ms);
            }
        }
    }
    newest
}

/// The time, in milliseconds, of the last entry of a reflog.
pub(crate) fn reflog_time(path: &Path) -> Option<u64> {
    const TAIL_BYTES: u64 = 4096;
    let mut file = std::fs::File::open(path).ok()?;
    let len = file.metadata().ok()?.len();
    let tail_only = len > TAIL_BYTES;
    if tail_only {
        file.seek(SeekFrom::Start(len - TAIL_BYTES)).ok()?;
    }
    let mut buf = Vec::with_capacity(len.min(TAIL_BYTES) as usize);
    file.read_to_end(&mut buf).ok()?;
    let slice = if tail_only {
        // Drop any partial leading line from the tail window; if no newline
        // precedes the last non-empty line, fall back to a full read.
        let trimmed_end = buf.iter().rposition(|&b| !b.is_ascii_whitespace()).map_or(0, |i| i + 1);
        match buf[..trimmed_end].iter().rposition(|&b| b == b'\n') {
            Some(nl) => &buf[nl + 1..trimmed_end],
            None => {
                drop(file);
                let text = std::fs::read_to_string(path).ok()?;
                return parse_reflog_line(text.lines().rev().find(|line| !line.trim().is_empty())?);
            }
        }
    } else {
        &buf[..]
    };
    let text = std::str::from_utf8(slice).ok()?;
    let line = text.lines().rev().find(|line| !line.trim().is_empty())?;
    parse_reflog_line(line)
}

fn parse_reflog_line(line: &str) -> Option<u64> {
    let (identity, _) = line.split_once('\t').unwrap_or((line, ""));
    let mut parts = identity.rsplitn(3, ' ');
    let _zone = parts.next()?;
    let seconds: u64 = parts.next()?.parse().ok()?;
    Some(seconds.saturating_mul(1000))
}
