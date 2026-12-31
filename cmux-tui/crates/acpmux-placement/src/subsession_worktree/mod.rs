//! The worktree a sub-session can start in (`start_session` with
//! `worktree: true`, `hub/subsessions.rs`): a new git worktree of the
//! folder's repository, laid out as the app's `git.worktree.create` lays one
//! out (`cmux-tui-core` `git_ops/worktree.rs`), so its Apply and Remove work
//! on it. acpmux does not depend on that crate, and that one runs the user's
//! worktree hooks on purpose; this one runs git in the daemon, outside the
//! agent's sandbox, on a repository the agent can write, so it runs nothing
//! that repository names.
//!
//! The worktree is added without a checkout, and its files are written by a
//! throwaway git directory that borrows the repository's objects but none of
//! its config, nor the user's: no filter, hook, fsmonitor, transport,
//! credential helper or lazy fetch can come from what the agent wrote, and
//! a change the agent makes to that config meanwhile changes nothing. The
//! files are as committed (a Git LFS file stays its pointer); the child's own
//! git, in its sandbox, uses the repository's config from then on.
//!
//! A partial clone (`--filter=blob:none`) may lack some of the commit's
//! files, e.g. when it was cloned without a checkout or checks out sparsely.
//! Those, and only those, are fetched first from its promisor remote's URL,
//! by git reading the user's and system's config but not the repository's,
//! and only over the file, git, http, https and ssh transports.

use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::time::Instant;

/// A worktree [`make_worktree`] made.
#[derive(Clone)]
pub struct Worktree {
    pub root: PathBuf,
    pub branch: String,
    pub base: String,
    /// The folder the child starts in: the started-from folder's place in the worktree.
    pub cwd: PathBuf,
    /// The device and inode of `root` as [`make_worktree`] opened it right after git added it
    /// (unix): [`verify_made`] proves the folder at `root` later is still that one.
    pub root_pin: Option<crate::cwd_pin::CwdPin>,
    /// `root`, held open from before git filled it (unix): its inode is never another folder's
    /// while this lives, so `root_pin` names this folder only.
    pub root_held: Option<std::sync::Arc<std::fs::File>>,
}

/// No automatic maintenance or gc: run from the throwaway git directory,
/// whose refs reach none of the repository's objects, it would prune them
/// (the user's unpushed work).
const NO_MAINTENANCE: [&str; 4] = ["-c", "maintenance.auto=false", "-c", "gc.auto=0"];

/// The folder git runs in: `path`, or (unix) the very folder `held` was opened on, wherever
/// `path` leads now: a sub-session's checked folder (`hub/subsession_guard.rs`), so a folder
/// renamed or a link swapped after its check never has a worktree made from it.
#[derive(Clone, Copy)]
pub struct Dir<'a> {
    path: &'a Path,
    #[cfg(unix)]
    held: Option<&'a std::fs::File>,
}

impl<'a> Dir<'a> {
    /// The folder `held` holds (unix; `path` names it in messages), else `path`.
    pub fn held(path: &'a Path, held: Option<&'a std::fs::File>) -> Self {
        #[cfg(not(unix))]
        let _ = held;
        Self {
            path,
            #[cfg(unix)]
            held,
        }
    }
}

impl<'a> From<&'a Path> for Dir<'a> {
    fn from(path: &'a Path) -> Self {
        Self::held(path, None)
    }
}

impl<'a> From<&'a PathBuf> for Dir<'a> {
    fn from(path: &'a PathBuf) -> Self {
        Self::held(path, None)
    }
}

