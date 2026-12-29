//! Runs git for the git reads. The caller's own environment never redirects
//! git (every `GIT_*` variable is dropped), repository config never runs a
//! program (no fsmonitor, no hooks, no transport, so no lazy fetch in a
//! partial clone, and no `git diff` inside a submodule here; callers add
//! `--no-ext-diff`, `--no-textconv` and blank filter drivers through
//! `overrides`), pathspecs are literal, and each run has a deadline and
//! bounded output.

use std::cell::Cell;
use std::ffi::OsStr;
use std::fs::{File, OpenOptions};
use std::io::{ErrorKind, Read, Seek, SeekFrom, Write};
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicU64, Ordering},
};
use std::thread;
use std::time::Duration;

use sha2::{Digest, Sha256};
use wait_timeout::ChildExt;

/// The git every run starts, found on `PATH`. The diff sidecar starts the
/// same one, so the filter drivers a run blanks are the ones that git sees.
pub const PROGRAM: &str = "git";

/// The longest one run may take.
pub const DEADLINE: Duration = Duration::from_secs(20);
const MAX_STDERR_BYTES: usize = 16 * 1024;

pub struct GitOutput {
    pub stdout: Vec<u8>,
    /// Output past the caller's limit was read and dropped.
    pub truncated: bool,
    /// Present only for a window read: identity and size of the entire stdout,
    /// including bytes outside the retained window.
    pub window: Option<GitWindow>,
}

#[derive(Clone)]
pub struct GitWindow {
    pub total_bytes: u64,
    pub sha256: String,
    snapshot: Arc<Mutex<File>>,
}

impl GitWindow {
    /// Reads only the requested range of the original, immutable capture.
    pub fn read(&self, offset: u64, limit: usize) -> std::io::Result<Vec<u8>> {
        let mut file =
            self.snapshot.lock().map_err(|_| std::io::Error::other("patch capture lock failed"))?;
        file.seek(SeekFrom::Start(offset))?;
        let mut bytes = Vec::new();
        (&mut *file).take(limit as u64).read_to_end(&mut bytes)?;
        Ok(bytes)
    }
}

#[derive(Debug)]
pub enum GitFailure {
    /// git ran and exited unsuccessfully; its stderr, trimmed.
    Exit(String),
    /// git could not be started or waited for.
    Unavailable(String),
    TimedOut,
}

impl GitFailure {
    pub fn reason(&self) -> String {
        match self {
            Self::Exit(stderr) if stderr.is_empty() => "git exited unsuccessfully".to_string(),
            Self::Exit(stderr) => stderr.clone(),
            Self::Unavailable(error) => format!("git could not run: {error}"),
            Self::TimedOut => format!("git did not finish within {} s", DEADLINE.as_secs()),
        }
    }
}

impl std::fmt::Display for GitFailure {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(&self.reason())
    }
}

impl std::error::Error for GitFailure {}

/// A config setting, as (key, value), that wins over every config file.
pub type Override = (String, String);

/// Runs `git <arguments>` in `directory` with `overrides` set.
pub fn run_git(
    directory: &Path,
    overrides: &[Override],
    arguments: &[&str],
    max_stdout: usize,
) -> Result<GitOutput, GitFailure> {
    run_git_within(directory, overrides, arguments, max_stdout, DEADLINE)
}

/// [`run_git`] that stops git after `deadline` (at most [`DEADLINE`]).
pub fn run_git_within(
    directory: &Path,
    overrides: &[Override],
    arguments: &[&str],
    max_stdout: usize,
    deadline: Duration,
) -> Result<GitOutput, GitFailure> {
    run(directory, overrides, arguments, max_stdout, deadline, None, &[], None, None)
}

