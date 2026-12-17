//! `cmux link sync push --socket PATH LOCAL REMOTE`: copies a folder (and its
//! git repo) to a Cloud machine's home via the daemon's `fs-v1` ops (Move to
//! Cloud, cmuxterm-hq#1874 slice 2). `--socket`: the machine link's local
//! socket. What goes: [`local`]; loose objects as [`packs`]. [`pull`] merges back.
//!
//! Manifest (`REMOTE/.git/cmux-sync.json`, else `REMOTE/.cmux-sync.json`): per
//! file SHA-256, mode, revision; git branch, HEAD, staged ([`git_back::GitBase`]).
//! Matches are skipped; files gone here are deleted only if still as pushed;
//! machine-changed files are never deleted or overwritten (`kept`). Pull
//! trusts this Mac's copy ([`base`]). In-folder symlinks stay ([`links`]);
//! others, or all without `fs-symlink-v1`, are skipped and named.
//! Small files batch over [`CONNECTIONS`] (`CMUX_SYNC_PUSH_CONNECTIONS`,
//! [`small_writes`]); over [`ALONE_BYTES`]: after, alone. First failure stops
//! new writes; running ones finish, recorded. Saves every [`SAVE_EVERY_FILES`]
//! or [`SAVE_EVERY_BYTES`], so a cut push resumes.
//!
//! Stdout: `{"ok":true,"written":N,"unchanged":N,"deleted":N,"kept":N,
//! "skipped":N,"bytes":N,"skipped_files":[{"path","kind","why"}],
//! "skipped_counts":{KIND:N}}` (pull: +`fast_forwarded`, `head`), exit 0; else
//! `{"ok":false,"error","error_code"}` (`disk_full`; pull `sync_conflict`
//! adds `"conflicts":[paths]`, see [`pull`]), exit 1; usage 64. Push stderr:
//! `{"progress":{"files_done","files_total","bytes_done","bytes_total"}}`:
//! totals, ≤ every [`PROGRESS_EVERY`], end. Unix only.

use cmux_json::JsonSet as _;

mod base;
pub(super) mod fence;
pub(super) mod fetch;
mod git_back;
mod hashes;
mod history;
mod left_note;
mod push_start;
mod summary;
pub(super) use summary::Summary;
mod links;
mod listed;
mod local;
pub(crate) mod memory;
mod merge;
mod names;
mod packs;
mod place;
mod pull;
mod relay;
/// `cmux link sync relay`'s copy (`cmux link agent move --sync relay`).
pub(super) use relay::relay;
mod fresh;
mod remote;
mod roots;
/// A promotion candidate's or promoted folder's store root, kept alive with no push (RFD 0206
/// option 3, step 4; [`roots::keep_alive`]).
pub(in crate::link) use roots::keep_alive as keep_root_alive;

/// Seconds since 1970, 0 on a clock before it.
pub(in crate::link) fn now_secs() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |since| since.as_secs())
}
mod seed_pull;
mod small_writes;
pub(crate) mod sync_back;
mod timings;

/// `cmux link seed pull`'s engine ([`super::seed_cli`] is its CLI).
pub(super) use seed_pull::{
    Exported, SeedBase, SeedPulled, export_move_to, export_to,
    failure_code as seed_pull_failure_code, is_sha, seed_pull, still_as_recorded,
};
pub(crate) mod estimate;
pub(crate) mod live;
pub(crate) mod offload;
pub(crate) mod project;
pub(crate) mod project_back;
mod project_hot;
mod project_kept;
pub(crate) mod project_pin;
mod project_sync;
pub(crate) mod size_cap;
pub(crate) mod skips;
mod store;

pub(crate) use store::{Config as StoreConfig, configure as configure_store};

use std::collections::{BTreeMap, BTreeSet};
use std::io::Read as _;
use std::os::unix::fs::OpenOptionsExt as _;
use std::path::{Path, PathBuf};

use anyhow::Context as _;
use serde::{Deserialize, Serialize};
use serde_json::json;
use sha2::{Digest as _, Sha256};

use local::{LocalFile, Source};
use remote::{Remote, RemoteEntry};

const USAGE: &str = "usage: cmux link sync push|pull --socket PATH [--store PLATFORM|default] [--allow-large] LOCAL_FOLDER REMOTE_FOLDER\n       (--store: through the content-addressed store, the cmux credential on stdin;\n        --allow-large: a push past 20 GB or 500,000 files, refused without it, for a day)\n       cmux link sync relay --from-socket SOURCE_LINK --socket TARGET_LINK SOURCE_FOLDER TARGET_FOLDER\n       cmux link sync history|undo LOCAL_FOLDER REMOTE_FOLDER\n       cmux link sync restore LOCAL_FOLDER REMOTE_FOLDER SNAPSHOT";

/// Pushed state; pulls trust the [`base`] copy.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
struct Manifest {
    version: u32,
    files: BTreeMap<String, Pushed>,
    /// The git state the push left; None outside git and from older pushes.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    git: Option<git_back::GitBase>,
    /// Kept symlinks ([`links`]).
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    links: BTreeMap<String, Linked>,
    /// Made by projection ([`project`]): no machine record until Bring Back;
    /// unread files go by stat ([`project::stand_in`]).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    projected: bool,
    /// Git state per inner repo (RFD 0007 hard case 12) for [`pull`]; empty
    /// from older pushes.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    repos: BTreeMap<String, git_back::GitBase>,
}

/// Kept symlink: machine target (relative) and this Mac's if it differs,
/// for pulls.
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
struct Linked {
    target: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    here: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
struct Pushed {
    sha256: String,
    permissions: u32,
    revision: String,
}

/// Push progress: done (written or unchanged).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(super) struct Progress {
    pub(super) files_done: u64,
    pub(super) files_total: u64,
    pub(super) bytes_done: u64,
    pub(super) bytes_total: u64,
}

impl Progress {
    pub(super) fn json(&self) -> serde_json::Value {
        json!({"progress": {
            "files_done": self.files_done,
            "files_total": self.files_total,
            "bytes_done": self.bytes_done,
            "bytes_total": self.bytes_total,
        }})
    }
}

/// Least time between two progress lines.
pub(super) const PROGRESS_EVERY: std::time::Duration = std::time::Duration::from_millis(250);
/// Save after this many files written (or 1/20 of the push if more)...
const SAVE_EVERY_FILES: u64 = 500;
/// ...or this many bytes written.
const SAVE_EVERY_BYTES: u64 = 256 * 1024 * 1024;
/// Default; `CMUX_SYNC_PUSH_CONNECTIONS` sets 1..=[`MOST_CONNECTIONS`].
const CONNECTIONS: usize = 8;
const MOST_CONNECTIONS: usize = 64;
/// A file bigger than this is written alone, after the small ones.
const ALONE_BYTES: u64 = 4 * 1024 * 1024;

/// How many connections a push writes small files on at once.
fn connections() -> usize {
    std::env::var("CMUX_SYNC_PUSH_CONNECTIONS")
        .ok()
        .and_then(|value| value.trim().parse::<usize>().ok())
        .unwrap_or(CONNECTIONS)
        .clamp(1, MOST_CONNECTIONS)
}

/// One file a push writes.
struct Job {
    relative: String,
    target: String,
    file: LocalFile,
    sha256: String,
    bytes: u64,
    /// Listed target (no-follow); None: checked at write.
    found: Option<Option<String>>,
}

/// What a push needs to save its record partway.
struct Saving<'a> {
    manifest_path: &'a str,
    previous: &'a Manifest,
    listed: &'a BTreeMap<String, LocalFile>,
}

/// What a push has done so far: its answer, its record and its progress.
struct Tally<'a> {
    summary: Summary,
    next: Manifest,
    done: Progress,
    progress: Option<&'a mut dyn FnMut(Progress)>,
    save_every_files: u64,
    /// Files and bytes written since the record was last saved.
    since_save: (u64, u64),
}

impl Tally<'_> {
    fn step(&mut self, bytes: u64) {
        self.done.files_done += 1;
        self.done.bytes_done += bytes;
        if let Some(report) = self.progress.as_mut() {
            report(self.done);
        }
    }

    fn unchanged(&mut self, relative: &str, pushed: &Pushed, bytes: u64) {
        self.summary.unchanged += 1;
        self.next.files.insert(relative.to_string(), pushed.clone());
        self.step(bytes);
    }

    /// Machine-changed file: left as is; record keeps the last push for pulls.
    fn kept(&mut self, relative: &str, pushed: &Pushed, bytes: u64) {
        self.summary.kept = self.summary.kept.saturating_add(1);
        self.next.files.insert(relative.to_string(), pushed.clone());
        self.step(bytes);
    }

    /// Records a landed file; may [`save_partway`].
    fn written(
        &mut self,
        job: Job,
        revision: String,
        remote: &mut Remote,
        saving: &Saving<'_>,
    ) -> anyhow::Result<()> {
        let bytes = job.bytes;
        self.summary.written += 1;
        self.summary.bytes += bytes;
        let pushed = Pushed { sha256: job.sha256, permissions: job.file.permissions, revision };
        self.next.files.insert(job.relative, pushed);
        self.since_save = (self.since_save.0 + 1, self.since_save.1 + bytes);
        if self.since_save.0 >= self.save_every_files || self.since_save.1 >= SAVE_EVERY_BYTES {
            save_partway(remote, saving.manifest_path, saving.previous, &self.next, saving.listed)?;
            self.since_save = (0, 0);
        }
        self.step(bytes);
        Ok(())
    }
}

