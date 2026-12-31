//! What works in a worktree besides acpmux's own sessions, from the
//! registries those programs keep of themselves; never a process scan
//! (plans/cmux-next/pty-holder.md section 4). Today: Claude Code's session
//! registry, `<config dir>/sessions/<pid>.json` with the session's pid and
//! folder, one per running Claude Code (an agent in a terminal outside
//! acpmux included). A record whose pid no longer runs is stale. A reused
//! pid reads as running, which keeps a worktree: the safe side. A record
//! also names its session, so a worktree whose owner record
//! (`inventory::Owner`) names a running session stays wherever that
//! session's folder is.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
#[cfg(all(unix, not(target_os = "macos")))]
use std::process::Stdio;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde::Deserialize;

/// A program working in a folder.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Process {
    pub pid: u32,
    pub cwd: PathBuf,
    /// The session it runs, when its registry names one.
    pub session_id: Option<String>,
}

/// Where a pass learns what works where, read up front and again right
/// before anything goes. An error stops the pass's actions.
pub type Uses = dyn Fn() -> Result<Vec<Process>, String> + Send + Sync;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ClaudeSession {
    pid: u32,
    cwd: PathBuf,
    #[serde(default)]
    session_id: Option<String>,
}

/// The running Claude Code sessions registered under each of `config_dirs`
/// (a `CLAUDE_CONFIG_DIR`, or `~/.claude`). A folder that is absent holds
/// none; one that cannot be read is an error.
pub fn claude_sessions(config_dirs: &[PathBuf]) -> Result<Vec<Process>, String> {
    let mut found = Vec::new();
    for dir in config_dirs {
        let sessions = dir.join("sessions");
        let entries = match std::fs::read_dir(&sessions) {
            Ok(entries) => entries,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => continue,
            Err(error) => return Err(format!("{}: {error}", sessions.display())),
        };
        let (mut records, mut read) = (0usize, 0usize);
        let mut stack = [0u8; 4096];
        let mut overflow = Vec::new();
        for entry in entries.flatten() {
            let fname = entry.file_name();
            let raw = fname.as_encoded_bytes();
            if raw.len() <= 5 || !raw.ends_with(b".json") {
                continue;
            }
            records = records.saturating_add(1);
            // A record being written reads as not JSON yet; its session
            // registers again on its next update.
            let Ok(mut file) = std::fs::File::open(entry.path()) else { continue };
            let slice: &[u8] = match std::io::Read::read(&mut file, &mut stack) {
                Ok(n) if n < stack.len() => stack.get(..n).unwrap_or(&[]),
                Ok(n) => {
                    overflow.clear();
                    overflow.extend_from_slice(stack.get(..n).unwrap_or(&[]));
                    if std::io::Read::read_to_end(&mut file, &mut overflow).is_err() {
                        continue;
                    }
                    &overflow
                }
                Err(_) => continue,
            };
            let Ok(session) = serde_json::from_slice::<ClaudeSession>(slice) else { continue };
            read = read.saturating_add(1);
            if runs(session.pid) {
                found.push(Process {
                    pid: session.pid,
                    cwd: session.cwd,
                    session_id: session.session_id,
                });
            }
        }
        // None of several records reads: the format changed, and every
        // session would look gone.
        if records >= 2 && read == 0 {
            return Err(format!(
                "{}: no session record reads ({records} files)",
                sessions.display()
            ));
        }
    }
    Ok(found)
}

/// Whether `pid` names a running process (`kill(pid, 0)`; one of another
/// user's counts as running).
#[cfg(unix)]
fn runs(pid: u32) -> bool {
    let Ok(pid) = libc::pid_t::try_from(pid) else { return false };
    if pid <= 0 {
        return false;
    }
    // SAFETY: signal 0 checks for existence and delivers nothing.
    let result = unsafe { libc::kill(pid, 0) };
    result == 0 || std::io::Error::last_os_error().raw_os_error() == Some(libc::EPERM)
}