/// Git that runs nothing from the repository at `dir`: no hooks, fsmonitor,
/// submodule recursion, credential helper, system config, network transport
/// or lazy fetch of a partial clone.
fn hardened(dir: Dir<'_>) -> Command {
    let mut cmd = Command::new("git");
    #[cfg(unix)]
    if let Some(held) = dir.held {
        use std::os::fd::AsRawFd;
        use std::os::unix::process::CommandExt;
        let fd = held.as_raw_fd();
        // SAFETY: runs in the child between fork and exec, after any `current_dir`; fchdir(2)
        // is async-signal-safe and allocates nothing. `held` outlives the spawn (borrowed).
        unsafe {
            cmd.pre_exec(move || {
                if libc::fchdir(fd) == 0 { Ok(()) } else { Err(std::io::Error::last_os_error()) }
            });
        }
    }
    #[cfg(unix)]
    let at = if dir.held.is_some() { Path::new(".") } else { dir.path };
    #[cfg(not(unix))]
    let at = dir.path;
    cmd.arg("-C")
        .arg(at)
        .args(["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false"])
        .args(["-c", "submodule.recurse=false", "-c", "credential.helper="])
        .args(NO_MAINTENANCE)
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_NO_LAZY_FETCH", "1")
        .env("GIT_ALLOW_PROTOCOL", "none")
        .env("GIT_SSH_COMMAND", "false")
        .env("GIT_LFS_SKIP_SMUDGE", "1")
        .env("LC_ALL", "C");
    cmd
}

fn run(cmd: Command, args: &[&str]) -> Result<String, String> {
    run_by(cmd, args, None)
}

/// [`run`], its process group killed at `by` (`hub/worktree_care/revive.rs`).
fn run_by(mut cmd: Command, args: &[&str], by: Option<Instant>) -> Result<String, String> {
    cmd.args(args);
    let out = output_by(cmd, None, by)?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr);
        return Err(format!("git {} failed: {}", args.join(" "), err.trim()));
    }
    Ok(String::from_utf8_lossy(&out.stdout).trim().to_owned())
}

fn git<'a>(dir: impl Into<Dir<'a>>, args: &[&str]) -> Result<String, String> {
    run(hardened(dir.into()), args)
}

/// [`git`] for a command that changes the repository's shared state: its `.git/config` (a
/// branch's `cmuxBase`, `branch -D`, which drops the branch's section) and its worktree list
/// (`worktree add`, `worktree remove`). Git does neither safely twice at once: it takes
/// `config.lock` without waiting ("could not lock config file"), and a `worktree add` reads the
/// other worktrees' half-made folders ("failed to read .git/worktrees/<name>/commondir"). The
/// two candidates of one model race hit both. Writers in this process wait for each other per
/// repository; a config lock that another process holds (the app's `git.worktree.create`, an
/// agent's `git push -u`, the person's own git) is tried again a few times with a short backoff.
fn git_repo_write<'a>(dir: impl Into<Dir<'a>>, args: &[&str]) -> Result<String, String> {
    let dir = dir.into();
    with_repo_lock(dir, || {
        let mut backoff = std::time::Duration::from_millis(20);
        for _ in 0..CONFIG_LOCK_RETRIES {
            match git(dir, args) {
                Err(e) if e.contains("could not lock config file") => {
                    // A bounded wait for another process's config.lock, not a poll for a state.
                    std::thread::sleep(backoff);
                    backoff = backoff.saturating_mul(2).min(std::time::Duration::from_millis(200));
                }
                done => return done,
            }
        }
        git(dir, args)
    })
}

/// Runs `f` while this process changes nothing else in `dir`'s repository ([`git_repo_write`]).
/// `f` must not call [`git_repo_write`] or [`git_repo_write_by`]: the lock is not reentrant.
fn with_repo_lock<T>(dir: Dir<'_>, f: impl FnOnce() -> T) -> T {
    let repository = git(dir, &COMMON_DIR).map_or_else(|_| dir.path.to_path_buf(), PathBuf::from);
    locked(&repository, f)
}

/// [`with_repo_lock`] for a caller with a deadline: the key is read by `by` too, and a key that
/// cannot be read is an error (any other key would exclude nothing).
fn with_repo_lock_by<T>(
    dir: &Path,
    by: Instant,
    f: impl FnOnce() -> Result<T, String>,
) -> Result<T, String> {
    let repository = PathBuf::from(git_by(dir, &COMMON_DIR, by)?);
    locked(&repository, f)
}

/// Every worktree of a repository shares its common git folder's config and worktree list: the
/// lock's key, as an absolute path with links resolved.
const COMMON_DIR: [&str; 3] = ["rev-parse", "--path-format=absolute", "--git-common-dir"];

fn locked<T>(repository: &Path, f: impl FnOnce() -> T) -> T {
    let lock = repo_lock(repository);
    // Sync mutex for blocking threads; held for one short git run or removal per repo.
    let _held = lock.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    f()
}