/// `jobs` on ≤ `connections` lazy connections; `landed` hears each result
/// here. Its first error stops new writes and returns.
fn write_parallel(
    socket: &Path,
    remote_root: &str,
    jobs: Vec<Job>,
    connections: usize,
    landed: &mut dyn FnMut(Job, anyhow::Result<String>) -> anyhow::Result<()>,
) -> anyhow::Result<()> {
    write_parallel_heard(socket, remote_root, jobs, connections, landed, None)
}

/// Max silence for small writes, well under the app's 90 s idle deadline.
const QUIET_AT_MOST: std::time::Duration = std::time::Duration::from_secs(15);

/// [`write_parallel`]; `heard` runs each idle `every`.
fn write_parallel_heard(
    socket: &Path,
    remote_root: &str,
    jobs: Vec<Job>,
    connections: usize,
    landed: &mut dyn FnMut(Job, anyhow::Result<String>) -> anyhow::Result<()>,
    idle: Option<(std::time::Duration, &mut dyn FnMut())>,
) -> anyhow::Result<()> {
    use std::sync::atomic::{AtomicBool, Ordering};
    let workers = connections.min(jobs.len());
    if workers == 0 {
        return Ok(());
    }
    let queue = std::sync::Mutex::new(jobs.into_iter());
    let stop = AtomicBool::new(false);
    let (sent, results) = std::sync::mpsc::channel::<(Job, anyhow::Result<String>)>();
    std::thread::scope(|scope| {
        for _ in 0..workers {
            let sent = sent.clone();
            let (queue, stop) = (&queue, &stop);
            scope.spawn(move || {
                let mut remote: Option<Remote> = None;
                let mut seen = BTreeMap::new();
                while !stop.load(Ordering::Relaxed) {
                    let batch = queue
                        .lock()
                        .map(|mut jobs| small_writes::take(&mut jobs))
                        .unwrap_or_default();
                    if batch.is_empty() {
                        break;
                    }
                    for landed in
                        small_writes::write(&mut remote, &mut seen, socket, remote_root, batch)
                    {
                        if sent.send(landed).is_err() {
                            return;
                        }
                    }
                }
            });
        }
        drop(sent);
        let mut failed = None;
        drain_heard(&results, idle, &mut |(job, written)| {
            if let Err(error) = landed(job, written) {
                stop.store(true, Ordering::Relaxed);
                failed.get_or_insert(error);
            }
        });
        failed.map_or(Ok(()), Err)
    })
}

/// `results` to `each` until senders drop; `heard` each idle `every`.
fn drain_heard<T>(
    results: &std::sync::mpsc::Receiver<T>,
    idle: Option<(std::time::Duration, &mut dyn FnMut())>,
    each: &mut dyn FnMut(T),
) {
    use std::sync::mpsc::RecvTimeoutError;
    let Some((every, heard)) = idle else {
        for item in results {
            each(item);
        }
        return;
    };
    loop {
        match results.recv_timeout(every) {
            Ok(item) => each(item),
            Err(RecvTimeoutError::Timeout) => heard(),
            Err(RecvTimeoutError::Disconnected) => return,
        }
    }
}

/// Writes `job`, connecting first; `seen`: that connection's symlink
/// folders ([`write_checked`]).
fn write_on(
    remote: &mut Option<Remote>,
    seen: &mut BTreeMap<String, bool>,
    socket: &Path,
    remote_root: &str,
    job: &Job,
) -> anyhow::Result<String> {
    if remote.is_none() {
        *remote = Some(Remote::connect_negotiated(socket)?);
    }
    let Some(remote) = remote.as_mut() else { anyhow::bail!("no connection to the machine") };
    write_checked(remote, seen, remote_root, job)
}

/// Fails if a parent is a machine symlink ([`LinkInTheWay`]); checked
/// once per folder.
fn write_checked(
    remote: &mut Remote,
    seen: &mut BTreeMap<String, bool>,
    remote_root: &str,
    job: &Job,
) -> anyhow::Result<String> {
    let mut ignored = || {};
    if let Some(found) = job.found.as_ref().filter(|_| remote.no_follow()) {
        // The machine itself refuses a symlink anywhere on the path.
        return write_found(remote, &job.target, found.as_deref(), &job.file, &mut ignored);
    }
    let (parent, _) = remote::split(&job.target)?;
    if through_link(remote, remote_root, parent, seen)? {
        return Err(LinkInTheWay.into());
    }
    write_with_progress(remote, &job.target, &job.file, &mut ignored)
}

/// Throttled ([`PROGRESS_EVERY`]) seed progress for `prepare`/`folders` on stderr,
/// `{"progress":{"phase","objects","objects_total"}}`, not "0 of N files" (`moves::seed`).
#[derive(Default)]
struct Throttled {
    last: Option<std::time::Instant>,
    said: bool,
}

impl Throttled {
    fn report(&mut self, phase: &str, done: u64, total: u64) {
        let now = std::time::Instant::now();
        // A step that took less than a beat says nothing; one that spoke says its end.
        let last = *self.last.get_or_insert(now);
        let due = now.duration_since(last) >= PROGRESS_EVERY || (self.said && done >= total);
        if !due {
            return;
        }
        (self.last, self.said) = (Some(now), true);
        eprintln!(
            "{}",
            json!({"progress": {"phase": phase, "objects": done, "objects_total": total}})
        );
    }
}

/// Throttled stderr JSON progress; first, last always go.
pub(super) fn progress_printer() -> impl FnMut(Progress) {
    let mut last: Option<std::time::Instant> = None;
    move |progress: Progress| {
        let end = progress.files_done == progress.files_total;
        if !end && last.is_some_and(|at| at.elapsed() < PROGRESS_EVERY) {
            return;
        }
        last = Some(std::time::Instant::now());
        eprintln!("{}", progress.json());
    }
}

/// Error code and message: `disk_full`, or a refusal's own code.
pub(super) fn push_failure(error: &anyhow::Error) -> (String, String) {
    if let Some(missing) = error.downcast_ref::<SourceFolderMissing>() {
        return (SOURCE_FOLDER_MISSING.to_string(), missing.to_string());
    }
    if let Some(promoted) = error.downcast_ref::<SeedPromoted>() {
        return (SEED_PROMOTED.to_string(), promoted.to_string());
    }
    if let Some(too_big) = error.downcast_ref::<TooBig>() {
        return ("folder_too_big".to_string(), too_big.to_string());
    }
    match remote::refusal_code(error) {
        Some("fs.no_space") => {
            ("disk_full".to_string(), "The Cloud machine's disk is full".to_string())
        }
        Some(code) => (code.to_string(), format!("{error:#}")),
        None => ("sync_failed".to_string(), format!("{error:#}")),
    }
}

pub(super) fn run(args: &[String]) -> i32 {
    if matches!(args.first().map(String::as_str), Some("-h" | "--help" | "help")) {
        println!("{USAGE}");
        return 0;
    }
    if let Some(code) = run_history(args) {
        return code;
    }
    if let [action, rest @ ..] = args
        && action == "relay"
    {
        return relay::run(rest);
    }
    let (args, allow_large) = size_cap::take_allow_large(args, &["--socket", "--store"]);
    let Some((action, socket, local, remote, store)) = parse(&args) else {
        eprintln!("{USAGE}");
        return 64;
    };
    if allow_large
        && action == Action::Push
        && let Err(error) = size_cap::allow(&local)
    {
        let error = format!("{error:#}");
        println!("{}", json!({ "ok": false, "error": error, "error_code": "sync_failed" }));
        return 1;
    }
    if let Some(store) = store
        && let Err(error) = store_from_stdin(&store, &mut std::io::stdin().lock())
    {
        println!("{}", json!({ "ok": false, "error": error, "error_code": "unauthorized" }));
        return 1;
    }
    // A machine too old for `fs-v1` says so before anything is copied.
    if let Some(outdated) =
        super::machine_gate::outdated(&socket, &[cmux_tui_core::fs_ops::FS_CAPABILITY])
    {
        println!("{}", outdated.line());
        return 1;
    }
    if action == Action::Pull {
        return finish_pull(pull::pull_per_file(&socket, &local, &remote));
    }
    match push(&socket, &local, &remote) {
        Ok(summary) => {
            let mut line = summary.json();
            line.set("ok", json!(true));
            println!("{line}");
            0
        }
        Err(error) => {
            let (code, error) = push_failure(&error);
            println!("{}", json!({ "ok": false, "error": error, "error_code": code }));
            1
        }
    }
}