/// Captures stdout once on an anonymous private file, retaining only `limit`
/// bytes at `offset` in memory. Further windows read that immutable file.
pub fn run_git_window_within(
    directory: &Path,
    overrides: &[Override],
    arguments: &[&str],
    offset: u64,
    limit: usize,
    deadline: Duration,
) -> Result<GitOutput, GitFailure> {
    run(directory, overrides, arguments, limit, deadline, None, &[], None, Some(offset))
}

/// [`run_git_within`] whose new objects go to `scratch`, an empty folder the
/// caller owns and removes, never into the repository: `objects` (the
/// repository's object folder) is only read, as an alternate. For a read
/// that has to write to answer, `git merge-tree --write-tree`: run on every
/// worktree of a big repository, its trees were thousands of loose objects
/// in the shared object folder, each one a file event for every watcher of
/// the repository.
pub fn run_git_scratch_objects_within(
    directory: &Path,
    overrides: &[Override],
    arguments: &[&str],
    max_stdout: usize,
    deadline: Duration,
    objects: &Path,
    scratch: &Path,
) -> Result<GitOutput, GitFailure> {
    run_git_scratch_objects_within_limited(
        directory, overrides, arguments, max_stdout, deadline, objects, scratch, None,
    )
}

/// [`run_git_scratch_objects_within`] with an optional memory limit for the
/// child on Linux (`RLIMIT_DATA`: the writable memory it allocates). Other
/// platforms keep the deadline without this limit.
#[allow(clippy::too_many_arguments)]
pub fn run_git_scratch_objects_within_limited(
    directory: &Path,
    overrides: &[Override],
    arguments: &[&str],
    max_stdout: usize,
    deadline: Duration,
    objects: &Path,
    scratch: &Path,
    memory_limit: Option<u64>,
) -> Result<GitOutput, GitFailure> {
    let alternate = alternate_entry(objects);
    let env = [
        ("GIT_OBJECT_DIRECTORY", scratch.as_os_str()),
        ("GIT_ALTERNATE_OBJECT_DIRECTORIES", alternate.as_os_str()),
    ];
    run(directory, overrides, arguments, max_stdout, deadline, None, &env, memory_limit, None)
}

/// `path` as one entry of `GIT_ALTERNATE_OBJECT_DIRECTORIES`, a
/// colon-separated list: C-quoted (git's `unquote_c_style`) when a `:`, a
/// quote, a backslash or a control character would otherwise split or bend
/// it.
#[cfg(unix)]
pub(crate) fn alternate_entry(path: &Path) -> std::ffi::OsString {
    use std::os::unix::ffi::{OsStrExt, OsStringExt};
    let bytes = path.as_os_str().as_bytes();
    let plain = !bytes.starts_with(b"\"")
        && !bytes.iter().any(|b| matches!(b, b':' | b'\\') || *b < 0x20 || *b == 0x7f);
    if plain {
        return path.as_os_str().to_os_string();
    }
    let mut quoted = vec![b'"'];
    for &byte in bytes {
        match byte {
            b'"' | b'\\' => quoted.extend([b'\\', byte]),
            0..0x20 | 0x7f => quoted.extend(format!("\\{byte:03o}").into_bytes()),
            _ => quoted.push(byte),
        }
    }
    quoted.push(b'"');
    std::ffi::OsString::from_vec(quoted)
}

#[cfg(not(unix))]
pub(crate) fn alternate_entry(path: &Path) -> std::ffi::OsString {
    path.as_os_str().to_os_string()
}

/// [`run_git_within`] for NUL-terminated output that keeps only the records
/// `keep` accepts, each still NUL-terminated. `max_kept` bounds the kept
/// records, so a long listing with few matches is never cut.
pub fn run_git_records_within(
    directory: &Path,
    overrides: &[Override],
    arguments: &[&str],
    max_kept: usize,
    deadline: Duration,
    keep: fn(&[u8]) -> bool,
) -> Result<GitOutput, GitFailure> {
    run(directory, overrides, arguments, max_kept, deadline, Some(keep), &[], None, None)
}