/// Windows: a registered session counts as running.
#[cfg(not(unix))]
fn runs(_pid: u32) -> bool {
    true
}

/// Whether a recorded owner's `pid` runs. Its recorded start time is not
/// compared (that reads the process table, which cmux-next never does): a
/// reused pid keeps the worktree, the safe side, as for the registry.
pub fn owner_runs(pid: u32) -> bool {
    runs(pid)
}

/// Whether `host` names this machine, by its short name (before the
/// first dot), as `wt` compares hosts.
pub fn is_this_host(host: &str) -> bool {
    #[cfg(unix)]
    {
        let target = host.split('.').next().unwrap_or_default();
        let mut buffer = [0u8; 256];
        // SAFETY: the buffer outlives the call and its length is passed.
        let result = unsafe { libc::gethostname(buffer.as_mut_ptr().cast(), buffer.len()) };
        if result != 0 {
            return true;
        }
        let end = buffer.iter().position(|&b| b == 0).unwrap_or(buffer.len());
        let short_end =
            buffer.get(..end).and_then(|name| name.iter().position(|&b| b == b'.')).unwrap_or(end);
        let here = buffer.get(..short_end).unwrap_or_default();
        here.eq_ignore_ascii_case(target.as_bytes())
    }
    #[cfg(not(unix))]
    {
        let _ = host;
        true
    }
}

/// The first program working in `folder` or below it, other than this one.
/// Both sides are compared as given and resolved through links: a registry
/// may record a real path (`/tmp` is `/private/tmp` on macOS) or a linked
/// one (a Claude Code session in `~/.cmux/worktrees/...`, which git records
/// as `~/.cmux/worktrees.noindex/...`).
pub fn inside<'a>(processes: &'a [Process], folder: &Path) -> Option<&'a Process> {
    let own = std::process::id();
    let real = crate::store::resolved(folder);
    processes.iter().find(|process| {
        process.pid != own
            && (process.cwd.starts_with(folder)
                || process.cwd.starts_with(&real)
                || crate::store::resolved(&process.cwd).starts_with(&real))
    })
}

/// How long the open-file check of one folder may take.
pub const OPEN_CHECK: Duration = Duration::from_secs(10);

/// Whether a program has a folder open, and which: see [`open_inside`].
pub type Open = dyn Fn(&Path) -> Result<Option<u32>, String> + Send + Sync;

/// A program other than this one that has `folder` open: its working folder,
/// or a file at the folder's top level (`lsof +d`, not `+D`: no walk of the
/// tree). For what no registry records (a shell, an editor, a build started
/// by hand). One bounded check of one folder right before it is removed,
/// never a machine scan (the reviewed keep row in
/// `scripts/cmux-next/process-scan-baseline.tsv`). A timeout or an error is
/// an error, so the folder stays.
#[cfg(unix)]
pub fn open_inside(folder: &Path) -> Result<Option<u32>, String> {
    open_files(folder, "+d")
}

/// PR archive moves an entire checkout, including nested working directories.
#[cfg(unix)]
pub fn open_tree(folder: &Path) -> Result<Option<u32>, String> {
    open_files(folder, "+D")
}

/// macOS: one in-process libproc read of every process (`open_files_mac`),
/// with the matching lsof gave: `+d` the folder or an entry at its top level,
/// `+D` anything under it, a lone file only itself.
#[cfg(target_os = "macos")]
fn open_files(folder: &Path, depth: &str) -> Result<Option<u32>, String> {
    let wanted = real_paths(folder);
    let tree = depth == "+D";
    let is_dir = folder.is_dir();
    let mut found = None;
    crate::open_files_mac::each_open(OPEN_CHECK, |pid, path| {
        let hit = wanted.iter().any(|want| {
            path == *want
                || (is_dir
                    && if tree {
                        path.starts_with(want)
                    } else {
                        path.parent() == Some(want.as_path())
                    })
        });
        if hit {
            found = Some(pid);
        }
        hit
    })?;
    Ok(found)
}