/// What a pull for `cmux link access` did ([`pull_back`]).
pub(super) enum Back {
    /// Its summary line.
    Done(serde_json::Value),
    /// The conflicting paths, and why for the git leg's; nothing changed.
    Conflict(Vec<String>, Vec<String>),
    Failed {
        code: String,
        error: String,
    },
}

/// [`pull`] for `cmux link access`; `keep_new` refusals stay.
pub(super) fn pull_back(
    socket: &Path,
    local: &Path,
    remote_root: &str,
    keep_new: &dyn Fn(&str) -> bool,
) -> Back {
    // Files-only: a git pull would take the remote index.
    if in_git(local) {
        return Back::Failed {
            code: "grant_folder_changed".into(),
            error: format!("{} is in a git working copy now", local.display()),
        };
    }
    match pull::pull_kept(socket, local, remote_root, keep_new, false) {
        Ok(pull::Pulled::Done(summary)) => Back::Done(summary),
        Ok(pull::Pulled::Conflict(conflicts, reasons, _)) => Back::Conflict(conflicts, reasons),
        Err(error) => {
            Back::Failed { code: pull::failure_code(&error), error: format!("{error:#}") }
        }
    }
}

/// `sync pull` for `agent move --sync pull` (a frozen chat's last changes).
pub(super) fn pull_into(socket: &Path, local: &Path, remote_root: &str) -> Back {
    match pull::pull(socket, local, remote_root) {
        Ok(pull::Pulled::Done(summary)) => Back::Done(summary),
        Ok(pull::Pulled::Conflict(conflicts, reasons, _)) => Back::Conflict(conflicts, reasons),
        Err(error) => {
            Back::Failed { code: pull::failure_code(&error), error: format!("{error:#}") }
        }
    }
}

/// Daemon `ok: false` refusal, not a connection failure.
pub(super) fn is_refusal(error: &anyhow::Error) -> bool {
    remote::refusal_code(error).is_some()
}

/// The machine's code for a refusal (`seed.filling`), None for any other error.
pub(super) fn refusal_code(error: &anyhow::Error) -> Option<&str> {
    remote::refusal_code(error)
}

/// The error code of a failed push.
pub(super) fn push_failure_code(error: &anyhow::Error) -> String {
    push_failure(error).0
}

/// Daemon call: `data` or refusal ([`push_failure_code`]).
pub(super) fn machine_call(
    socket: &Path,
    cmd: &str,
    params: serde_json::Value,
) -> anyhow::Result<serde_json::Value> {
    Remote::connect(socket)?.call(cmd, params)
}

/// Moves `local`'s sync base from `from_root` to `to_root` ([`base::carry`]).
pub(super) fn carry_base(local: &Path, from_root: &str, to_root: &str) -> anyhow::Result<bool> {
    base::carry(local, from_root, to_root)
}

pub(super) fn remote_kind(socket: &Path, path: &str) -> anyhow::Result<Option<String>> {
    Remote::connect(socket)?.kind(path)
}

/// The file at `path` on the machine, read whole; None when it is not there.
pub(super) fn remote_read(socket: &Path, path: &str) -> anyhow::Result<Option<Vec<u8>>> {
    Remote::connect(socket)?.read(path)
}

/// Copies a regular file (no symlink), making its folder.
pub(super) fn copy_file(socket: &Path, local: &Path, target: &str) -> anyhow::Result<()> {
    let mut ignored = || {};
    copy_file_with_progress(socket, local, target, &mut ignored)
}

/// `progress` per remote write keeps the CLI's idle deadline alive.
pub(super) fn copy_file_with_progress(
    socket: &Path,
    local: &Path,
    target: &str,
    progress: &mut dyn FnMut(),
) -> anyhow::Result<()> {
    let meta = std::fs::symlink_metadata(local)
        .with_context(|| format!("cannot read {}", local.display()))?;
    if !meta.file_type().is_file() {
        anyhow::bail!("{} is not a regular file", local.display());
    }
    let file = LocalFile::listed(local, &meta);
    let mut remote = Remote::connect_negotiated(socket)?;
    let (parent, _) = remote::split(target)?;
    remote.mkdir_all(parent)?;
    write_with_progress(&mut remote, target, &file, progress).map(|_| ())
}

/// 0600 upload, no symlink, folder made; `progress`: bytes read
/// (`cmux link seed push`).
pub(super) fn upload(
    socket: &Path,
    local: &Path,
    target: &str,
    progress: &mut dyn FnMut(u64),
) -> anyhow::Result<()> {
    struct Counted<R> {
        inner: R,
        read: std::rc::Rc<std::cell::Cell<u64>>,
    }
    impl<R: std::io::Read> std::io::Read for Counted<R> {
        fn read(&mut self, buffer: &mut [u8]) -> std::io::Result<usize> {
            let read = self.inner.read(buffer)?;
            self.read.set(self.read.get() + read as u64);
            Ok(read)
        }
    }
    let file = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW)
        .open(local)
        .with_context(|| format!("cannot read {}", local.display()))?;
    if !file.metadata()?.is_file() {
        anyhow::bail!("{} is not a regular file", local.display());
    }
    let meta = file.metadata()?;
    let read = std::rc::Rc::new(std::cell::Cell::new(0));
    let mut reader = Counted { inner: file, read: read.clone() };
    let mut remote = Remote::connect_negotiated(socket)?;
    let (parent, _) = remote::split(target)?;
    remote.mkdir_all(parent)?;
    if upload_through_store(socket, &mut remote, local, &meta, parent, target, progress)? {
        return Ok(());
    }
    remote.write_with_progress(target, &mut reader, 0o600, &mut || progress(read.get()))?;
    Ok(())
}

/// [`upload`] via [`store`] (if configured and fetched): HTTPS blobs in parallel, fetched over
/// the data-centre network; the link's forwarder buffers parts whole, ~200 KB/s (DEV
/// 36050-cloud-multiplayer, 2026-11-13: 76 MB in 6 minutes). False: link writes, nothing
/// written yet. A fetch maybe still running fails it.
fn upload_through_store(
    socket: &Path,
    remote: &mut Remote,
    local: &Path,
    meta: &std::fs::Metadata,
    folder: &str,
    target: &str,
    progress: &mut dyn FnMut(u64),
) -> anyhow::Result<bool> {
    if meta.len() < STORE_MIN_BYTES || !store::usable(store::fetch_served(socket) == Some(true)) {
        return Ok(false);
    }
    let mut file = LocalFile::listed(local, meta);
    file.permissions = 0o600;
    let pending = store::Pending {
        target: target.to_string(),
        sha256: hash(&file)?,
        size: meta.len(),
        file: &file,
    };
    match store::send(remote, folder, std::slice::from_ref(&pending), progress) {
        Ok(sent) => Ok(sent.written.contains_key(target)),
        Err(error) if error.is::<store::Unsettled>() || error.is::<store::Superseded>() => {
            Err(error)
        }
        Err(error) => {
            eprintln!("{}", json!({"store": {"used": false, "error": format!("{error:#}")}}));
            Ok(false)
        }
    }
}