thread_local! {
    static BACKGROUND: Cell<bool> = const { Cell::new(false) };
}

/// While held, every git this thread starts runs as background work: on
/// macOS `PRIO_DARWIN_BG` (lowest CPU priority, throttled disk I/O), elsewhere
/// nice 19. For housekeeping (the worktree cleanup pass) that would
/// otherwise compete with the person at the machine; ends when dropped.
#[must_use = "background work ends when the guard is dropped"]
pub struct Background {
    previous: bool,
}

/// Marks this thread's git runs as background work until the guard drops.
pub fn background() -> Background {
    Background { previous: BACKGROUND.with(|flag| flag.replace(true)) }
}

impl Drop for Background {
    fn drop(&mut self) {
        let previous = self.previous;
        BACKGROUND.with(|flag| flag.set(previous));
    }
}

/// Whether this thread holds a [`background`] guard.
pub fn in_background() -> bool {
    BACKGROUND.with(Cell::get)
}

/// Makes `command` start at background priority when this thread holds a
/// [`background`] guard. The child lowers itself between fork and exec, so
/// git runs lowered from its first instruction and every process it starts
/// (`pack-objects` under `bundle create`, `index-pack`) inherits it: a
/// renice of git's pid after the spawn raced git's own forks and left a
/// `pack-objects` at full priority beside the person at the machine. Nice
/// 19 everywhere (inherited across fork on every unix) and, on macOS,
/// `PRIO_DARWIN_BG` too (lowest CPU tier, throttled disk I/O).
pub fn lower_command_if_background(command: &mut Command) {
    if in_background() {
        lower_command(command);
    }
}

#[cfg(unix)]
fn lower_command(command: &mut Command) {
    use std::os::unix::process::CommandExt;
    // SAFETY: setpriority(2) on the child itself (pid 0) between fork and
    // exec: a plain syscall, no allocation, no shared state. Failing to
    // lower is not a reason to stop the run.
    unsafe {
        command.pre_exec(|| {
            lower_self();
            Ok(())
        });
    }
}

#[cfg(not(unix))]
fn lower_command(_command: &mut Command) {}