/// Retries for [`git_repo_write`] on `config.lock` contention (~0.5 s total).
const CONFIG_LOCK_RETRIES: usize = 5;

/// One [`git_repo_write`] at a time per repository (weak-interned so idle entries are pruned).
fn repo_lock(repository: &Path) -> Lock {
    static LOCKS: LockMap = std::sync::OnceLock::new();
    let mut locks = LOCKS.get_or_init(Default::default).lock().unwrap_or_else(|e| e.into_inner());
    if let Some(lock) = locks.get(repository).and_then(WeakLock::upgrade) {
        return lock;
    }
    locks.retain(|_, w| w.strong_count() > 0);
    let lock = Lock::default();
    locks.insert(repository.to_path_buf(), std::sync::Arc::downgrade(&lock));
    lock
}

/// Git that runs nothing from `dir` ([`hardened`]), ended at `by`.
pub fn git_by(dir: &Path, args: &[&str], by: Instant) -> Result<String, String> {
    run_by(hardened(dir.into()), args, Some(by))
}

/// [`git_by`] for worktree-mutating commands (`add`/`move`/`remove`/`prune`) under [`repo_lock`].
pub fn git_repo_write_by(dir: &Path, args: &[&str], by: Instant) -> Result<String, String> {
    with_repo_lock_by(dir, by, || git_by(dir, args, by))
}

/// Runs `cmd` with optional `input` and deadline `by` (killing its process group on timeout).
fn output_by(
    mut cmd: Command,
    input: Option<Vec<u8>>,
    by: Option<Instant>,
) -> Result<Output, String> {
    use std::io::{Read, Write};
    if by.is_some_and(|by| Instant::now() >= by) {
        return Err("git did not finish in time".into());
    }
    #[cfg(unix)]
    if by.is_some() {
        std::os::unix::process::CommandExt::process_group(&mut cmd, 0);
    }
    cmd.stdin(if input.is_some() { Stdio::piped() } else { Stdio::null() });
    cmd.stdout(Stdio::piped()).stderr(Stdio::piped());
    let mut child = cmd.spawn().map_err(|e| format!("git did not run: {e}"))?;
    // Written from a thread: git may answer before it reads it all.
    let stdin = child
        .stdin
        .take()
        .zip(input)
        .map(|(mut stdin, input)| std::thread::spawn(move || stdin.write_all(&input)));
    let Some(by) = by else {
        let out = child.wait_with_output().map_err(|e| format!("git did not run: {e}"));
        if let Some(Err(e)) = stdin.and_then(|w| w.join().ok()) {
            return Err(e.to_string());
        }
        return out;
    };
    let (tx, rx) = std::sync::mpsc::channel();
    for (is_stdout, pipe) in [
        (true, child.stdout.take().map(|p| Box::new(p) as Box<dyn Read + Send>)),
        (false, child.stderr.take().map(|p| Box::new(p) as Box<dyn Read + Send>)),
    ] {
        let tx = tx.clone();
        std::thread::spawn(move || {
            let mut got = Vec::new();
            if let Some(mut pipe) = pipe {
                let _ = pipe.read_to_end(&mut got);
            }
            let _ = tx.send((is_stdout, got));
        });
    }
    drop(tx);
    let stop = |child: &mut std::process::Child| {
        #[cfg(unix)]
        unsafe {
            libc::killpg(child.id() as i32, libc::SIGKILL);
        }
        let _ = child.kill();
        let _ = child.wait();
    };
    let status = match wait_timeout::ChildExt::wait_timeout(
        &mut child,
        by.saturating_duration_since(Instant::now()),
    ) {
        Ok(Some(status)) => status,
        result => {
            stop(&mut child);
            return Err(format!("git did not finish in time: {result:?}"));
        }
    };
    let (mut stdout, mut stderr) = (Vec::new(), Vec::new());
    for _ in 0..2 {
        match rx.recv_timeout(by.saturating_duration_since(Instant::now())) {
            Ok((true, bytes)) => stdout = bytes,
            Ok((false, bytes)) => stderr = bytes,
            Err(_) => {
                stop(&mut child);
                return Err("git output did not close in time".into());
            }
        }
    }

    Ok(Output { status, stdout, stderr })
}