/// One-time copy of a folder to `target` ([`super::access_cli`] upload; no record kept):
/// regular files `keep` takes (relative path, git-or-not), no symlinks, small files in
/// parallel then big ones; `progress` hears each write and part. Files behind a machine
/// symlink are left out; folders `enter` refuses are never listed (maybe unreadable here).
/// Answers files written and left out.
pub(super) fn copy_folder_with_progress(
    socket: &Path,
    local: &Path,
    identity: (u64, u64),
    target: &str,
    enter: &(dyn Fn(&str) -> bool + Sync),
    keep: &dyn Fn(&str, bool) -> bool,
    progress: &mut dyn FnMut(),
) -> anyhow::Result<(u64, u64)> {
    // `local` is canonical, `identity` its dev/inode: a swap is refused.
    let unmoved = || {
        use std::os::unix::fs::MetadataExt as _;
        std::fs::canonicalize(local).is_ok_and(|now| now == local)
            && std::fs::symlink_metadata(local)
                .is_ok_and(|meta| meta.is_dir() && (meta.dev(), meta.ino()) == identity)
    };
    if !unmoved() {
        anyhow::bail!("{} changed after it was checked; nothing of it was sent", local.display());
    }
    let mut set = local::collect_files(local, enter)?;
    if !unmoved() {
        anyhow::bail!("{} changed while it was listed; nothing of it was sent", local.display());
    }
    let git = set.git;
    let before = set.files.len();
    set.files.retain(|relative, _| keep(relative, git));
    let count = |n: usize| u64::try_from(n).unwrap_or(u64::MAX);
    // All skips count: named (outward link, special file, bad name), unnamed,
    // `keep` refusals, symlinks.
    let mut skipped = set
        .skips
        .total()
        .saturating_add(set.skipped)
        .saturating_add(count(before.saturating_sub(set.files.len())))
        .saturating_add(count(set.links.len()));
    let mut remote = Remote::connect_negotiated(socket)?;
    remote.mkdir_all(target)?;
    let (mut made, mut seen) = (BTreeSet::new(), BTreeMap::new());
    let (mut small, mut alone) = (Vec::new(), Vec::new());
    for (relative, file) in set.files {
        // Each file's checks are round trips too: the app's idle deadline hears them.
        progress();
        // Rechecked per file; a swap stops the copy.
        if !unmoved() {
            anyhow::bail!("{} changed while it was sent; the rest was not sent", local.display());
        }
        // Walked without following symlinks and held: a swap reads nothing outside ([`open`]).
        let checked =
            if local::below(&relative) { place::open_beneath(local, &relative).ok() } else { None };
        let Some((_, found, root)) = checked else {
            skipped = skipped.saturating_add(1);
            continue;
        };
        if root != identity {
            anyhow::bail!("{} changed while it was sent; the rest was not sent", local.display());
        }
        let file = LocalFile {
            source: Source::Checked(local::Checked {
                root: local.to_path_buf(),
                relative: relative.clone(),
                root_identity: identity,
                identity: found,
            }),
            permissions: file.permissions,
            id: None,
        };
        let at = format!("{target}/{relative}");
        let (parent, _) = remote::split(&at)?;
        if through_link(&mut remote, target, parent, &mut seen)? {
            skipped = skipped.saturating_add(1);
            continue;
        }
        if made.insert(parent.to_string()) {
            remote.mkdir_all(parent)?;
        }
        let bytes = size(&file)?;
        let job = Job { relative, target: at, file, sha256: String::new(), bytes, found: None };
        if bytes > ALONE_BYTES { alone.push(job) } else { small.push(job) }
    }
    let mut written = 0u64;
    let mut landed = |result: anyhow::Result<String>| -> anyhow::Result<()> {
        match result {
            Ok(_) => written = written.saturating_add(1),
            Err(error) if error.is::<LinkInTheWay>() => skipped = skipped.saturating_add(1),
            Err(error) => return Err(error),
        }
        Ok(())
    };
    let changed = || anyhow::anyhow!("{} changed while it was sent", local.display());
    if !unmoved() {
        return Err(changed());
    }
    // Writes and gaps keep the idle deadline alive.
    let beat = std::cell::RefCell::new(&mut *progress);
    let mut quiet = || (*beat.borrow_mut())();
    write_parallel_heard(
        socket,
        target,
        small,
        connections(),
        &mut |_, result| {
            let landed = landed(result);
            (*beat.borrow_mut())();
            // Each write landing checks the folder again, stopping the rest.
            if landed.is_ok() && !unmoved() {
                return Err(changed());
            }
            landed
        },
        Some((QUIET_AT_MOST, &mut quiet)),
    )?;
    for job in alone {
        if !unmoved() {
            anyhow::bail!("{} changed while it was sent; the rest was not sent", local.display());
        }
        let (parent, _) = remote::split(&job.target)?;
        let result = if through_link(&mut remote, target, parent, &mut seen)? {
            Err(LinkInTheWay.into())
        } else {
            write_with_progress(&mut remote, &job.target, &job.file, progress)
        };
        landed(result)?;
    }
    Ok((written, skipped))
}

/// Deletes a remote folder; already gone is fine.
pub(super) fn delete_remote(socket: &Path, path: &str) -> anyhow::Result<()> {
    Remote::connect(socket)?.delete(&[path.to_string()])
}

/// Prints a pull's answer line and returns its exit code.
fn finish_pull(pulled: anyhow::Result<pull::Pulled>) -> i32 {
    let line = match pulled {
        // A per-file pull with a conflict applied the rest and says `"ok":false`.
        Ok(pull::Pulled::Done(summary)) => {
            println!("{summary}");
            return if summary.get("ok") == Some(&json!(false)) { 1 } else { 0 };
        }
        Ok(pull::Pulled::Conflict(conflicts, reasons, merge_files)) => {
            let mut error = format!(
                "{} changed both here and on the machine; nothing was brought back",
                conflicts.join(", ")
            );
            if !reasons.is_empty() {
                error = format!("{error} ({})", reasons.join("; "));
            }
            json!({ "ok": false, "error": error, "error_code": "sync_conflict",
                    "conflicts": conflicts, "merge_files": merge_files })
        }
        Err(error) => json!({ "ok": false, "error": format!("{error:#}"),
                              "error_code": pull::failure_code(&error) }),
    };
    println!("{line}");
    1
}