/// Lowers the calling process. Async-signal-safe: only setpriority(2).
#[cfg(unix)]
fn lower_self() {
    // SAFETY: setpriority(2) on this process; failure only leaves it as is.
    unsafe {
        libc::setpriority(libc::PRIO_PROCESS as _, 0, 19);
    }
    #[cfg(target_os = "macos")]
    {
        // <sys/resource.h>: PRIO_DARWIN_PROCESS and PRIO_DARWIN_BG.
        const PRIO_DARWIN_PROCESS: libc::c_int = 4;
        const PRIO_DARWIN_BG: libc::c_int = 0x1000;
        // SAFETY: as above, on this process.
        unsafe {
            libc::setpriority(PRIO_DARWIN_PROCESS, 0, PRIO_DARWIN_BG);
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn run(
    directory: &Path,
    overrides: &[Override],
    arguments: &[&str],
    max_stdout: usize,
    deadline: Duration,
    keep: Option<fn(&[u8]) -> bool>,
    env: &[(&str, &OsStr)],
    memory_limit: Option<u64>,
    window_offset: Option<u64>,
) -> Result<GitOutput, GitFailure> {
    #[cfg(not(target_os = "linux"))]
    let _ = memory_limit;
    let deadline = deadline.min(DEADLINE);
    if deadline.is_zero() {
        return Err(GitFailure::TimedOut);
    }
    let mut command = Command::new(PROGRAM);
    confine_read(&mut command, overrides);
    command.args(["-c", "core.quotePath=false"]);
    command
        .args(arguments)
        .current_dir(directory)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .env("GIT_OPTIONAL_LOCKS", "0")
        .env("GIT_PAGER", "cat")
        // Client paths are file names, never pathspec magic such as `:(top)`.
        .env("GIT_LITERAL_PATHSPECS", "1")
        .env("LC_ALL", "C");
    // After `confine_read`, which drops every inherited `GIT_*` variable.
    command.envs(env.iter().copied());
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        command.process_group(0);
    }
    #[cfg(unix)]
    bound_cpu(&mut command, deadline);
    #[cfg(target_os = "linux")]
    {
        use std::os::unix::process::CommandExt;
        if let Some(limit) = memory_limit {
            // `RLIMIT_DATA`, not `RLIMIT_AS`: it counts the writable memory
            // the child allocates, not address space it only reserves (a Go
            // git wrapper's or helper's runtime, Git's read-only pack
            // mappings). Under `RLIMIT_AS` such a child failed at random,
            // by load, with almost nothing in use.
            // SAFETY: this closure only changes the resource limit in the
            // child, between fork and exec; it touches no shared state.
            unsafe {
                command.pre_exec(move || {
                    let limit = limit as libc::rlim_t;
                    let mut resource = libc::rlimit { rlim_cur: 0, rlim_max: 0 };
                    if libc::getrlimit(libc::RLIMIT_DATA as _, &mut resource) != 0 {
                        return Err(std::io::Error::last_os_error());
                    }
                    resource.rlim_cur = resource.rlim_cur.min(limit as _);
                    resource.rlim_max = resource.rlim_max.min(limit as _);
                    if libc::setrlimit(libc::RLIMIT_DATA as _, &resource) == 0 {
                        Ok(())
                    } else {
                        Err(std::io::Error::last_os_error())
                    }
                });
            }
        }
    }
    lower_command_if_background(&mut command);
    let mut child = command.spawn().map_err(|error| GitFailure::Unavailable(error.to_string()))?;
    // Both are piped above; a missing one is a spawn failure, not a panic.
    let (Some(stdout), Some(stderr)) = (child.stdout.take(), child.stderr.take()) else {
        stop(&mut child);
        return Err(GitFailure::Unavailable("git output pipes are missing".to_string()));
    };
    let stdout = thread::spawn(move || match window_offset {
        Some(offset) => drain_window(stdout, offset, max_stdout),
        None => {
            let (bytes, truncated) = match keep {
                Some(keep) => drain_records(stdout, max_stdout, keep),
                None => drain(stdout, max_stdout),
            };
            (bytes, truncated, None)
        }
    });
    let stderr = thread::spawn(move || drain(stderr, MAX_STDERR_BYTES));
    let status = match child.wait_timeout(deadline) {
        Ok(Some(status)) => status,
        Ok(None) => {
            stop(&mut child);
            let _ = stdout.join();
            let _ = stderr.join();
            return Err(GitFailure::TimedOut);
        }
        Err(error) => {
            stop(&mut child);
            let _ = stdout.join();
            let _ = stderr.join();
            return Err(GitFailure::Unavailable(error.to_string()));
        }
    };
    let (stdout, truncated, window) = stdout.join().unwrap_or_default();
    let (stderr, _) = stderr.join().unwrap_or_default();
    if !status.success() {
        if status.code() != Some(1) && memory_limit.is_some() {
            return Err(GitFailure::Unavailable(format!("bounded git exited with {status}")));
        }
        return Err(GitFailure::Exit(explained(String::from_utf8_lossy(&stderr).trim())));
    }
    Ok(GitOutput { stdout, truncated, window })
}

fn drain_window(
    mut reader: impl Read,
    offset: u64,
    limit: usize,
) -> (Vec<u8>, bool, Option<GitWindow>) {
    let mut kept = Vec::new();
    let mut total = 0_u64;
    let Ok(mut snapshot) = snapshot_file() else { return (Vec::new(), true, None) };
    let mut hash = Sha256::new();
    let mut chunk = [0_u8; 16 * 1024];
    loop {
        match reader.read(&mut chunk) {
            Ok(0) => break,
            Ok(read) => {
                // `read` never exceeds the buffer, so a miss is a broken reader.
                let Some(bytes) = chunk.get(..read) else { return (Vec::new(), true, None) };
                if snapshot.write_all(bytes).is_err() {
                    return (Vec::new(), true, None);
                }
                hash.update(bytes);
                let before = usize::try_from(offset.saturating_sub(total)).unwrap_or(usize::MAX);
                let rest = bytes.get(before.min(bytes.len())..).unwrap_or_default();
                let take = rest.len().min(limit.saturating_sub(kept.len()));
                kept.extend_from_slice(rest.get(..take).unwrap_or_default());
                total = total.saturating_add(bytes.len() as u64);
            }
            Err(error) if error.kind() == ErrorKind::Interrupted => {}
            Err(_) => return (Vec::new(), true, None),
        }
    }
    let sha256 = hash.finalize().iter().map(|byte| format!("{byte:02x}")).collect();
    let truncated = offset.saturating_add(kept.len() as u64) < total;
    (
        kept,
        truncated,
        Some(GitWindow { total_bytes: total, sha256, snapshot: Arc::new(Mutex::new(snapshot)) }),
    )
}

/// A unique mode-0600 file, immediately unlinked: only this file handle owns
/// the captured bytes and dropping its last reader releases the disk space.
#[cfg(unix)]
fn snapshot_file() -> std::io::Result<File> {
    use std::os::unix::fs::OpenOptionsExt;
    static NEXT: AtomicU64 = AtomicU64::new(0);
    for _ in 0..32 {
        let serial = NEXT.fetch_add(1, Ordering::Relaxed);
        let path = std::env::temp_dir().join(format!("cmux-patch-{}-{serial}", std::process::id()));
        match OpenOptions::new().read(true).write(true).create_new(true).mode(0o600).open(&path) {
            Ok(file) => {
                std::fs::remove_file(path)?;
                return Ok(file);
            }
            Err(error) if error.kind() == ErrorKind::AlreadyExists => {}
            Err(error) => return Err(error),
        }
    }
    Err(std::io::Error::other("could not allocate a private patch capture"))
}

#[cfg(not(unix))]
fn snapshot_file() -> std::io::Result<File> {
    Err(std::io::Error::new(ErrorKind::Unsupported, "patch captures require Unix"))
}

/// Confines `command`, a git that only reads, so neither the caller's
/// environment nor repository config makes it run a program or reach a
/// remote: every inherited `GIT_*` variable is dropped, fsmonitor, hooks,
/// signature checks and submodule inline diffs are off, the attributes and
/// order files are never read, `overrides` (blanked filter drivers, from
/// [`crate::Repository`]) are set, and every transport is refused. A diff
/// still needs `--no-ext-diff` and `--no-textconv`. Call it before adding
/// arguments: the settings are `-c` options, which precede the subcommand.
/// The diff sidecar confines its own git runs with it too.
pub fn confine_read(command: &mut Command, overrides: &[Override]) {
    for (name, _) in std::env::vars_os() {
        if name.as_encoded_bytes().starts_with(b"GIT_") {
            command.env_remove(name);
        }
    }
    // `log.showSignature` would print signature checks into parsed output
    // and run the signing program.
    command.args(["-c", "core.fsmonitor=false", "-c", "log.showSignature=false"]);
    // A diff or status that refreshes a stale index writes it, and each
    // write runs `post-index-change` from `.git/hooks` (no config needed)
    // or `core.hooksPath`. As a `-c` setting this reaches the git run inside
    // a submodule too.
    command.args(["-c", "core.hooksPath=/dev/null"]);
    // `diff.submodule=diff` would run `git diff` inside a submodule, with
    // the submodule's own diff drivers.
    command.args(["-c", "diff.submodule=short"]);
    // Files every diff or status reads to the end: `/dev/zero` would be read
    // until the deadline.
    command.args(["-c", "core.attributesFile=/dev/null", "-c", "diff.orderFile=/dev/null"]);
    set_overrides(command, overrides);
    deny_transports(command);
    command.env("GIT_TERMINAL_PROMPT", "0");
}

/// Sets `overrides` through `GIT_CONFIG_COUNT`, which keeps a key whole: a
/// `-c key=value` argument splits at the first `=`, so a filter driver named
/// `a=b` could never be blanked that way. git passes them on to the git it
/// runs inside a submodule. On the same key, a `-c` setting beats a pair
/// here, so the runners' fixed `-c` settings always win.
pub(crate) fn set_overrides(command: &mut Command, overrides: &[Override]) {
    command.env("GIT_CONFIG_COUNT", overrides.len().to_string());
    for (index, (key, value)) in overrides.iter().enumerate() {
        command.env(format!("GIT_CONFIG_KEY_{index}"), key);
        command.env(format!("GIT_CONFIG_VALUE_{index}"), value);
    }
}

/// No run reaches a remote: a missing object in a partial clone would be
/// fetched on demand through the repository's `core.sshCommand` or an
/// `ext::` URL. An empty `GIT_ALLOW_PROTOCOL` refuses every transport and
/// outranks `protocol.<name>.allow` in repository config, which
/// `protocol.allow=never` does not; `GIT_NO_LAZY_FETCH` (git 2.45 and later)
/// stops git before it tries.
pub(crate) fn deny_transports(command: &mut Command) {
    command.env("GIT_NO_LAZY_FETCH", "1").env("GIT_ALLOW_PROTOCOL", "");
}

/// git's stderr, with a partial clone's missing object said plainly: git
/// names a fetch that [`deny_transports`] never lets it make.
fn explained(stderr: &str) -> String {
    if stderr.contains("lazy fetching disabled") || stderr.contains("from promisor remote") {
        let detail = stderr.lines().last().unwrap_or_default();
        format!(
            "an object this read needs is not available locally in this partial clone, \
             and cmux never fetches it ({detail})"
        )
    } else {
        stderr.to_string()
    }
}

/// Threads' worth of the deadline a git may spend on CPU before the kernel
/// stops it: `git status` preloads the index on several threads.
const CPU_THREADS: u64 = 4;

/// The CPU seconds a git run with `deadline` may use: the deadline (rounded
/// up) on [`CPU_THREADS`] threads, plus one.
pub fn cpu_seconds(deadline: Duration) -> u64 {
    deadline.as_secs().saturating_add(1).saturating_mul(CPU_THREADS).saturating_add(1)
}

/// Caps the CPU time of the program `command` starts ([`cpu_seconds`]):
/// SIGXCPU at the soft limit, SIGKILL five seconds later. The caller's
/// deadline stops the child only while the caller lives; this bound is the
/// kernel's, so a git whose app or daemon exited mid-run (an update swap, a
/// crash) still stops instead of reparenting to launchd and running on. An
/// orphaned `rev-list --count HEAD --not --remotes` from the worktree
/// inventory was seen running 34 min past its 20 s deadline at 2.3 GB RSS.
#[cfg(unix)]
pub fn bound_cpu(command: &mut Command, deadline: Duration) {
    use std::os::unix::process::CommandExt;
    let soft = cpu_seconds(deadline) as libc::rlim_t;
    // SAFETY: the closure only lowers a resource limit in the child, between
    // fork and exec; getrlimit and setrlimit are async-signal-safe and it
    // touches no shared state.
    unsafe {
        command.pre_exec(move || {
            let mut resource = libc::rlimit { rlim_cur: 0, rlim_max: 0 };
            if libc::getrlimit(libc::RLIMIT_CPU as _, &mut resource) != 0 {
                return Err(std::io::Error::last_os_error());
            }
            resource.rlim_cur = resource.rlim_cur.min(soft);
            resource.rlim_max = resource.rlim_max.min(soft.saturating_add(5));
            if libc::setrlimit(libc::RLIMIT_CPU as _, &resource) == 0 {
                Ok(())
            } else {
                Err(std::io::Error::last_os_error())
            }
        });
    }
}

/// Kills git and anything it started, so the output pipes close.
fn stop(child: &mut Child) {
    #[cfg(unix)]
    if let Ok(group) = libc::pid_t::try_from(child.id())
        && let Some(pgid) = group.checked_neg()
    {
        // SAFETY: `kill` takes plain integers; the group is the one git leads.
        unsafe {
            libc::kill(pgid, libc::SIGKILL);
        }
    }
    let _ = child.kill();
    let _ = child.wait();
}

/// The longest record [`drain_records`] looks at; a longer one is no path
/// and is dropped.
const MAX_RECORD_BYTES: usize = 64 * 1024;

/// Reads NUL-terminated records to the end, keeping those `keep` accepts up
/// to `limit` bytes.
pub(crate) fn drain_records(
    mut reader: impl Read,
    limit: usize,
    keep: fn(&[u8]) -> bool,
) -> (Vec<u8>, bool) {
    let mut kept = Vec::new();
    let mut truncated = false;
    let mut record = Vec::new();
    let mut oversized = false;
    let mut accept = |record: &[u8], kept: &mut Vec<u8>| {
        if !keep(record) {
            return;
        }
        if kept.len().saturating_add(record.len()).saturating_add(1) > limit {
            truncated = true;
        } else {
            kept.extend_from_slice(record);
            kept.push(0);
        }
    };
    let mut chunk = [0_u8; 16 * 1024];
    loop {
        match reader.read(&mut chunk) {
            Ok(0) => break,
            Ok(read) => {
                let mut rest = chunk.get(..read).unwrap_or(&[]);
                while !rest.is_empty() {
                    if let Some(nul) = crate::parse::find_byte(rest, 0) {
                        let piece = rest.get(..nul).unwrap_or(&[]);
                        if !oversized {
                            if record.is_empty() {
                                if piece.len() <= MAX_RECORD_BYTES {
                                    accept(piece, &mut kept);
                                }
                            } else if piece.len() <= MAX_RECORD_BYTES.saturating_sub(record.len()) {
                                record.extend_from_slice(piece);
                                accept(&record, &mut kept);
                            }
                        }
                        record.clear();
                        oversized = false;
                        rest = rest.get(nul.saturating_add(1)..).unwrap_or(&[]);
                    } else {
                        if !oversized {
                            let room = MAX_RECORD_BYTES.saturating_sub(record.len());
                            if rest.len() <= room {
                                record.extend_from_slice(rest);
                            } else {
                                oversized = true;
                            }
                        }
                        break;
                    }
                }
            }
            Err(error) if error.kind() == ErrorKind::Interrupted => {}
            Err(_) => break,
        }
    }
    if !record.is_empty() && !oversized {
        accept(&record, &mut kept);
    }
    (kept, truncated)
}

/// Reads to the end, keeping at most `limit` bytes so git never blocks on a
/// full pipe.
fn drain(mut reader: impl Read, limit: usize) -> (Vec<u8>, bool) {
    let mut kept = Vec::new();
    let mut truncated = false;
    let mut chunk = [0_u8; 16 * 1024];
    loop {
        match reader.read(&mut chunk) {
            Ok(0) => break,
            Ok(read) => {
                let room = limit.saturating_sub(kept.len());
                if read > room {
                    truncated = true;
                }
                if let Some(slice) = chunk.get(..read.min(room)) {
                    kept.extend_from_slice(slice);
                }
            }
            Err(error) if error.kind() == ErrorKind::Interrupted => {}
            Err(_) => break,
        }
    }
    (kept, truncated)
}

#[cfg(test)]
#[path = "run_background_tests.rs"]
mod background_tests;
