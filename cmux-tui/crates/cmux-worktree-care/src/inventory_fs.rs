//! Filesystem scanning and reflog tail-reading helpers for [`crate::inventory`].

use std::collections::HashSet;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use crate::git;
use crate::inventory::Guarded;

#[cfg(not(target_os = "linux"))]
use std::time::UNIX_EPOCH;

/// The most entries of a private git folder whose times are read.
const MAX_GIT_DIR_ENTRIES: usize = 2000;

/// Panic-free deadline helper (`Instant::now() + duration` without unchecked `+`).
#[inline]
pub(crate) fn deadline_after(duration: Duration) -> Instant {
    Instant::now().checked_add(duration).unwrap_or_else(Instant::now)
}

/// Reads up to `buf.len()` bytes from `path` into a caller-owned stack buffer
/// (no heap allocation, avoids a trailing EOF `read(2)` when the file fits).
pub(crate) fn read_small_file_stack(path: &Path, buf: &mut [u8]) -> Option<usize> {
    let mut file = std::fs::File::open(path).ok()?;
    let mut n = 0usize;
    while n < buf.len() {
        let rest = buf.get_mut(n..)?;
        match file.read(rest) {
            Ok(0) => break,
            Ok(k) => {
                n = n.saturating_add(k);
                if k < rest.len() {
                    break;
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => return None,
        }
    }
    Some(n)
}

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
        visited = visited.saturating_add(1);
        let path = root.join(entry.trim_end_matches('/'));
        let Ok(meta) = std::fs::symlink_metadata(&path) else { continue };
        if meta.is_dir() {
            dir_stack.push(path);
        } else {
            total = total.saturating_add(meta.len());
        }
    }
    #[cfg(target_os = "linux")]
    {
        use std::ffi::{CStr, OsStr};
        use std::os::unix::ffi::OsStrExt;
        while let Some(dir) = dir_stack.pop() {
            if Instant::now() >= deadline {
                return (u64::MAX, nested);
            }
            let Some(raw_dir) = crate::disk::open_dir_linux(&dir) else { continue };
            // SAFETY: `raw_dir.0` is a valid open `DIR*`.
            let dirfd = unsafe { libc::dirfd(raw_dir.0) };
            if dirfd < 0 {
                continue;
            }
            loop {
                if (visited & 255) == 0 && Instant::now() >= deadline {
                    return (u64::MAX, nested);
                }
                // SAFETY: `raw_dir.0` is exclusively owned by this thread.
                let ent = unsafe { libc::readdir(raw_dir.0) };
                if ent.is_null() {
                    break;
                }
                // SAFETY: `ent` is non-null and `d_name` is NUL-terminated.
                let name_ptr = unsafe { (*ent).d_name.as_ptr() };
                let name_bytes = unsafe { CStr::from_ptr(name_ptr).to_bytes() };
                if name_bytes == b"." || name_bytes == b".." {
                    continue;
                }
                visited = visited.saturating_add(1);
                // SAFETY: `ent` is non-null.
                let d_type = unsafe { (*ent).d_type };
                if nested.is_none() && name_bytes == b".git" {
                    let exists = if matches!(d_type, libc::DT_REG | libc::DT_DIR) {
                        true
                    } else {
                        let mut st = std::mem::MaybeUninit::<libc::stat>::uninit();
                        // Follow symlink (`flags = 0`) to match `dir.join(".git").exists()`.
                        // SAFETY: `dirfd` is open and `name_ptr` is NUL-terminated.
                        unsafe { libc::fstatat(dirfd, name_ptr, st.as_mut_ptr(), 0) == 0 }
                    };
                    if exists {
                        nested = dir.strip_prefix(root).ok().map(|p| p.display().to_string());
                    }
                }
                if d_type == libc::DT_DIR {
                    dir_stack.push(dir.join(OsStr::from_bytes(name_bytes)));
                    continue;
                }
                let mut st = std::mem::MaybeUninit::<libc::stat>::uninit();
                // SAFETY: `dirfd` is open, `name_ptr` is NUL-terminated, `st` written on 0.
                if unsafe {
                    libc::fstatat(dirfd, name_ptr, st.as_mut_ptr(), libc::AT_SYMLINK_NOFOLLOW)
                } != 0
                {
                    continue;
                }
                // SAFETY: `fstatat` returned 0, so `st` is initialized.
                let st = unsafe { st.assume_init() };
                if (st.st_mode & libc::S_IFMT) == libc::S_IFDIR {
                    dir_stack.push(dir.join(OsStr::from_bytes(name_bytes)));
                } else {
                    total = total.saturating_add(u64::try_from(st.st_size).unwrap_or(0));
                }
            }
        }
    }
    #[cfg(not(target_os = "linux"))]
    {
        while let Some(dir) = dir_stack.pop() {
            if Instant::now() >= deadline {
                return (u64::MAX, nested);
            }
            let Ok(children) = std::fs::read_dir(&dir) else { continue };
            for child in children.flatten() {
                if (visited & 255) == 0 && Instant::now() >= deadline {
                    return (u64::MAX, nested);
                }
                visited = visited.saturating_add(1);
                let Ok(ft) = child.file_type() else { continue };
                if nested.is_none()
                    && child.file_name() == ".git"
                    && (ft.is_file() || ft.is_dir() || dir.join(".git").exists())
                {
                    nested = dir.strip_prefix(root).ok().map(|p| p.display().to_string());
                }
                if ft.is_dir() {
                    dir_stack.push(child.path());
                } else if let Ok(meta) = child.metadata() {
                    total = total.saturating_add(meta.len());
                }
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
    let mut newest = 0u64;
    let mut read = 0usize;
    #[cfg(target_os = "linux")]
    {
        use std::ffi::{CStr, OsStr};
        use std::os::unix::ffi::OsStrExt;
        let mut stack = vec![(git_dir.to_path_buf(), true)];
        while let Some((dir, is_root)) = stack.pop() {
            let Some(raw_dir) = crate::disk::open_dir_linux(&dir) else { continue };
            // SAFETY: `raw_dir.0` is a valid open `DIR*`.
            let dirfd = unsafe { libc::dirfd(raw_dir.0) };
            if dirfd < 0 {
                continue;
            }
            loop {
                // SAFETY: `raw_dir.0` is exclusively owned by this thread.
                let ent = unsafe { libc::readdir(raw_dir.0) };
                if ent.is_null() {
                    break;
                }
                // SAFETY: `ent` is non-null and `d_name` is NUL-terminated.
                let name_ptr = unsafe { (*ent).d_name.as_ptr() };
                let name_bytes = unsafe { CStr::from_ptr(name_ptr).to_bytes() };
                if name_bytes == b"." || name_bytes == b".." {
                    continue;
                }
                read = read.saturating_add(1);
                if read > MAX_GIT_DIR_ENTRIES {
                    return newest;
                }
                // SAFETY: `ent` is non-null.
                let d_type = unsafe { (*ent).d_type };
                if d_type == libc::DT_DIR {
                    if !(is_root && name_bytes == b"logs") {
                        stack.push((dir.join(OsStr::from_bytes(name_bytes)), false));
                    }
                    continue;
                }
                if matches!(
                    d_type,
                    libc::DT_LNK | libc::DT_SOCK | libc::DT_FIFO | libc::DT_BLK | libc::DT_CHR
                ) {
                    continue;
                }
                let mut st = std::mem::MaybeUninit::<libc::stat>::uninit();
                // SAFETY: `dirfd` is open, `name_ptr` is NUL-terminated, `st` written on 0.
                if unsafe {
                    libc::fstatat(dirfd, name_ptr, st.as_mut_ptr(), libc::AT_SYMLINK_NOFOLLOW)
                } != 0
                {
                    continue;
                }
                // SAFETY: `fstatat` returned 0, so `st` is initialized.
                let st = unsafe { st.assume_init() };
                let ftype = st.st_mode & libc::S_IFMT;
                if ftype == libc::S_IFDIR {
                    if !(is_root && name_bytes == b"logs") {
                        stack.push((dir.join(OsStr::from_bytes(name_bytes)), false));
                    }
                } else if ftype == libc::S_IFREG
                    && let Some(ms) = crate::disk::stat_mtime_ms(&st)
                {
                    newest = newest.max(ms);
                }
            }
        }
    }
    #[cfg(not(target_os = "linux"))]
    {
        let mut stack = vec![(git_dir.to_path_buf(), true)];
        while let Some((dir, is_root)) = stack.pop() {
            let Ok(entries) = std::fs::read_dir(&dir) else { continue };
            for entry in entries.flatten() {
                read = read.saturating_add(1);
                if read > MAX_GIT_DIR_ENTRIES {
                    return newest;
                }
                let Ok(kind) = entry.file_type() else { continue };
                if kind.is_dir() {
                    if !(is_root && entry.file_name() == "logs") {
                        stack.push((entry.path(), false));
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
    }
    newest
}

/// The time, in milliseconds, of the last entry of a reflog.
pub(crate) fn reflog_time(path: &Path) -> Option<u64> {
    const TAIL_BYTES: usize = 4096;
    const TAIL_BYTES_U64: u64 = TAIL_BYTES as u64;
    let mut file = std::fs::File::open(path).ok()?;
    let len = file.metadata().ok()?.len();
    let tail_only = len > TAIL_BYTES_U64;
    if tail_only {
        file.seek(SeekFrom::Start(len.saturating_sub(TAIL_BYTES_U64))).ok()?;
    }
    let mut stack = [0u8; TAIL_BYTES];
    let target = usize::try_from(len.min(TAIL_BYTES_U64)).unwrap_or(TAIL_BYTES);
    let mut filled = 0usize;
    while filled < target {
        let rest = stack.get_mut(filled..target)?;
        match file.read(rest) {
            Ok(0) => break,
            Ok(k) => filled = filled.saturating_add(k),
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => return None,
        }
    }
    let buf = stack.get(..filled)?;
    let slice = if tail_only {
        // Drop any partial leading line from the tail window; if no newline
        // precedes the last non-empty line, fall back to a full read.
        let trimmed_end =
            buf.iter().rposition(|&b| !b.is_ascii_whitespace()).map_or(0, |i| i.saturating_add(1));
        match buf.get(..trimmed_end)?.iter().rposition(|&b| b == b'\n') {
            Some(nl) => buf.get(nl.saturating_add(1)..trimmed_end)?,
            None => {
                drop(file);
                let text = std::fs::read_to_string(path).ok()?;
                return parse_reflog_line(text.lines().rev().find(|line| !line.trim().is_empty())?);
            }
        }
    } else {
        buf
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

/// The repositories at or one level under each of `roots`, plus those of
/// `extra` folders (session folders), each once. A folder `guarded` names,
/// and a repository whose git folder or main checkout it names, is skipped
/// before any git runs there: a session someone once ran on the Desktop is
/// no reason to read the Desktop at every daemon start.
pub fn repositories(roots: &[PathBuf], extra: &[PathBuf], guarded: &Guarded) -> Vec<PathBuf> {
    let mut candidates: Vec<(PathBuf, bool)> = Vec::new();
    for root in roots {
        candidates.push((root.clone(), false));
        if let Ok(entries) = std::fs::read_dir(root) {
            let mut children: Vec<(PathBuf, bool)> = entries
                .flatten()
                .filter_map(|e| {
                    let t = e.file_type().ok()?;
                    (t.is_dir() || t.is_symlink()).then(|| (e.path(), t.is_dir()))
                })
                .collect();
            children.sort_by(|a, b| a.0.cmp(&b.0));
            candidates.extend(children);
        }
    }
    let extra_set: HashSet<&Path> = extra.iter().map(PathBuf::as_path).collect();
    candidates.extend(extra.iter().map(|p| (p.clone(), false)));
    let mut seen: HashSet<PathBuf> = HashSet::new();
    let mut canon_parents: std::collections::HashMap<PathBuf, PathBuf> =
        std::collections::HashMap::new();
    let mut found = Vec::new();
    for (folder, known_dir) in candidates {
        // A stat raises no prompt; a git run in the folder reads inside it.
        if guarded(&folder) {
            continue;
        }
        // Inspect `<folder>/.git` once instead of probing `.exists()`, `linked_git_dir()`,
        // and `common_dir_from_files()` separately (saves 4x statx + duplicate file read).
        let dot_git = folder.join(".git");
        let dot_git_meta = std::fs::symlink_metadata(&dot_git).ok();
        let is_extra = extra_set.contains(folder.as_path());
        let common = match dot_git_meta {
            Some(ref meta) if meta.is_dir() => {
                resolve_common_from_git_dir_cached(dot_git, true, &mut canon_parents)
                    .or_else(|| common_dir_via_git(&folder, known_dir))
            }
            Some(ref meta) if meta.is_file() => {
                let Some(linked) = read_gitdir_file(&folder, &dot_git) else {
                    continue;
                };
                if guarded(&linked) {
                    continue;
                }
                resolve_common_from_git_dir_cached(linked, false, &mut canon_parents)
                    .or_else(|| common_dir_via_git(&folder, known_dir))
            }
            Some(_) => {
                // Symlink or special `.git`: preserve `.exists()` check before git fallback.
                if !dot_git.exists() && !is_extra {
                    continue;
                }
                common_dir_via_git(&folder, known_dir)
            }
            None => {
                if !is_extra {
                    continue;
                }
                common_dir_via_git(&folder, known_dir)
            }
        };
        let Some(common) = common else { continue };
        if seen.contains(&common) {
            continue;
        }
        if guarded(&common) || cmux_git::main_root(&common).is_some_and(guarded) {
            continue;
        }
        seen.insert(common.clone());
        found.push(common);
    }
    found
}

/// Canonicalizes `git_dir` using a per-scan parent-directory cache when `git_dir`
/// itself is confirmed to be a real directory (not a symlink).
fn canonicalize_dir_cached(
    dir: PathBuf,
    known_real_dir: bool,
    canon_parents: &mut std::collections::HashMap<PathBuf, PathBuf>,
) -> Option<PathBuf> {
    if let (Some(parent), Some(name)) = (dir.parent(), dir.file_name()) {
        // Only use the cached parent when `name` is a plain single component and `dir` is not a symlink.
        let is_real_dir =
            known_real_dir || std::fs::symlink_metadata(&dir).ok().is_some_and(|m| m.is_dir());
        if is_real_dir {
            if let Some(canon_parent) = canon_parents.get(parent) {
                return Some(canon_parent.join(name));
            }
            if let Ok(canon_parent) = std::fs::canonicalize(parent) {
                let out = canon_parent.join(name);
                canon_parents.insert(parent.to_path_buf(), canon_parent);
                return Some(out);
            }
        }
    }
    std::fs::canonicalize(dir).ok()
}

/// Resolves a purely `..`-only relative path (such as git's standard `../..`
/// `commondir`) against an already-canonical directory without issuing extra
/// `readlink(2)` syscalls.
fn pop_parent_refs(canonical_dir: &Path, rel: &Path) -> Option<PathBuf> {
    let mut out = canonical_dir.to_path_buf();
    let mut saw_parent = false;
    for comp in rel.components() {
        match comp {
            std::path::Component::ParentDir => {
                if !out.pop() {
                    return None;
                }
                saw_parent = true;
            }
            std::path::Component::CurDir => {}
            _ => return None,
        }
    }
    (saw_parent && !out.as_os_str().is_empty()).then_some(out)
}

/// Parses a `gitdir: <path>` file using a stack buffer (0 heap allocs for the read).
fn read_gitdir_file(folder: &Path, dot_git: &Path) -> Option<PathBuf> {
    let mut buf = [0u8; 4096];
    let n = read_small_file_stack(dot_git, &mut buf)?;
    let text = std::str::from_utf8(buf.get(..n)?).ok()?;
    let named = PathBuf::from(text.lines().next()?.strip_prefix("gitdir:")?.trim());
    Some(if named.is_absolute() { named } else { folder.join(named) })
}

/// The git folder a linked worktree's `.git` file names (`gitdir: <path>`),
/// read in the process: no git run.
pub(crate) fn linked_git_dir(folder: &Path) -> Option<PathBuf> {
    let path = folder.join(".git");
    if !std::fs::symlink_metadata(&path).ok()?.is_file() {
        return None;
    }
    read_gitdir_file(folder, &path)
}

fn resolve_common_from_git_dir(git_dir: PathBuf) -> Option<PathBuf> {
    let git_dir = std::fs::canonicalize(git_dir).ok()?;
    resolve_common_for_canonical_git_dir(git_dir)
}

fn resolve_common_from_git_dir_cached(
    git_dir: PathBuf,
    known_real_dir: bool,
    canon_parents: &mut std::collections::HashMap<PathBuf, PathBuf>,
) -> Option<PathBuf> {
    let git_dir = canonicalize_dir_cached(git_dir, known_real_dir, canon_parents)?;
    resolve_common_for_canonical_git_dir(git_dir)
}

fn resolve_common_for_canonical_git_dir(git_dir: PathBuf) -> Option<PathBuf> {
    // A linked worktree's git folder names the common one (relative to itself); the main one has
    // no such file.
    let commondir_path = git_dir.join("commondir");
    let mut buf = [0u8; 4096];
    match std::fs::File::open(&commondir_path) {
        Ok(mut file) => {
            let mut n = 0usize;
            while n < buf.len() {
                let rest = buf.get_mut(n..)?;
                match file.read(rest) {
                    Ok(0) => break,
                    Ok(k) => {
                        n = n.saturating_add(k);
                        if k < rest.len() {
                            break;
                        }
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                    Err(_) => return None,
                }
            }
            let text = std::str::from_utf8(buf.get(..n)?).ok()?;
            let named = Path::new(text.lines().next()?.trim());
            if !named.is_absolute()
                && let Some(popped) = pop_parent_refs(&git_dir, named)
            {
                return Some(popped);
            }
            let common =
                if named.is_absolute() { named.to_path_buf() } else { git_dir.join(named) };
            std::fs::canonicalize(common).ok()
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            // The common folder holds the object store; anything else is not one to guess at.
            git_dir.join("objects").is_dir().then_some(git_dir)
        }
        Err(_) => None,
    }
}

/// The common git folder of a checkout whose `.git` is a folder or a linked worktree's `.git`
/// file, read from the files git itself reads (`.git`, a `gitdir:` line, the git folder's
/// `commondir`): no process. `None` when the layout is anything else (a bare repository, a
/// `.git` that is neither), which [`common_dir`] hands to git. A fork of the daemon takes every
/// allocator lock in it, so one run of git per candidate folder of a scan stalled every thread
/// that allocated meanwhile.
pub(crate) fn common_dir_from_files(folder: &Path) -> Option<PathBuf> {
    let dot_git = folder.join(".git");
    let meta = std::fs::symlink_metadata(&dot_git).ok()?;
    let git_dir = if meta.is_dir() {
        dot_git
    } else if meta.is_file() {
        read_gitdir_file(folder, &dot_git)?
    } else {
        return None;
    };
    resolve_common_from_git_dir(git_dir)
}

fn common_dir_via_git(folder: &Path, known_dir: bool) -> Option<PathBuf> {
    if !known_dir && !folder.is_dir() {
        return None;
    }
    let out =
        git::try_line(folder, &[], &["rev-parse", "--path-format=absolute", "--git-common-dir"])?;
    std::fs::canonicalize(out).ok()
}

/// The common git folder of the repository `folder` is in.
pub(crate) fn common_dir(folder: &Path) -> Option<PathBuf> {
    if !folder.is_dir() {
        return None;
    }
    if let Some(common) = common_dir_from_files(folder) {
        return Some(common);
    }
    common_dir_via_git(folder, true)
}