/// Local snapshot actions ([`history`]); None for others.
fn run_history(args: &[String]) -> Option<i32> {
    let [action, rest @ ..] = args else { return None };
    if !matches!(action.as_str(), "history" | "undo" | "restore") {
        return None;
    }
    let usage = || {
        eprintln!("{USAGE}");
        Some(64)
    };
    if rest.iter().any(|arg| arg.starts_with('-')) {
        return usage();
    }
    let (local, remote, which) = match (action.as_str(), rest) {
        ("history" | "undo", [local, remote]) => (local, remote, history::Which::Undo),
        ("restore", [local, remote, seq]) => match seq.parse() {
            Ok(seq) => (local, remote, history::Which::Seq(seq)),
            Err(_) => return usage(),
        },
        _ => return usage(),
    };
    if !remote.starts_with('/') {
        return usage();
    }
    let remote = remote.trim_end_matches('/');
    let local = PathBuf::from(local);
    let answer = if action == "history" {
        history::history_line(&local, remote)
    } else {
        history::restore(&local, remote, &which)
    };
    let line = match answer {
        Ok(line) => {
            println!("{line}");
            return Some(0);
        }
        Err(error) => match error.downcast_ref::<history::Refused>() {
            Some(refused) => json!({ "ok": false, "error": refused.error,
                                     "error_code": refused.code, "paths": refused.paths }),
            None => json!({ "ok": false, "error": format!("{error:#}"),
                            "error_code": "sync_failed" }),
        },
    };
    println!("{line}");
    Some(1)
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Action {
    Push,
    Pull,
}

/// [`store::configure`]; `platform` or `default`
/// ([`crate::cli::platform_origin`]); credential: stdin line 1.
pub(crate) fn store_from_stdin(
    platform: &str,
    stdin: &mut dyn std::io::BufRead,
) -> Result<(), String> {
    let mut credential = String::new();
    if stdin.read_line(&mut credential).is_err() || credential.trim().is_empty() {
        return Err("--store needs the cmux credential on stdin".into());
    }
    let env = |name: &str| std::env::var(name).ok();
    let flag = (platform != "default").then_some(platform);
    let origin = crate::cli::platform_origin(flag, &env)?;
    configure_store(StoreConfig { origin, credential: credential.trim().to_string() });
    Ok(())
}

type Parsed = (Action, PathBuf, PathBuf, String, Option<String>);

fn parse(args: &[String]) -> Option<Parsed> {
    let [action, rest @ ..] = args else { return None };
    let action = match action.as_str() {
        "push" => Action::Push,
        "pull" => Action::Pull,
        _ => return None,
    };
    let mut socket = None;
    let mut store = None;
    let mut positional = Vec::new();
    let mut rest = rest.iter();
    while let Some(arg) = rest.next() {
        match arg.as_str() {
            "--socket" => socket = Some(PathBuf::from(rest.next()?)),
            "--store" if action == Action::Push => store = Some(rest.next()?.clone()),
            flag if flag.starts_with('-') => return None,
            value => positional.push(value),
        }
    }
    let [local, remote] = positional.as_slice() else { return None };
    if !remote.starts_with('/') {
        return None;
    }
    Some((action, socket?, PathBuf::from(local), remote.trim_end_matches('/').to_string(), store))
}

/// Chat copy (`sync push`, `start-chat copy`); stderr progress.
pub(super) fn push(socket: &Path, local: &Path, remote_root: &str) -> anyhow::Result<Summary> {
    // The person kept the Cloud copy as the source (RFD 0206 option 3): this Mac no longer
    // writes over it, even from a folder back at the old path.
    if let Some(refused) = super::seed_cli::promote_refusal(local, remote_root) {
        return Err(refused);
    }
    let mut printer = progress_printer();
    push_inner(socket, local, remote_root, &|_, _| true, false, false, None, Some(&mut printer))
}

/// [`push`] that deletes nothing on the machine: a file gone here stays there with its record,
/// counted `kept`. The resume of a partial copy (RFD 0206 goal 5, "nothing is deleted on either
/// side") goes this way: the machine folder may hold what the chat wrote there, which a pull
/// into another folder (`seed fetch --adopt`) recorded as if this Mac had pushed it.
pub(super) fn push_sparing(
    socket: &Path,
    local: &Path,
    remote_root: &str,
) -> anyhow::Result<Summary> {
    if let Some(refused) = super::seed_cli::promote_refusal(local, remote_root) {
        return Err(refused);
    }
    let mut printer = progress_printer();
    push_inner(socket, local, remote_root, &|_, _| true, false, true, None, Some(&mut printer))
}

/// [`push`] of the head's files at `subpath` (`cmux_git::harness_head::in_head`), its links
/// and targets, before the head is marked (`seed_cli`); lists only their folders. With
/// `spare_gone` it deletes nothing on the machine, as [`push_sparing`].
pub(super) fn push_head(
    socket: &Path,
    local: &Path,
    remote_root: &str,
    subpath: &str,
    spare_gone: bool,
) -> anyhow::Result<Summary> {
    let mut printer = progress_printer();
    let in_head = |relative: &str| cmux_git::harness_head::in_head(relative, subpath);
    let head = |relative: &str, _: bool| in_head(relative);
    push_inner(
        socket,
        local,
        remote_root,
        &head,
        false,
        spare_gone,
        Some(&in_head),
        Some(&mut printer),
    )
}

/// The heavy folder holding untracked `relative` under `top`, and why it stays here
/// (the seed skips the same).
pub(super) fn heavy_folder(top: &Path, relative: &str) -> Option<(String, &'static str)> {
    local::heavy_folder(top, relative)
        .map(|folder| (format!("{folder}/"), skips::Why::Heavy.text()))
}

pub(super) fn in_git(folder: &Path) -> bool {
    !matches!(local::GitDirs::of(folder), Ok(None))
}

/// Git top or None (also past `ceiling`); machine-named path, so no
/// system config, bare discovery, fsmonitor.
pub(super) fn git_top(folder: &Path, ceiling: &std::ffi::OsStr) -> Option<PathBuf> {
    let output = std::process::Command::new("git")
        .args(["-c", "safe.bareRepository=explicit", "-c", "core.fsmonitor=false", "-C"])
        .arg(folder)
        .args(["rev-parse", "--show-toplevel"])
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CEILING_DIRECTORIES", ceiling)
        .stdin(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .output()
        .ok()?;
    let top = String::from_utf8(output.stdout).ok().filter(|_| output.status.success())?;
    std::fs::canonicalize(top.trim()).ok()
}

/// Whether `name` reads as `.git` on any disk ([`names::is_dotgit`]).
pub(super) fn is_dotgit(name: &str) -> bool {
    names::is_dotgit(name)
}

/// Files-only push for `cmux link access` ([`super::access_cli`]): `keep` refusals are
/// skipped; record at `REMOTE/.cmux-sync.json` even in git, no git state (never pulled in git).
pub(super) fn push_kept(
    socket: &Path,
    local: &Path,
    remote_root: &str,
    keep: &dyn Fn(&str, bool) -> bool,
) -> anyhow::Result<Summary> {
    push_inner(socket, local, remote_root, keep, true, false, None, None)
}

#[allow(clippy::too_many_arguments)]
fn push_inner(
    socket: &Path,
    local: &Path,
    remote_root: &str,
    keep: &dyn Fn(&str, bool) -> bool,
    files_only: bool,
    spare_gone: bool,
    head_links: Option<&(dyn Fn(&str) -> bool + Sync)>,
    mut progress: Option<&mut dyn FnMut(Progress)>,
) -> anyhow::Result<Summary> {
    let mut stages = timings::Stages::new();
    let local = match std::fs::canonicalize(local) {
        Ok(local) => local,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return Err(SourceFolderMissing(local.to_owned()).into());
        }
        Err(error) => {
            return Err(error).with_context(|| format!("cannot open {}", local.display()));
        }
    };
    let rules = if files_only { local::Rules::Share } else { local::Rules::Copy };
    // No head, no base: goes as its start decided.
    let fresh_copy = head_links.is_none() && !base::kept(&local, remote_root);
    let (mut set, targets) = push_start::list(&local, rules, fresh_copy, head_links)?;
    // Over the start's budget: a first pass (estimate.rs). Not a re-push: it
    // would delete a whole copy's files.
    if fresh_copy && let Some(estimate) = estimate::for_copy(&local, &mut set) {
        eprintln!("{}", json!({ "estimate": estimate.json() }));
    }
    let before = set.files.len() + set.links.len();
    let in_git = set.git;
    set.files.retain(|relative, _| keep(relative, in_git) || targets.contains(relative));
    // Only the head's symlinks; the copy after sends the rest (slow, one round trip each).
    if let Some(head) = head_links {
        set.links.retain(|relative, _| head(relative));
    }
    set.skipped += (before - set.files.len() - set.links.len()) as u64;
    // A share of files (`cmux link access`) takes no symlink.
    if files_only {
        for relative in std::mem::take(&mut set.links).into_keys() {
            set.skips.note(&relative, skips::Why::SymlinkInside);
        }
    }
    let git_record = set.git && !files_only;
    let manifest_name = if git_record { ".git/cmux-sync.json" } else { ".cmux-sync.json" };
    // A pull's conflict merges stay here, and so does anything by that name.
    let merges: Vec<String> = set
        .files
        .keys()
        .chain(set.links.keys())
        .filter(|relative| merge::is_conflict_file(relative))
        .cloned()
        .collect();
    for relative in merges {
        set.files.remove(&relative);
        set.links.remove(&relative);
        set.skips.note(&relative, skips::Why::ConflictMerge);
    }
    // The manifest's own name is never pushed over it, as a file or a symlink.
    if set.files.remove(manifest_name).is_some() | set.links.remove(manifest_name).is_some() {
        set.skips.note(manifest_name, skips::Why::Reserved);
    }
    // Nor is the note of what a first pass left on this Mac ([`left_note`]).
    if set.files.remove(left_note::NAME).is_some() | set.links.remove(left_note::NAME).is_some() {
        set.skips.note(left_note::NAME, skips::Why::Reserved);
    }
    // Loose objects go as packs ([`packs`]).
    if git_record {
        let dirs = local::GitDirs::of(&local)?.context("the folder is no longer in git")?;
        packs::pack_loose(&mut set.files, &dirs.common, &base::packs_dir(&local, remote_root)?)?;
    }
    set.skips.unnamed(set.skipped);
    stages.mark("list");
    // Send time, for estimate.rs's rate.
    let sending = std::time::Instant::now();
    let (skipped_files, skipped_counts) = set.skips.json();
    let mut summary =
        Summary { skipped: set.skips.total(), skipped_files, skipped_counts, ..Summary::default() };
    // What a pull compares the machine's branch and staged changes with.
    let git = if git_record { Some(git_back::base_of(&local)?) } else { None };
    // And each repository's inside it, which a pull brings back one by one.
    let repos = git_back::nested_bases(&local, set.files.keys());
    // Hashing runs on threads while the machine is asked; joined before use.
    let manifest_path = format!("{remote_root}/{manifest_name}");
    let (asked, mut hashed) =
        hashes::beside(&set.files, || push_start::ask(socket, remote_root, &manifest_path));
    let push_start::Asked { mut remote, mut fresh, left, fetch_served, previous, mut listings } =
        asked?;
    stages.hashed(hashed.took);
    let done = Progress {
        files_total: set.files.len() as u64,
        bytes_total: set.files.keys().map(|relative| hashed.size(relative)).sum(),
        ..Progress::default()
    };
    if let Some(report) = progress.as_mut() {
        report(done);
    }
    // Too big stops here. Held files are rewritten in place; old daemons aren't asked.
    let needed = set
        .files
        .keys()
        .filter(|relative| !previous.files.contains_key(*relative))
        .map(|relative| hashed.size(relative))
        .fold(0, u64::saturating_add);
    if let Some(free) = remote
        .stat(remote_root)?
        .and_then(|stat| stat.get("available_bytes").and_then(serde_json::Value::as_u64))
        && needed > free
    {
        return Err(TooBig { needed, free }.into());
    }
    let mut links = LinkSync::default();

    // Deletes first (file/folder swaps). A file changed remotely stays, keeping
    // its record so a pull flags the conflict; with `spare_gone` ([`push_sparing`]) every file
    // gone here stays that way.
    let mut spared: Vec<(String, Pushed)> = Vec::new();
    for (relative, pushed) in &previous.files {
        if set.files.contains_key(relative) {
            continue;
        }
        let target = format!("{remote_root}/{relative}");
        match listings.revision(&mut remote, &target)? {
            Some(revision) if revision == pushed.revision && !spare_gone => {
                remote.delete(std::slice::from_ref(&target))?;
                summary.deleted += 1;
            }
            Some(_) => {
                summary.kept = summary.kept.saturating_add(1);
                spared.push((relative.clone(), pushed.clone()));
            }
            None => {}
        }
        let (parent, name) = remote::split(&target)?;
        remote.delete(&[format!("{parent}/.{name}.cmux-sync-part")])?;
    }
    // Remove our stale symlinks still as we left them.
    for (relative, linked) in &previous.links {
        if set.links.get(relative).map(|kept| &kept.target) == Some(&linked.target) {
            continue;
        }
        let target = format!("{remote_root}/{relative}");
        if links.ours(&mut remote, &target, &linked.target)? {
            remote.delete(std::slice::from_ref(&target))?;
            if !set.links.contains_key(relative) && !set.files.contains_key(relative) {
                summary.deleted += 1;
            }
        }
    }
    listings.clear();

    let mut made: BTreeSet<String> = BTreeSet::new();
    let mut folder_links: BTreeMap<String, bool> = BTreeMap::new();
    // Pre-write check: hash, remote state outside fresh folders.
    let mut checking = Throttled::default();
    let checking_total = set.files.len() as u64;
    let mut tally = Tally {
        summary,
        next: Manifest {
            version: 1,
            // A path this Mac made a link has the link's record, never a spared file's too.
            files: spared.into_iter().filter(|(path, _)| !set.links.contains_key(path)).collect(),
            git,
            repos,
            ..Manifest::default()
        },
        save_every_files: SAVE_EVERY_FILES.max(done.files_total / 20),
        since_save: (0, 0),
        done,
        progress,
    };
    // Unchanged settles; changed becomes a write (folder made once). Store writes go after.
    let via_store = store::usable(fetch_served);
    let (mut small, mut alone, mut deferred) = (Vec::new(), Vec::new(), Vec::new());
    for (checked, (relative, file)) in set.files.iter().enumerate() {
        if tally.progress.is_some() {
            checking.report("prepare", checked as u64, checking_total);
        }
        let target = format!("{remote_root}/{relative}");
        let (parent, _) = remote::split(&target)?;
        let (sha256, bytes) = match hashed.take(relative) {
            Some(hashed) => hashed?,
            None => hash_sized(file)?,
        };
        if let Some(pushed) = previous.files.get(relative) {
            let there = listings.revision(&mut remote, &target)?;
            let mut pushed = pushed.clone();
            let mut as_pushed = there.as_deref() == Some(pushed.revision.as_str());
            // Revision is size+mtime; a new one with pushed bytes (touch, checkout) is
            // recorded so local edits still go.
            if !as_pushed
                && let Some(revision) = there
                && remote.sha256(&target)?.as_deref() == Some(pushed.sha256.as_str())
            {
                pushed.revision = revision;
                as_pushed = true;
            }
            // Changed remotely since: kept, record unchanged so a pull sees both sides.
            // A `files_only` (`cmux link access`) share rewrites it.
            if !as_pushed && !files_only {
                tally.kept(relative, &pushed, bytes);
                continue;
            }
            if as_pushed && pushed.sha256 == sha256 && pushed.permissions == file.permissions {
                tally.unchanged(relative, &pushed, bytes);
                continue;
            }
        }
        // A machine symlink on the path would redirect the write; skip it. Under
        // [`fresh`] folders, with no-follow writes, nothing is theirs; else check each.
        let ours = remote.no_follow() && fresh.covers(parent);
        if !ours && through_link(&mut remote, remote_root, parent, &mut folder_links)? {
            set.skips.note(relative, skips::Why::SymlinkTaken);
            tally.step(bytes);
            continue;
        }
        // No-follow: one fs.list per folder (not fs.stat per file); new symlinks are
        // refused remotely. Else the writer asks.
        let found = match (remote.no_follow(), ours) {
            (false, _) => None,
            (true, true) => Some(None),
            (true, false) => Some(listings.kind(&mut remote, &target)?),
        };
        if made.insert(parent.to_string()) {
            fresh.make(&mut remote, parent)?;
        }
        let job =
            Job { relative: relative.clone(), target, file: file.clone(), sha256, bytes, found };
        if via_store {
            deferred.push(job);
        } else if bytes > ALONE_BYTES {
            alone.push(job);
        } else {
            small.push(job);
        }
    }
    // The new folders, several to a round trip, before anything is written in them.
    fresh.flush(&mut remote)?;
    stages.mark("prepare");
    // Store fetch first; leftovers go over the link.
    let mut cut = roots::Chunks::new();
    let fetched = if via_store {
        Some(send_through_store(
            &mut remote,
            remote_root,
            &deferred,
            tally.done,
            &mut tally.progress,
            &mut cut,
        )?)
    } else {
        None
    };
    let saving = Saving { manifest_path: &manifest_path, previous: &previous, listed: &set.files };
    let named = &mut set.skips;
    // A write's outcome: recorded, or skipped for a machine symlink.
    let mut landed = |job: Job, written: anyhow::Result<String>, remote: &mut Remote| match written
    {
        Ok(revision) => tally.written(job, revision, remote, &saving),
        Err(error) if error.is::<LinkInTheWay>() => {
            named.note(&job.relative, skips::Why::SymlinkTaken);
            tally.step(job.bytes);
            Ok(())
        }
        Err(error) => Err(error),
    };
    // Small files parallel; big ones after, serially.
    write_parallel(socket, remote_root, small, connections(), &mut |job, written| {
        landed(job, written, &mut remote)
    })?;
    stages.mark("small");
    let mut seen = BTreeMap::new();
    for job in alone {
        let written = write_checked(&mut remote, &mut seen, remote_root, &job);
        landed(job, written, &mut remote)?;
    }
    stages.mark("large");
    let store_part = match fetched {
        Some((part, written)) => Some(finish_deferred(
            &mut remote,
            remote_root,
            deferred,
            written.as_ref(),
            part,
            &mut landed,
        )?),
        None => None,
    };
    let used_store = store_part.as_ref().is_some_and(|part| part["used"] == true);
    let Tally { mut summary, mut next, .. } = tally;
    summary.store = store_part;
    // Only an empty-target copy measures link rate; re-pushes mostly check.
    if previous.files.is_empty() {
        estimate::record_rate(summary.bytes, sending.elapsed());
    }
    // Links to unmade links retry; loop while passes progress.
    let mut waiting: Vec<(&String, &Linked)> = set.links.iter().collect();
    let mut skipped: Vec<(String, skips::Why)> = Vec::new();
    loop {
        let mut again = Vec::new();
        skipped.clear();
        let mut placed_any = false;
        for (relative, kept) in waiting {
            let target = format!("{remote_root}/{relative}");
            match links.place(&mut remote, &target, &kept.target)? {
                Placed::Made => {
                    placed_any = true;
                    summary.written += 1;
                    next.links.insert(relative.clone(), kept.clone());
                }
                Placed::Already => {
                    placed_any = true;
                    summary.unchanged += 1;
                    next.links.insert(relative.clone(), kept.clone());
                }
                Placed::Skipped(skips::Why::SymlinkBroken) => {
                    again.push((relative, kept));
                    skipped.push((relative.clone(), skips::Why::SymlinkBroken));
                }
                Placed::Skipped(why) => skipped.push((relative.clone(), why)),
            }
        }
        if !placed_any || again.is_empty() {
            break;
        }
        // Only the ones that waited go round again.
        skipped.retain(|(_, why)| *why != skips::Why::SymlinkBroken);
        for (relative, why) in skipped.drain(..) {
            set.skips.note(&relative, why);
        }
        waiting = again;
    }
    for (relative, why) in skipped {
        if why == skips::Why::SymlinkBroken && head_links.is_some_and(|head| head(&relative)) {
            summary.head_links_short += 1;
        }
        set.skips.note(&relative, why);
    }
    stages.mark("links");
    // Links skipped since the summary began are named too.
    let (skipped_files, skipped_counts) = set.skips.json();
    summary.skipped = set.skips.total();
    summary.skipped_files = skipped_files;
    summary.skipped_counts = skipped_counts;

    let manifest = serde_json::to_vec(&next)?;
    remote
        .write(&manifest_path, &mut manifest.as_slice(), 0o600)
        .context("cannot save the sync manifest")?;
    // First pass notes what stayed here; a whole copy removes it (cmuxterm-hq#11697).
    let note_path = format!("{remote_root}/{}", left_note::NAME);
    match set.left.as_ref() {
        Some(left_here) => {
            let text = left_here.text(&local, remote_root);
            remote
                .write(&note_path, &mut text.as_bytes(), 0o644)
                .context("cannot write the note of what stayed on this Mac")?;
        }
        None if rules == local::Rules::Copy => remote.delete(&[note_path])?,
        None => {}
    }
    store::forget(&mut remote, &left.jobs);
    stages.mark("record");
    // A pull's base is this copy, never the machine's.
    base::save(&local, remote_root, &next).context("cannot keep the sync record on this Mac")?;
    // Blobs + snapshot ([`history`]) for `sync undo`; never fails the push. A head
    // ([`push_head`]) skips it: undo would delete the rest.
    if head_links.is_none() {
        snapshot_push(&local, remote_root, &next, &set.files, git_record);
        // GC roots for the store ([`roots`]); heads skip. Never fails.
        roots::register_after_push(&local, remote_root, &next, &cut, used_store);
    }
    stages.mark("finish");
    stages.print();
    Ok(summary)
}

/// Source root gone pre-listing; remote kept for restore/re-point.
const SOURCE_FOLDER_MISSING: &str = "source_folder_missing";

#[derive(Debug)]
struct SourceFolderMissing(PathBuf);

/// The [`SOURCE_FOLDER_MISSING`] refusal for `local`, as a push of a deleted folder answers it.
pub(super) fn source_folder_missing(local: &Path) -> anyhow::Error {
    SourceFolderMissing(local.to_owned()).into()
}

impl std::fmt::Display for SourceFolderMissing {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            formatter,
            "The source folder {} is missing. Restore it locally or re-point the chat. The Cloud copy is still intact",
            self.0.display()
        )
    }
}