/// Adds a worktree of the repository whose common git directory is `common` at `root` (`add`:
/// `git worktree add --no-checkout`'s arguments) and writes `commit`'s files into it as
/// [`make_worktree`] does: no config of the repository's runs (no filter, hook or helper).
/// Each git call ends at `by`. Removed again when its files cannot be written.
pub fn add_without_config(
    common: &Path,
    add: &[&str],
    root: &Path,
    commit: &str,
    by: Instant,
) -> Result<(), String> {
    let git = |args: &[&str]| git_by(common, args, by);
    let write = |args: &[&str]| git_repo_write_by(common, args, by);
    let path = ["rev-parse", "--path-format=absolute", "--git-path", "objects"];
    let objects = PathBuf::from(git(&path)?);
    let format = git(&["rev-parse", "--show-object-format"])?;
    // Fill a sibling first: timeout or failed checkout must never expose a partial cwd.
    let staged = root.with_file_name(format!(".acpmux-revive-{}", uuid::Uuid::now_v7()));
    let (destination, stage) = (root.to_string_lossy(), staged.to_string_lossy());
    let args: Vec<&str> = ["worktree", "add", "--no-checkout"]
        .into_iter()
        .chain(add.iter().map(|arg| if *arg == destination { stage.as_ref() } else { *arg }))
        .collect();
    write(&args)?;
    let filled = git_by(&staged, &["rev-parse", "HEAD"], by)
        .and_then(|actual| {
            (actual == commit).then_some(()).ok_or_else(|| "branch advanced during recovery".into())
        })
        .and_then(|()| {
            check_out_without_config(&objects, &format, staged.as_path().into(), commit, Some(by))
        })
        .and_then(|()| git_by(&staged, &["read-tree", commit], by).map(drop))
        .and_then(|()| git_by(&staged, &["rev-parse", "HEAD"], by))
        .and_then(|actual| {
            (actual == commit).then_some(()).ok_or_else(|| "branch advanced during recovery".into())
        })
        .and_then(|()| write(&["worktree", "move", &stage, &destination]).map(drop))
        .and_then(|()| {
            if root.join(staged.file_name().unwrap_or_default()).exists()
                || !root.join(".git").is_file()
            {
                Err("worktree destination changed during recovery".into())
            } else {
                Ok(())
            }
        });
    if filled.is_err() {
        let cleanup = std::time::Duration::from_secs(5);
        let nested = root.join(staged.file_name().unwrap_or_default());
        for path in [&staged, &nested] {
            let remove = ["worktree", "remove", "--force", &path.to_string_lossy()];
            // Its own time starts once the lock is held: a wait for the lock never skips it.
            let _ = with_repo_lock_by(
                common,
                Instant::now().checked_add(cleanup).unwrap_or_else(Instant::now),
                || {
                    git_by(
                        common,
                        &remove,
                        Instant::now().checked_add(cleanup).unwrap_or_else(Instant::now),
                    )
                },
            );
        }
    }
    filled
}

/// Writes `commit`'s files into `root` with a throwaway git directory next
/// to nothing of the repository's but its objects (`objects`): no config of
/// the repository's, the user's or the system's is read.
fn check_out_without_config(
    objects: &Path,
    format: &str,
    root: Dir<'_>,
    commit: &str,
    by: Option<Instant>,
) -> Result<(), String> {
    let scratch = std::env::temp_dir().join(format!("acpmux-wt-{}", uuid::Uuid::now_v7()));
    let result: Result<(), String> = (|| {
        // Owner-only, made new: it fetches the repository's objects.
        private_dir(&scratch).map_err(|e| format!("{}: {e}", scratch.display()))?;
        let info = scratch.join("objects/info");
        std::fs::create_dir_all(&info).map_err(|e| format!("{}: {e}", info.display()))?;
        std::fs::create_dir_all(scratch.join("refs")).map_err(|e| e.to_string())?;
        std::fs::write(scratch.join("HEAD"), format!("{commit}\n")).map_err(|e| e.to_string())?;
        // Only what reading its objects needs: the format version and hash.
        let config = if format == "sha1" {
            "[core]\n\trepositoryformatversion = 0\n".to_owned()
        } else {
            format!(
                "[core]\n\trepositoryformatversion = 1\n[extensions]\n\tobjectFormat = {format}\n"
            )
        };
        std::fs::write(scratch.join("config"), config).map_err(|e| e.to_string())?;
        std::fs::write(info.join("alternates"), format!("{}\n", objects.display()))
            .map_err(|e| e.to_string())?;
        fetch_missing(objects, &scratch, root, commit, by)?;
        // A held folder is the work tree itself (git runs in it, `-C .`), never its path.
        #[cfg(unix)]
        let work_tree = if root.held.is_some() { Path::new(".") } else { root.path };
        #[cfg(not(unix))]
        let work_tree = root.path;
        let isolated = || {
            let mut cmd = hardened(root);
            cmd.env("GIT_DIR", &scratch)
                .env("GIT_WORK_TREE", work_tree)
                .env("GIT_INDEX_FILE", scratch.join("index"))
                .env("GIT_CONFIG_GLOBAL", "/dev/null");
            cmd
        };
        run_by(isolated(), &["read-tree", commit], by)?;
        run_by(isolated(), &["checkout-index", "--all", "--force"], by)?;
        Ok(())
    })();
    let _ = std::fs::remove_dir_all(&scratch);
    result
}