/// `path` as given and as resolved (`/tmp` is `/private/tmp`); libproc
/// reports resolved paths.
#[cfg(target_os = "macos")]
fn real_paths(path: &Path) -> Vec<PathBuf> {
    let mut paths = vec![path.to_path_buf()];
    if let Ok(real) = std::fs::canonicalize(path)
        && real != path
    {
        paths.push(real);
    }
    paths
}

#[cfg(all(unix, not(target_os = "macos")))]
fn open_files(folder: &Path, depth: &str) -> Result<Option<u32>, String> {
    if !folder.is_dir() {
        return open_lone_file(folder);
    }
    let output = lsof(&["-w", "-t", depth], folder, OPEN_CHECK)?;
    let own = std::process::id();
    let pid = String::from_utf8_lossy(&output.stdout)
        .lines()
        .filter_map(|line| line.trim().parse::<u32>().ok())
        .find(|pid| *pid != own);
    if pid.is_some() {
        return Ok(pid);
    }
    lsof_status(&output).map(|()| None)
}

/// How long one directory's open-file snapshot answers lone-file checks.
/// Every lsof walks every process's open files, whatever it is asked, so a
/// directory of many idle lone files (the tmp-files family: hours idle at
/// least) costs one walk per window instead of one walk per file. A file
/// opened inside the window after its snapshot is not seen; the per-file
/// check had the same gap between its lsof and the removal.
pub const SNAPSHOT_TTL: Duration = Duration::from_secs(15);
#[cfg(unix)]
const SNAPSHOT_LIMIT: Duration = Duration::from_secs(60);

/// Open file -> a pid holding it, per directory, with when it was read.
#[cfg(unix)]
type Snapshot = (Instant, Arc<HashMap<PathBuf, u32>>);
#[cfg(unix)]
static SNAPSHOTS: Mutex<Option<HashMap<PathBuf, Snapshot>>> = Mutex::new(None);

/// Whether a program other than this one has the lone file `file` open,
/// from its directory's snapshot. lsof names files by their real path
/// (`/private/tmp` on macOS), so both forms are looked up.
#[cfg(unix)]
fn open_lone_file(file: &Path) -> Result<Option<u32>, String> {
    let real = file.canonicalize().unwrap_or_else(|_| file.to_path_buf());
    let dir = real.parent().unwrap_or(Path::new("/"));
    let open = dir_snapshot(dir)?;
    Ok(open.get(&real).or_else(|| open.get(file)).copied())
}

/// One bounded `lsof -F pn +d dir`, reused for `SNAPSHOT_TTL`. The lock is
/// held across the read so callers racing on one directory share it. An
/// error is not cached and fails the check closed.
#[cfg(unix)]
fn dir_snapshot(dir: &Path) -> Result<Arc<HashMap<PathBuf, u32>>, String> {
    let mut guard = SNAPSHOTS.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    let cache = guard.get_or_insert_with(HashMap::new);
    if let Some((at, open)) = cache.get(dir)
        && at.elapsed() < SNAPSHOT_TTL
    {
        return Ok(open.clone());
    }
    let output = lsof(&["-w", "-F", "pn", "+d"], dir, SNAPSHOT_LIMIT)?;
    lsof_status(&output)?;
    let open =
        Arc::new(parse_lsof_pids(&String::from_utf8_lossy(&output.stdout), std::process::id()));
    cache.retain(|_, (at, _)| at.elapsed() < SNAPSHOT_TTL);
    cache.insert(dir.to_path_buf(), (Instant::now(), open.clone()));
    Ok(open)
}