impl std::error::Error for SourceFolderMissing {}

/// RFD 0206 option 3: the pair's seed record says the Cloud copy is the source
/// (`cmux link seed promote`), so a push from this Mac refuses before it dials.
pub(super) const SEED_PROMOTED: &str = "seed.promoted";

#[derive(Debug)]
struct SeedPromoted(PathBuf);

/// The [`SEED_PROMOTED`] refusal for `local`.
pub(super) fn promoted_error(local: &Path) -> anyhow::Error {
    SeedPromoted(local.to_owned()).into()
}

impl std::fmt::Display for SeedPromoted {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            formatter,
            "The Cloud copy of {} is now the source. Bring it back to a new folder, or push this folder to a new machine folder.",
            self.0.display()
        )
    }
}

impl std::error::Error for SeedPromoted {}

/// Store fetch of `deferred` ([`store::send`]): `store` summary and what was written
/// (`None`: failed or too small); rest via [`finish_deferred`].
fn send_through_store(
    remote: &mut Remote,
    remote_root: &str,
    deferred: &[Job],
    base: Progress,
    progress: &mut Option<&mut dyn FnMut(Progress)>,
    cut: &mut roots::Chunks,
) -> anyhow::Result<(serde_json::Value, Option<BTreeMap<String, String>>)> {
    let total: u64 = deferred.iter().map(|job| job.bytes).sum();
    if total < STORE_MIN_BYTES {
        // A store round trip costs more than these bytes over the link.
        return Ok((json!({"used": false, "reason": "small"}), None));
    }
    let pending: Vec<store::Pending<'_>> = deferred
        .iter()
        .map(|job| store::Pending {
            target: job.target.clone(),
            file: &job.file,
            sha256: job.sha256.clone(),
            size: job.bytes,
        })
        .collect();
    let sent = if pending.is_empty() {
        Ok(store::Sent::default())
    } else {
        store::send(remote, remote_root, &pending, &mut |bytes| {
            if let Some(report) = progress.as_mut() {
                report(Progress { bytes_done: base.bytes_done + bytes, ..base });
            }
        })
    };
    // The machine may still be writing: nothing goes over the link now.
    let sent = match sent {
        Err(error) if error.is::<store::Unsettled>() || error.is::<store::Superseded>() => {
            return Err(error);
        }
        other => other,
    };
    Ok(match sent {
        Ok(mut sent) => {
            cut.append(&mut sent.chunks);
            (
                json!({"used": true, "uploaded_bytes": sent.uploaded, "reused_bytes": sent.reused,
                       "fetched_files": sent.written.len()}),
                Some(sent.written),
            )
        }
        Err(error) => (json!({"used": false, "error": format!("{error:#}")}), None),
    })
}