/// Makes `dir`, which must not exist yet, readable only by this user (0700 on unix): a scratch
/// git dir there holds copies of a worktree's files, which another user must not read.
pub fn private_dir(dir: &Path) -> std::io::Result<()> {
    let mut builder = std::fs::DirBuilder::new();
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
    builder.create(dir)
}

/// `git diff --numstat` of the work tree at `root` against `from`: its commits, its uncommitted
/// changes and its untracked files, as `git add -A` would stage them. Read in a throwaway git
/// directory that borrows the repository's objects and a copy of the worktree's index and nothing
/// else: no config of the repository's, the user's or the system's is read, so no filter,
/// textconv, hook or helper the repository names can run (an agent writes both the worktree's
/// `.gitattributes` and, from it, the repository's config). Each git call ends at `by`.
pub fn numstat_without_config(root: &Path, from: &str, by: Instant) -> Result<String, String> {
    let at = |args: &[&str]| run_by(hardened(root.into()), args, Some(by));
    let absolute = |p: String| {
        let p = PathBuf::from(p);
        if p.is_absolute() { p } else { root.join(p) }
    };
    let objects = absolute(at(&["rev-parse", "--git-path", "objects"])?);
    let index = absolute(at(&["rev-parse", "--git-path", "index"])?);
    let format = at(&["rev-parse", "--show-object-format"])?;
    let scratch = std::env::temp_dir().join(format!("acpmux-diff-{}", uuid::Uuid::now_v7()));
    let result: Result<String, String> = (|| {
        // Owner-only, made new: `add -A` writes whole file contents into its objects.
        private_dir(&scratch).map_err(|e| format!("{}: {e}", scratch.display()))?;
        let info = scratch.join("objects/info");
        std::fs::create_dir_all(&info).map_err(|e| format!("{}: {e}", info.display()))?;
        std::fs::create_dir_all(scratch.join("refs")).map_err(|e| e.to_string())?;
        std::fs::write(scratch.join("HEAD"), format!("{from}\n")).map_err(|e| e.to_string())?;
        let config = if format == "sha1" {
            "[core]\n\trepositoryformatversion = 0\n".to_owned()
        } else {
            format!(
                "[core]\n\trepositoryformatversion = 1\n[extensions]\n\tobjectFormat = {format}\n"
            )
        };
        std::fs::write(scratch.join("config"), config).map_err(|e| e.to_string())?;
        crate::home_fs::write(info.join("alternates"), format!("{}\n", objects.display()))
            .map_err(|e| e.to_string())?;
        let scratch_index = scratch.join("index");
        let isolated = || {
            let mut cmd = hardened(root.into());
            cmd.env("GIT_DIR", &scratch)
                .env("GIT_WORK_TREE", root)
                .env("GIT_INDEX_FILE", &scratch_index)
                .env("GIT_CONFIG_GLOBAL", "/dev/null");
            cmd
        };
        // The worktree's index spares hashing every file again (its stat data); one this git
        // cannot use alone (a split index) is replaced by `from`'s tree.
        let copied = crate::home_fs::copy(&index, &scratch_index).is_ok();
        let staged = copied && run_by(isolated(), &["add", "-A"], Some(by)).is_ok();
        if !staged {
            let _ = std::fs::remove_file(&scratch_index);
            run_by(isolated(), &["read-tree", from], Some(by))?;
            run_by(isolated(), &["add", "-A"], Some(by))?;
        }
        run_by(isolated(), &["diff", "--cached", "--numstat", "--no-renames", from, "--"], Some(by))
    })();
    let _ = std::fs::remove_dir_all(&scratch);
    result
}