/// One bounded `lsof` of `folder` with `args` (the crate's only lsof spawn,
/// the reviewed keep row in `scripts/cmux-next/process-scan-baseline.tsv`;
/// Linux only: macOS reads libproc in process).
#[cfg(all(unix, not(target_os = "macos")))]
fn lsof(args: &[&str], folder: &Path, limit: Duration) -> Result<std::process::Output, String> {
    // lsof is in /usr/sbin on macOS, which a daemon's PATH may lack.
    let mut dirs: Vec<PathBuf> = vec!["/usr/sbin".into(), "/usr/bin".into()];
    dirs.extend(std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default()));
    let path = std::env::join_paths(dirs).map_err(|error| error.to_string())?;
    let mut command = std::process::Command::new("lsof");
    command
        .env("PATH", path)
        .args(args)
        .arg(folder)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    crate::git::run_within(command, limit).map_err(|error| format!("lsof: {error}"))
}

/// lsof exits 1 both when nothing is open and on an error; with warnings off
/// (-w), only an error says something.
#[cfg(all(unix, not(target_os = "macos")))]
fn lsof_status(output: &std::process::Output) -> Result<(), String> {
    let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
    if output.status.success() || (output.status.code() == Some(1) && stderr.is_empty()) {
        Ok(())
    } else if stderr.is_empty() {
        Err(format!("lsof: {}", output.status))
    } else {
        Err(format!("lsof: {stderr}"))
    }
}

/// Every file under `root` that a program other than this one has open, in
/// one bounded `lsof -F pn +D root` (for a family of many small files, where
/// one check per file would take minutes). A timeout or an error is an error,
/// so the files stay.
#[cfg(target_os = "macos")]
pub fn open_files_under(root: &Path, limit: Duration) -> Result<HashSet<PathBuf>, String> {
    let roots = real_paths(root);
    let mut set = HashSet::new();
    crate::open_files_mac::each_open(limit, |_, path| {
        for want in &roots {
            if let Ok(rest) = path.strip_prefix(want) {
                // Both spellings, so a caller holding either finds it open.
                set.insert(root.join(rest));
                set.insert(path.clone());
                break;
            }
        }
        false
    })?;
    Ok(set)
}

#[cfg(all(unix, not(target_os = "macos")))]
pub fn open_files_under(root: &Path, limit: Duration) -> Result<HashSet<PathBuf>, String> {
    let output = lsof(&["-w", "-F", "pn", "+D"], root, limit)?;
    lsof_status(&output)?;
    Ok(parse_lsof(&String::from_utf8_lossy(&output.stdout), std::process::id()))
}

#[cfg(not(unix))]
pub fn open_files_under(_root: &Path, _limit: Duration) -> Result<HashSet<PathBuf>, String> {
    Ok(HashSet::new())
}

/// `lsof -F pn` output: the files of every process but `own`.
#[cfg_attr(target_os = "macos", allow(dead_code))]
pub(crate) fn parse_lsof(text: &str, own: u32) -> HashSet<PathBuf> {
    let mut set = HashSet::new();
    let mut mine = false;
    for line in text.lines() {
        if let Some(pid) = line.strip_prefix('p') {
            mine = pid.trim().parse::<u32>().ok() == Some(own);
        } else if let Some(name) = line.strip_prefix('n')
            && !mine
            && !set.contains(Path::new(name))
        {
            set.insert(PathBuf::from(name));
        }
    }
    set
}

/// `lsof -F pn` output: each file of every process but `own`, with the
/// first pid seen holding it.
pub(crate) fn parse_lsof_pids(text: &str, own: u32) -> HashMap<PathBuf, u32> {
    let mut map = HashMap::new();
    let mut pid = None;
    for line in text.lines() {
        if let Some(value) = line.strip_prefix('p') {
            pid = value.trim().parse::<u32>().ok().filter(|pid| *pid != own);
        } else if let Some(name) = line.strip_prefix('n')
            && let Some(pid) = pid
            && !map.contains_key(Path::new(name))
        {
            map.insert(PathBuf::from(name), pid);
        }
    }
    map
}

/// Windows: an open file there makes the removal itself fail.
#[cfg(not(unix))]
pub fn open_inside(_folder: &Path) -> Result<Option<u32>, String> {
    Ok(None)
}

#[cfg(not(unix))]
pub use open_inside as open_tree;

#[cfg(test)]
#[path = "procs_care_tests.rs"]
mod care_tests;