/// Below this, store round trips cost more than the bytes.
const STORE_MIN_BYTES: u64 = 1024 * 1024;

/// What becomes of one write: recorded, or skipped for a symlink in its way.
type Landed<'a> = dyn FnMut(Job, anyhow::Result<String>, &mut Remote) -> anyhow::Result<()> + 'a;

/// Records deferred files: store revision from `written`, else a link write
/// (all when `None`).
fn finish_deferred(
    remote: &mut Remote,
    remote_root: &str,
    deferred: Vec<Job>,
    written: Option<&BTreeMap<String, String>>,
    mut part: serde_json::Value,
    landed: &mut Landed<'_>,
) -> anyhow::Result<serde_json::Value> {
    let mut direct = 0u64;
    let mut seen = BTreeMap::new();
    for job in deferred {
        let result = match written.and_then(|written| written.get(&job.target)).cloned() {
            Some(revision) => Ok(revision),
            None => {
                direct += 1;
                write_checked(remote, &mut seen, remote_root, &job)
            }
        };
        landed(job, result, remote)?;
    }
    part.set("direct_files", json!(direct));
    Ok(part)
}

/// Keeps the blobs and the snapshot of a push that left `next`.
fn snapshot_push(
    local: &Path,
    remote_root: &str,
    next: &Manifest,
    files: &BTreeMap<String, LocalFile>,
    git: bool,
) {
    let Ok(root) = place::Dir::open(local) else { return };
    for (relative, pushed) in &next.files {
        if history::is_worktree_path(relative)
            && matches!(files.get(relative).map(|file| &file.source), Some(Source::File(_)))
            && history::blob(&pushed.sha256).is_none()
        {
            history::keep_blob(&root, relative, &pushed.sha256);
        }
    }
    let git = if git { history::git_now(local) } else { None };
    // A push changes nothing here: nothing it records is ever put back.
    let _ = history::record(
        local,
        remote_root,
        "push",
        history::paths_of(next),
        git,
        None,
        history::Changed::default(),
    );
}

/// Mid-push manifest: written files plus earlier records of unreached ones, so a
/// cut push resumes skipping matches. Git state waits for the end.
fn save_partway(
    remote: &mut Remote,
    manifest_path: &str,
    previous: &Manifest,
    next: &Manifest,
    listed: &BTreeMap<String, LocalFile>,
) -> anyhow::Result<()> {
    let mut files: BTreeMap<String, Pushed> = previous
        .files
        .iter()
        .filter(|(relative, _)| listed.contains_key(*relative))
        .map(|(relative, pushed)| (relative.clone(), pushed.clone()))
        .collect();
    files.extend(next.files.iter().map(|(relative, pushed)| (relative.clone(), pushed.clone())));
    let partway = Manifest {
        version: 1,
        files,
        git: previous.git.clone(),
        links: previous.links.clone(),
        projected: false,
        repos: previous.repos.clone(),
    };
    let bytes = serde_json::to_vec(&partway)?;
    remote
        .write(manifest_path, &mut bytes.as_slice(), 0o600)
        .context("cannot save the sync manifest")?;
    Ok(())
}

/// What [`LinkSync::place`] did with one symlink.
enum Placed {
    Made,
    /// The machine already has it with this text.
    Already,
    Skipped(skips::Why),
}

/// Push symlinks via `fs-symlink-v1`; without it, all skip with why.
#[derive(Default)]
struct LinkSync {
    unsupported: bool,
}

impl LinkSync {
    /// Whether the machine's entry at `target` is a symlink with `text`.
    fn ours(&mut self, remote: &mut Remote, target: &str, text: &str) -> anyhow::Result<bool> {
        if self.unsupported || remote.kind(target)?.as_deref() != Some("symlink") {
            return Ok(false);
        }
        match remote.readlink(target) {
            Ok(found) => Ok(found.as_deref() == Some(text)),
            Err(error) if is_refusal(&error) => {
                self.unsupported |= remote::lacks_symlinks(&error);
                Ok(false)
            }
            Err(error) => Err(error),
        }
    }

    /// Makes symlink unless present; machine's own entry stays.
    fn place(&mut self, remote: &mut Remote, target: &str, text: &str) -> anyhow::Result<Placed> {
        if self.unsupported {
            return Ok(Placed::Skipped(skips::Why::SymlinkUnsupported));
        }
        match remote.kind(target)?.as_deref() {
            None => {}
            Some("symlink") if self.ours(remote, target, text)? => return Ok(Placed::Already),
            // A folder that became a symlink here leaves an empty one.
            Some("dir") if remote.list(target)?.is_some_and(|entries| entries.is_empty()) => {
                remote.delete(&[target.to_string()])?;
            }
            _ if self.unsupported => return Ok(Placed::Skipped(skips::Why::SymlinkUnsupported)),
            _ => return Ok(Placed::Skipped(skips::Why::SymlinkTaken)),
        }
        let (parent, _) = remote::split(target)?;
        remote.mkdir_all(parent)?;
        match remote.symlink(target, text) {
            Ok(()) => Ok(Placed::Made),
            Err(error) if remote::refusal_code(&error) == Some("fs.exists") => {
                Ok(Placed::Skipped(skips::Why::SymlinkTaken))
            }
            // The daemon follows the text through the machine's own links.
            Err(error) if remote::refusal_code(&error) == Some("fs.permission_denied") => {
                Ok(Placed::Skipped(skips::Why::SymlinkOutside))
            }
            Err(error) if remote::refusal_code(&error) == Some("params.invalid") => {
                Ok(Placed::Skipped(skips::Why::SymlinkBroken))
            }
            Err(error) if is_refusal(&error) => {
                self.unsupported |= remote::lacks_symlinks(&error);
                Ok(Placed::Skipped(skips::Why::SymlinkUnsupported))
            }
            Err(error) => Err(error),
        }
    }
}

/// Removes an empty folder in the way, fails on a full one; a symlink is
/// [`LinkInTheWay`].
fn write_with_progress(
    remote: &mut Remote,
    target: &str,
    file: &LocalFile,
    progress: &mut dyn FnMut(),
) -> anyhow::Result<String> {
    // Fresh stat, not a listing: a new symlink must stop it.
    let found = remote.kind(target)?;
    write_found(remote, target, found.as_deref(), file, progress)
}