/// The objects of `commit`'s tree that the repository's object store
/// (`objects`) lacks, as a partial clone can.
fn missing_objects(
    scratch: &Path,
    root: Dir<'_>,
    commit: &str,
    by: Option<Instant>,
) -> Result<Vec<String>, String> {
    let mut cmd = hardened(root);
    cmd.env("GIT_DIR", scratch).env("GIT_CONFIG_GLOBAL", "/dev/null");
    let tree = format!("{commit}^{{tree}}");
    let listed =
        run_by(cmd, &["rev-list", "--objects", "--missing=print", "--no-object-names", &tree], by)?;
    Ok(listed.lines().filter_map(|l| l.strip_prefix('?')).map(str::to_owned).collect())
}

/// The URL of the promisor remote of the partial clone whose worktree
/// `root` is, as its config names it (read, never run).
fn promisor_url(root: Dir<'_>, by: Option<Instant>) -> Option<String> {
    let git = |dir: Dir<'_>, args: &[&str]| run_by(hardened(dir), args, by);
    let listed =
        git(root, &["config", "--get-regexp", r"^remote\..*\.promisor$"]).unwrap_or_default();
    let named = listed.lines().find_map(|l| {
        let (key, value) = l.split_once(' ')?;
        (value == "true").then(|| key.strip_prefix("remote.")?.strip_suffix(".promisor"))?
    });
    let name = named
        .map(str::to_owned)
        .or_else(|| git(root, &["config", "extensions.partialClone"]).ok())?;
    git(root, &["config", &format!("remote.{name}.url")]).ok().filter(|u| !u.is_empty())
}

/// Fetches the objects of `commit`'s tree that a partial clone lacks into
/// its object store (`objects`), from its promisor remote, through the
/// config-less git directory `scratch`: the repository's config (its
/// transports, helpers, `insteadOf`, upload-pack) is not read, the user's
/// and the system's are (their credential helpers), and only the file, git,
/// http, https and ssh transports may run. Nothing missing, nothing fetched.
fn fetch_missing(
    objects: &Path,
    scratch: &Path,
    root: Dir<'_>,
    commit: &str,
    by: Option<Instant>,
) -> Result<(), String> {
    let missing = missing_objects(scratch, root, commit, by)?;
    if missing.is_empty() {
        return Ok(());
    }
    let url = promisor_url(root, by).ok_or_else(|| {
        format!(
            "{} of the commit's objects are missing and no promisor remote has them",
            missing.len()
        )
    })?;
    let mut cmd = Command::new("git");
    cmd.arg("-C")
        .arg(scratch)
        .args(["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false"])
        .args(["-c", "submodule.recurse=false", "-c", "fetch.negotiationAlgorithm=noop"])
        .args(NO_MAINTENANCE)
        .args(["fetch", "--quiet", "--no-tags", "--no-write-fetch-head", "--recurse-submodules=no"])
        .args(["--no-auto-maintenance", "--no-write-commit-graph"])
        .args(["--stdin", "--", &url])
        .env("GIT_DIR", scratch)
        .env("GIT_OBJECT_DIRECTORY", objects)
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_NO_LAZY_FETCH", "1")
        .env("GIT_ALLOW_PROTOCOL", "file:git:http:https:ssh")
        .env("LC_ALL", "C");
    let out = output_by(cmd, Some(missing.join("\n").into_bytes()), by)?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr);
        return Err(format!("fetching the partial clone's missing files failed: {}", err.trim()));
    }
    Ok(())
}

mod lifecycle;
mod names;
pub use lifecycle::*;
#[cfg(test)]
#[allow(unused_imports)]
use lifecycle::*;

#[cfg(test)]
#[path = "../subsession_worktree_tests.rs"]
mod base_tests;

#[cfg(test)]
mod inline_tests;
