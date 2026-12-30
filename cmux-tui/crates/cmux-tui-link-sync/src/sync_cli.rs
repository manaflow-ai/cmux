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
pub mod fence;
pub mod fetch;
mod git_back;
mod hashes;
mod history;
mod left_note;
mod push_start;
mod summary;
pub use summary::Summary;
mod links;
mod listed;
mod local;
pub mod memory;
mod merge;
mod names;
mod packs;
mod place;
mod pull;
mod relay;
/// `cmux link sync relay`'s copy (`cmux link agent move --sync relay`).
pub use relay::relay;
mod fresh;
mod remote;
mod roots;
/// A promotion candidate's or promoted folder's store root, kept alive with no push (RFD 0206
/// option 3, step 4; [`roots::keep_alive`]).
pub use roots::keep_alive as keep_root_alive;

/// Seconds since 1970, 0 on a clock before it.
pub fn now_secs() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |since| since.as_secs())
}
mod seed_pull;
mod small_writes;
pub mod sync_back;
mod timings;

/// `cmux link seed pull`'s engine ([`super::seed_cli`] is its CLI).
pub use seed_pull::{
    Exported, SeedBase, SeedPulled, export_move_to, export_to,
    failure_code as seed_pull_failure_code, is_sha, seed_pull, still_as_recorded,
};
pub mod estimate;
pub mod live;
pub mod offload;
pub mod project;
pub mod project_back;
mod project_hot;
mod project_kept;
pub mod project_pin;
mod project_sync;
pub mod size_cap;
pub mod skips;
mod store;

pub use store::{Config as StoreConfig, configure as configure_store};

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

#[path = "sync_cli/parallel.rs"]
mod parallel;
use parallel::*;
pub use parallel::{PROGRESS_EVERY, Progress, progress_printer, push_failure};

pub fn run(args: &[String]) -> i32 {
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
        super::machine_gate::outdated(&socket, &[cmux_tui_git::fs_ops::FS_CAPABILITY])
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
pub enum Back {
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
pub fn pull_back(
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
pub fn pull_into(socket: &Path, local: &Path, remote_root: &str) -> Back {
    match pull::pull(socket, local, remote_root) {
        Ok(pull::Pulled::Done(summary)) => Back::Done(summary),
        Ok(pull::Pulled::Conflict(conflicts, reasons, _)) => Back::Conflict(conflicts, reasons),
        Err(error) => {
            Back::Failed { code: pull::failure_code(&error), error: format!("{error:#}") }
        }
    }
}

/// Daemon `ok: false` refusal, not a connection failure.
pub fn is_refusal(error: &anyhow::Error) -> bool {
    remote::refusal_code(error).is_some()
}

/// The machine's code for a refusal (`seed.filling`), None for any other error.
pub fn refusal_code(error: &anyhow::Error) -> Option<&str> {
    remote::refusal_code(error)
}

/// The error code of a failed push.
pub fn push_failure_code(error: &anyhow::Error) -> String {
    push_failure(error).0
}

/// Daemon call: `data` or refusal ([`push_failure_code`]).
pub fn machine_call(
    socket: &Path,
    cmd: &str,
    params: serde_json::Value,
) -> anyhow::Result<serde_json::Value> {
    Remote::connect(socket)?.call(cmd, params)
}

/// Moves `local`'s sync base from `from_root` to `to_root` ([`base::carry`]).
pub fn carry_base(local: &Path, from_root: &str, to_root: &str) -> anyhow::Result<bool> {
    base::carry(local, from_root, to_root)
}

pub fn remote_kind(socket: &Path, path: &str) -> anyhow::Result<Option<String>> {
    Remote::connect(socket)?.kind(path)
}

/// The file at `path` on the machine, read whole; None when it is not there.
pub fn remote_read(socket: &Path, path: &str) -> anyhow::Result<Option<Vec<u8>>> {
    Remote::connect(socket)?.read(path)
}

/// Copies a regular file (no symlink), making its folder.
pub fn copy_file(socket: &Path, local: &Path, target: &str) -> anyhow::Result<()> {
    let mut ignored = || {};
    copy_file_with_progress(socket, local, target, &mut ignored)
}

/// `progress` per remote write keeps the CLI's idle deadline alive.
pub fn copy_file_with_progress(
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

#[path = "sync_cli/upload.rs"]
mod upload_ops;
pub use upload_ops::{copy_folder_with_progress, upload};

/// Deletes a remote folder; already gone is fine.
pub fn delete_remote(socket: &Path, path: &str) -> anyhow::Result<()> {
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
/// ([`crate::host::platform_origin`]); credential: stdin line 1.
pub fn store_from_stdin(platform: &str, stdin: &mut dyn std::io::BufRead) -> Result<(), String> {
    let mut credential = String::new();
    if stdin.read_line(&mut credential).is_err() || credential.trim().is_empty() {
        return Err("--store needs the cmux credential on stdin".into());
    }
    let env = |name: &str| std::env::var(name).ok();
    let flag = (platform != "default").then_some(platform);
    let origin = crate::host::platform_origin(flag, &env)?;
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
pub fn push(socket: &Path, local: &Path, remote_root: &str) -> anyhow::Result<Summary> {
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
pub fn push_sparing(socket: &Path, local: &Path, remote_root: &str) -> anyhow::Result<Summary> {
    if let Some(refused) = super::seed_cli::promote_refusal(local, remote_root) {
        return Err(refused);
    }
    let mut printer = progress_printer();
    push_inner(socket, local, remote_root, &|_, _| true, false, true, None, Some(&mut printer))
}

/// [`push`] of the head's files at `subpath` (`cmux_git::harness_head::in_head`), its links
/// and targets, before the head is marked (`seed_cli`); lists only their folders. With
/// `spare_gone` it deletes nothing on the machine, as [`push_sparing`].
pub fn push_head(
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
pub fn heavy_folder(top: &Path, relative: &str) -> Option<(String, &'static str)> {
    local::heavy_folder(top, relative)
        .map(|folder| (format!("{folder}/"), skips::Why::Heavy.text()))
}

pub fn in_git(folder: &Path) -> bool {
    !matches!(local::GitDirs::of(folder), Ok(None))
}

/// Git top or None (also past `ceiling`); machine-named path, so no
/// system config, bare discovery, fsmonitor.
pub fn git_top(folder: &Path, ceiling: &std::ffi::OsStr) -> Option<PathBuf> {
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
pub fn is_dotgit(name: &str) -> bool {
    names::is_dotgit(name)
}

/// Files-only push for `cmux link access` ([`super::access_cli`]): `keep` refusals are
/// skipped; record at `REMOTE/.cmux-sync.json` even in git, no git state (never pulled in git).
pub fn push_kept(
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

#[path = "sync_cli/push_helpers.rs"]
mod push_helpers;
use push_helpers::*;
pub use push_helpers::{
    SEED_PROMOTED, TooBig, bytes_text, copy_estimate, files_text, promoted_error,
    source_folder_missing,
};

#[cfg(test)]
#[path = "sync_cli_checked_source_tests.rs"]
mod checked_source_tests;

#[cfg(test)]
#[path = "sync_cli_drain_tests.rs"]
mod drain_tests;

#[cfg(test)]
mod wave172_parity_tests;