/// [`write_with_progress`] with `target` known: fresh `fs.stat`, or the listing
/// under no-follow.
fn write_found(
    remote: &mut Remote,
    target: &str,
    found: Option<&str>,
    file: &LocalFile,
    progress: &mut dyn FnMut(),
) -> anyhow::Result<String> {
    // Recheck listed folders: never delete a swapped-in symlink.
    let fresh = match found {
        Some("dir") if remote.no_follow() => remote.kind(target)?,
        found => found.map(str::to_string),
    };
    match fresh.as_deref() {
        Some("dir") if remote.list(target)?.is_some_and(|entries| entries.is_empty()) => {
            remote.delete(&[target.to_string()])?;
        }
        Some("symlink") => return Err(LinkInTheWay.into()),
        _ => {}
    }
    let mut reader = open(file)?;
    match remote.write_with_progress(target, &mut reader, file.permissions, progress) {
        Err(error) if remote::refusal_code(&error) == Some(remote::SYMLINK_IN_PATH) => {
            Err(LinkInTheWay.into())
        }
        written => written,
    }
}

/// Whether `parent` passes a machine symlink (cached in `seen`).
fn through_link(
    remote: &mut Remote,
    remote_root: &str,
    parent: &str,
    seen: &mut BTreeMap<String, bool>,
) -> anyhow::Result<bool> {
    let Some(below) = parent.strip_prefix(remote_root) else { return Ok(false) };
    let mut folder = remote_root.to_string();
    for name in below.split('/').filter(|name| !name.is_empty()) {
        folder.push('/');
        folder.push_str(name);
        let is_link = match seen.get(&folder) {
            Some(is_link) => *is_link,
            None => {
                let kind = remote.kind(&folder)?;
                let is_link = kind.as_deref() == Some("symlink");
                seen.insert(folder.clone(), is_link);
                if kind.is_none() {
                    return Ok(false);
                }
                is_link
            }
        };
        if is_link {
            return Ok(true);
        }
    }
    Ok(false)
}

/// Symlink at target; never followed.
#[derive(Debug)]
struct LinkInTheWay;

impl std::fmt::Display for LinkInTheWay {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("a symlink is at that path on the machine")
    }
}

impl std::error::Error for LinkInTheWay {}

/// A relative path of plain names: no empty, `.` or `..` part.
fn plain_relative(relative: &str) -> bool {
    !relative.is_empty() && relative.split('/').all(|name| !matches!(name, "" | "." | ".."))
}

/// Folder listings of the machine, fetched once per folder.
#[derive(Default)]
struct Listings(BTreeMap<String, Listed>);

/// What one folder's listing gave.
enum Listed {
    /// Its entries; None when the folder is missing.
    Entries(Option<BTreeMap<String, RemoteEntry>>),
    /// `fs.too_large`: `fs.stat` each target.
    TooLarge,
}

impl Listings {
    /// None if missing or not a file.
    fn revision(&mut self, remote: &mut Remote, target: &str) -> anyhow::Result<Option<String>> {
        Ok(self
            .entry(remote, target)?
            .filter(|entry| entry.kind == "file")
            .and_then(|entry| entry.revision))
    }

    /// Entry kind; None if missing.
    fn kind(&mut self, remote: &mut Remote, target: &str) -> anyhow::Result<Option<String>> {
        Ok(self.entry(remote, target)?.map(|entry| entry.kind))
    }

    fn entry(&mut self, remote: &mut Remote, target: &str) -> anyhow::Result<Option<RemoteEntry>> {
        let (parent, name) = remote::split(target)?;
        if !self.0.contains_key(parent) {
            let listed = match remote.list(parent) {
                Ok(entries) => Listed::Entries(entries),
                Err(error) if remote::refusal_code(&error) == Some("fs.too_large") => {
                    Listed::TooLarge
                }
                Err(error) => return Err(error),
            };
            self.0.insert(parent.to_string(), listed);
        }
        match self.0.get(parent) {
            Some(Listed::Entries(entries)) => {
                Ok(entries.as_ref().and_then(|entries| entries.get(name)).cloned())
            }
            Some(Listed::TooLarge) => Ok(remote.stat(target)?.map(|stat| {
                let text = |key: &str| stat.get(key).and_then(serde_json::Value::as_str);
                RemoteEntry {
                    kind: text("kind").unwrap_or_default().to_string(),
                    revision: text("revision").map(str::to_string),
                }
            })),
            None => Ok(None),
        }
    }

    fn clear(&mut self) {
        self.0.clear();
    }
}

/// No symlink follow, no FIFO block; regular files only.
fn open(file: &LocalFile) -> anyhow::Result<Box<dyn std::io::Read>> {
    Ok(match &file.source {
        Source::File(path) => Box::new(local::open_listed(path, file.id)?),
        Source::Checked(checked) => {
            let (opened, identity, root) = place::open_beneath(&checked.root, &checked.relative)?;
            if identity != checked.identity || root != checked.root_identity {
                anyhow::bail!(
                    "{} in {} changed after it was checked",
                    checked.relative,
                    checked.root.display()
                );
            }
            Box::new(opened)
        }
        Source::Bytes(bytes) => Box::new(std::io::Cursor::new(bytes.clone())),
    })
}

/// A push whose new files need more room than the machine has left.
#[derive(Debug)]
pub(super) struct TooBig {
    needed: u64,
    free: u64,
}

impl std::fmt::Display for TooBig {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "The folder needs {} on the Cloud machine, which has {} free",
            bytes_text(self.needed),
            bytes_text(self.free)
        )
    }
}

impl std::error::Error for TooBig {}

/// Files and bytes a chat copy of `local` sends (as `push_inner` lists): past limits the
/// first pass sans `.git`, `--allow-large` whole; capped at [`size_cap`], no reopen
/// (`link start-chat preflight`, seed refusal).
pub(super) fn copy_estimate(local: &Path) -> anyhow::Result<(u64, u64)> {
    let local =
        std::fs::canonicalize(local).with_context(|| format!("cannot open {}", local.display()))?;
    let cap = (!size_cap::allowed(&local)).then(size_cap::Cap::new);
    let set = local::collect(&local, local::Rules::Copy, cap)?;
    let files = u64::try_from(set.files.len()).unwrap_or(u64::MAX);
    // Capped or `--allow-large`: summed per file.
    let bytes = match &set.cap {
        Some(cap) => cap.bytes(),
        None => set.files.values().map(|file| size(file).unwrap_or(0)).fold(0, u64::saturating_add),
    };
    Ok((files, bytes))
}

/// "1 file", "36,796 files".
pub(super) fn files_text(files: u64) -> String {
    let digits = files.to_string();
    let mut grouped = String::with_capacity(digits.len().saturating_add(digits.len() / 3));
    for (index, digit) in digits.chars().enumerate() {
        if index > 0 && digits.len().saturating_sub(index) % 3 == 0 {
            grouped.push(',');
        }
        grouped.push(digit);
    }
    if files == 1 { "1 file".to_string() } else { format!("{grouped} files") }
}

/// Finder decimal: "12 kB", "12.8 GB".
pub(super) fn bytes_text(bytes: u64) -> String {
    const UNITS: [&str; 5] = ["kB", "MB", "GB", "TB", "PB"];
    if bytes < 1000 {
        return format!("{bytes} bytes");
    }
    // Tenths of the unit, rounded: exact in integers up to u64::MAX.
    let mut scaled = bytes;
    let mut unit = 0;
    while scaled >= 999_950 && unit < UNITS.len().saturating_sub(1) {
        scaled /= 1000;
        unit = unit.saturating_add(1);
    }
    let tenths = scaled.saturating_add(50) / 100;
    let (whole, tenth) = (tenths / 10, tenths % 10);
    let name = UNITS.get(unit).copied().unwrap_or("PB");
    if tenth == 0 { format!("{whole} {name}") } else { format!("{whole}.{tenth} {name}") }
}

fn size(file: &LocalFile) -> anyhow::Result<u64> {
    Ok(match &file.source {
        Source::File(path) => local::open_listed(path, file.id)?.metadata()?.len(),
        Source::Checked(checked) => {
            place::open_beneath(&checked.root, &checked.relative)?.0.metadata()?.len()
        }
        Source::Bytes(bytes) => bytes.len() as u64,
    })
}

/// `file`'s SHA-256 and the bytes it was read from, from one read of it.
fn hash_sized(file: &LocalFile) -> anyhow::Result<(String, u64)> {
    let mut hasher = Sha256::new();
    let mut reader = open(file)?;
    let mut buffer = vec![0u8; 1 << 20];
    let mut bytes = 0u64;
    loop {
        let read = reader.read(&mut buffer)?;
        if read == 0 {
            break;
        }
        bytes = bytes.saturating_add(read as u64);
        hasher.update(&buffer[..read]);
    }
    Ok((hasher.finalize().iter().map(|byte| format!("{byte:02x}")).collect(), bytes))
}

fn hash(file: &LocalFile) -> anyhow::Result<String> {
    hash_sized(file).map(|(sha256, _)| sha256)
}

#[cfg(test)]
#[path = "sync_cli_checked_source_tests.rs"]
mod checked_source_tests;

#[cfg(test)]
#[path = "sync_cli_drain_tests.rs"]
mod drain_tests;
