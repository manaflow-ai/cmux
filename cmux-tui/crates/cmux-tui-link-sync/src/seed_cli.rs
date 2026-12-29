//! `cmux link seed push --socket PATH LOCAL REMOTE [--since-last]` puts a
//! project on a Cloud machine the way design/cloud.md ("Getting the project
//! onto the machine") says: a git folder with a GitHub remote is seeded
//! (`git-seed-v1`: the machine clones the remote, this Mac sends one bundle
//! of what the remote lacks, [`super::seed::plan`]); everything else takes
//! the streamed copy (`cmux link sync push`, [`super::sync_cli`]).
//!
//! A full push falls back to the copy when the plan does ([`plan::Fallback`]),
//! when the machine does not serve `git-seed-v1`, and when the machine
//! answers `seed.needs_github` (with the App's `install_url`, so the app can
//! offer the install while the chat goes on), `seed.base_missing` (after one
//! more try from the remote default branch's tip) or `seed.clone_failed`. A
//! folder the failed seed made on the machine is removed before the copy.
//! `--seed-only` (a Cloud chat start) never falls back: it answers
//! `seed_refused` with the reason in words, `fallback_code`, and what the
//! copy would send (`copy_files`, `copy_bytes`), and writes nothing, so the
//! person decides whether the copy goes.
//!
//! A full push with no `--head-first` (Move to Cloud's) projects the folder first
//! (`sync_cli/project.rs`, as a new Cloud chat's folder is): the machine mounts a
//! stat-only manifest and reads each file's bytes from this Mac on first use, so
//! the chat moves at once whatever the folder's size. Projection off, a machine
//! without `projection-v1` or a projection that fails seeds or copies as below; the
//! last two are never silent: the answer line's `projection_fallback` (`code`, `why`)
//! and a `{"progress":{"phase":"projection_fallback"}}` line on stderr say why.
//! `--since-last` of a projected folder projects it again as it is now.
//!
//! `--since-last` sends only what changed since this Mac's last push of the
//! same folder to the same machine folder ([`record`]): a delta bundle after
//! a seed (nothing at all when nothing changed), or a re-push of the copy
//! (whose own record makes it incremental) after a copy. It never falls back
//! to a full copy: no record is `seed.no_previous`, and the machine's
//! `seed.since_mismatch` and `seed.machine_changed` are errors.
//!
//! The bundle is uploaded through `fs-v1` beside REMOTE
//! (`REMOTE/../.cmux-seed-<id>.bundle`, inside the machine's fs roots), or
//! through the content-addressed store when one is on (`--store
//! PLATFORM|default`, the cmux credential on stdin, as `cmux link sync push`
//! takes it) and the machine fetches from it ([`sync_cli::upload`]), then
//! `git.seed.start` runs the seed as a job on the machine, and the job is
//! read with one `git.seed.status` request every [`STATUS_EVERY`] until it
//! ends or [`SEED_DEADLINE`] passes. That wait is inside this process. A start
//! the machine refuses with `seed.filling` (another seed of the folder still
//! fills its checkout) is tried again on the same beat until that fill ends.
//!
//! A start-chat copy ([`push`] with the chat's subpath; `--head-first SUBPATH` on the
//! command line, `""` for the folder itself) asks for the head first
//! (`head_first`, a whole seed without this Mac's sparse patterns or LFS): the machine
//! checks out the root's files, the harness folders and the chat's folder, marks
//! them on its sync barrier and says `head_ready: true`, then fills the rest
//! under that barrier. The push answers at `head_ready` with `"filling":true`,
//! so the chat opens while the machine fills; a machine that never says
//! `head_ready` (an older build, or a head it will not mark) is waited for until
//! `done` as before. The [`record`] of such a push keeps the job's id
//! (`filling`): a later `--since-last` waits for that job to be done before it
//! sends a delta, since the machine refuses a delta into a checkout that is not
//! whole yet; a job the machine forgot counts as done only when the folder's sync
//! barrier says ready and no fill marker is left.
//!
//! A start-chat copy of a folder the machine has nothing of opens at its head too, when
//! the machine serves `git-seed-hold-v2` ([`held`]): the machine holds the folder's sync
//! barrier, this Mac sends the head, the machine marks it, and a detached `cmux link seed
//! copy-rest` sends the rest and ends the hold. Its record keeps the hold's job as
//! `filling` the same way.
//!
//! `cmux link seed clone --socket PATH --repo OWNER/NAME [--ref REF] REMOTE`
//! clones a GitHub repository on the machine with no folder of this Mac.
//!
//! `cmux link seed pull --socket PATH LOCAL REMOTE [--or-copy]` brings the
//! seeded folder's changes back as a diff, merged against the [`record`]
//! ([`pull`]); `--or-copy` (Bring Back Local) pulls a folder that was copied
//! instead as `cmux link sync pull` does.
//!
//! Output: progress on stderr as JSON lines, `{"progress":{"phase":"upload",
//! "bytes_done","bytes_total"}}` while the bundle goes, then
//! `{"progress":{"phase":clone|fetch|bundle|checkout|submodules|lfs,
//! "bytes_done","objects","objects_total"}}` from the machine (the copy's own
//! lines, `{"progress":{"files_done",...}}`, for a copy, after one
//! `{"progress":{"phase":"copy","fallback_code","install_url"?}}` saying why
//! a seed copied instead). One JSON line on
//! stdout: `{"ok":true,"mode":"seed"|"delta"|"copy","unchanged":bool,
//! "bundle_bytes":N,"head":SHA|null,"work":SHA|null,"skipped_files":[{"path",
//! "kind","why"}],"filling"?:true}`, a copy adding `"copy":{the sync summary}` and a fallback
//! `"fallback_code"`, `"fallback_why"` and `"install_url"` (needs_github);
//! a clone `{"ok":true,"mode":"clone","head","head_ref"}`. Exit 0. A failure
//! is `{"ok":false,"error","error_code","install_url"?}`, exit 1; bad usage
//! exits 64.

mod held;
mod hop;
mod link_speed;
mod promote;
mod pull;
mod record;
mod route;

pub use hop::{
    abandon as hop_abandon, hop_bulk, hop_frozen, land, many_stashes, started as hop_started,
};
pub use promote::refusal as promote_refusal;
pub use pull::bring_back;

use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use cmux_json::JsonSet as _;
use serde_json::{Value, json};

use super::seed::plan::{self, Fallback, FallbackCode, Planned, PreviousSeed};
use super::seed::snapshot;
use super::{machine_gate, sync_cli};
use record::{Kept, Record};
use sync_cli::SeedBase;

const USAGE: &str = "usage: cmux link seed push --socket PATH LOCAL_FOLDER REMOTE_FOLDER \
[--since-last | --seed-only | --head-first SUBPATH] [--store PLATFORM|default] [--allow-large]
       (--store: the bundle through the content-addressed store, the cmux credential on stdin)
       cmux link seed clone --socket PATH --repo OWNER/NAME [--ref REF] REMOTE_FOLDER
       cmux link seed pull --socket PATH LOCAL_FOLDER REMOTE_FOLDER \
[--or-copy | --base-head SHA --base-index SHA --base-work SHA] [--store PLATFORM|default]
       cmux link seed fetch --socket PATH NEW_LOCAL_FOLDER REMOTE_FOLDER [--adopt] [--find-root] \
[--store PLATFORM|default]
       cmux link seed move --from-socket PATH --socket PATH [LOCAL_FOLDER] FROM_FOLDER TO_FOLDER
       cmux link seed promote (--socket PATH [--store PLATFORM|default] | --undo) LOCAL_FOLDER \
REMOTE_FOLDER
       cmux link seed promote --status [--socket PATH] [--json] LOCAL_FOLDER REMOTE_FOLDER
       (--store on pull, fetch and promote: the store whose root a promoted or candidate
        folder keeps alive, the cmux credential on stdin)";

/// Longest time between two `git.seed.status` requests (the first waits are shorter:
/// [`super::spans::PollWait`]).
const STATUS_EVERY: Duration = Duration::from_millis(500);
/// How long a `git.seed.status` asks the machine to hold its answer while the job runs
/// (cmux-tui-core `git_seed::job`): it answers as soon as the job ends or reaches its head,
/// so a seed's end costs no poll sleep and no extra request. A machine that answers without
/// `waited` is older, and is paused for between requests as before.
pub const STATUS_HOLD_MS: u64 = 500;
/// Longest a seed job is waited for (a first clone of a big repository).
const SEED_DEADLINE: Duration = Duration::from_secs(45 * 60);
/// Least time between two progress lines.
const PROGRESS_EVERY: Duration = Duration::from_millis(250);

/// A push or clone that did not happen: its code and message, and the
/// GitHub App's install link when the machine had no way into the
/// repository.
#[derive(Debug)]
pub struct SeedError {
    code: String,
    message: String,
    install_url: Option<String>,
    /// A `--seed-only` refusal: what a copy would have sent instead.
    refused: Option<Refused>,
}

/// Why a `--seed-only` push did not copy, and what the copy would send.
#[derive(Clone, Debug)]
struct Refused {
    fallback_code: String,
    files: u64,
    bytes: u64,
}

impl SeedError {
    fn new(code: impl Into<String>, message: impl Into<String>) -> Self {
        Self { code: code.into(), message: message.into(), install_url: None, refused: None }
    }

    /// A machine call or upload that failed, coded as the copy codes it.
    fn of(error: &anyhow::Error) -> Self {
        if let Some(seed) = error.downcast_ref::<Self>() {
            return Self {
                install_url: seed.install_url.clone(),
                refused: seed.refused.clone(),
                ..Self::new(&seed.code, &seed.message)
            };
        }
        let (code, message) = sync_cli::push_failure(error);
        Self::new(code, message)
    }

    fn line(&self) -> Value {
        let mut line = json!({"ok": false, "error": self.message, "error_code": self.code});
        if let Some(url) = &self.install_url {
            line.set("install_url", json!(url));
        }
        if let Some(refused) = &self.refused {
            line.set("fallback_code", json!(refused.fallback_code));
            line.set("copy_files", json!(refused.files));
            line.set("copy_bytes", json!(refused.bytes));
        }
        line
    }
}

impl std::fmt::Display for SeedError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(formatter, "{}: {}", self.code, self.message)
    }
}

impl std::error::Error for SeedError {}

/// The error code of a failed [`push`] or [`push_since_last`].
pub fn failure_code(error: &anyhow::Error) -> String {
    SeedError::of(error).code
}

/// The message of a failed push, without its code: a caller that names the code beside it
/// (`--sync`'s "the folder's last changes: …") never shows it twice, as `{error:#}` of a
/// [`SeedError`] (`code: message`) did.
pub fn failure_message(error: &anyhow::Error) -> String {
    SeedError::of(error).message
}

/// The answer line of a failed [`push`]: its code and message, and for a
/// refused seed its `fallback_code` and what a copy would send.
/// Keeps the machine's state, the answer's `base`, as this folder's record.
pub fn keep_record(
    local: &Path,
    remote: &str,
    machine: Option<String>,
    url: Option<String>,
    summary: &Value,
) {
    pull::keep(local, remote, machine, url, summary);
}

/// Why the machine folder `remote` holds only part of its files, if any.
pub fn partial_reason(socket: &Path, remote: &str) -> Result<Option<String>, SeedError> {
    pull::partial_reason(socket, remote)
}

/// Whether this Mac has a seed record for `(local, remote)` and whether it is promoted.
pub fn is_promoted_record(local: &Path, remote: &str) -> Option<bool> {
    record::load(local, remote).ok().flatten().map(|kept| kept.promoted.is_some())
}

pub fn failure(error: &anyhow::Error) -> Value {
    SeedError::of(error).line()
}

/// What a push did.
#[derive(Debug)]
pub struct Pushed {
    /// `seed`, `delta` or `copy`.
    pub mode: &'static str,
    pub unchanged: bool,
    pub bundle_bytes: u64,
    pub head: Option<String>,
    pub work: Option<String>,
    pub skipped_files: Value,
    /// The copy's summary line.
    pub copy: Option<Value>,
    /// Why a full push copied instead of seeding.
    pub fallback: Option<SeedError>,
    /// The machine answered at the seed's head and still fills the rest.
    pub filling: bool,
    /// `projected`: the machine's answer to the projection (`sync_cli/project.rs`).
    pub projected: Option<Value>,
    /// A projection that was tried and fell back to this seed or copy: why, never silent.
    pub projection_fallback: Option<sync_cli::project::Fallback>,
}

impl Pushed {
    pub fn json(&self) -> Value {
        let mut line = json!({
            "ok": true,
            "mode": self.mode,
            "unchanged": self.unchanged,
            "bundle_bytes": self.bundle_bytes,
            "head": self.head,
            "work": self.work,
            "skipped_files": self.skipped_files,
        });
        if let Some(copy) = &self.copy {
            line.set("copy", copy.clone());
        }
        if self.filling {
            line.set("filling", json!(true));
        }
        if let Some(projected) = &self.projected {
            line.set("projected", projected.clone());
        }
        if let Some(fell) = &self.projection_fallback {
            line.set("projection_fallback", fell.json());
        }
        if let Some(fallback) = &self.fallback {
            line.set("fallback_code", json!(fallback.code));
            line.set("fallback_why", json!(fallback.message));
            if let Some(url) = &fallback.install_url {
                line.set("install_url", json!(url));
            }
        }
        line
    }
}

pub fn run(args: &[String]) -> i32 {
    if matches!(args.first().map(String::as_str), None | Some("-h" | "--help" | "help")) {
        println!("{USAGE}");
        return if args.is_empty() { 64 } else { 0 };
    }
    // The held copy's own child ([`held::copy_rest`]), never typed by a person.
    match args.iter().map(String::as_str).collect::<Vec<_>>().as_slice() {
        ["copy-rest", "--socket", socket, "--job", job, local, remote] => {
            return held::copy_rest(Path::new(socket), job, Path::new(local), remote, false);
        }
        ["copy-rest", "--socket", socket, "--job", job, "--spare", local, remote] => {
            return held::copy_rest(Path::new(socket), job, Path::new(local), remote, true);
        }
        _ => {}
    }
    // A folder from one machine to another as git, this Mac's folder untouched ([`hop`]): both
    // passes at once, as `cmux link agent move --sync relay [--sync-seed-local]` runs them.
    // LOCAL_FOLDER names the folder a seed from this Mac put on the first machine; without it
    // the folder goes from the first machine's upstream (or back to the second's own record).
    let moving = match args.iter().map(String::as_str).collect::<Vec<_>>().as_slice() {
        ["move", "--from-socket", from, "--socket", to, local, from_root, to_root] => {
            Some((*from, *to, Some(*local), *from_root, *to_root))
        }
        ["move", "--from-socket", from, "--socket", to, from_root, to_root] => {
            Some((*from, *to, None, *from_root, *to_root))
        }
        _ => None,
    };
    if let Some((from, to, local, from_root, to_root)) = moving {
        let (from, to, local) = (Path::new(from), Path::new(to), local.map(Path::new));
        let (from_root, to_root) = (from_root.trim_end_matches('/'), to_root.trim_end_matches('/'));
        // One person's move from a shell: its own owner, apart from any chat's.
        let owner = "cli";
        let moved = hop_bulk(from, from_root, to, to_root, local, owner)
            .and_then(|()| hop_frozen(from, from_root, to, to_root, local, owner))
            .and_then(|()| land(local, to_root, owner));
        return match moved {
            Ok(_) => {
                println!("{}", json!({"ok": true, "mode": "seed"}));
                0
            }
            Err(error) => {
                println!("{}", SeedError::of(&error).line());
                1
            }
        };
    }
    let value_flags = [
        "--socket",
        "--repo",
        "--ref",
        "--head-first",
        "--store",
        "--base-head",
        "--base-index",
        "--base-work",
    ];
    let (args, allow_large) = sync_cli::size_cap::take_allow_large(args, &value_flags);
    let Some(command) = parse(&args) else {
        eprintln!("{USAGE}");
        return 64;
    };
    // A copy past the size limits goes whole only when asked; else as a first pass ([`sync_cli::size_cap`]).
    if allow_large
        && let Command::Push { local, .. } = &command
        && let Err(error) = sync_cli::size_cap::allow(local)
    {
        println!("{}", SeedError::new("sync_failed", format!("{error:#}")).line());
        return 1;
    }
    // The store a push sends through, and whose root a promote or a Bring Back of a promoted
    // or candidate folder keeps alive (RFD 0206 option 3, `sync_cli::keep_root_alive`).
    if let Some(store) = command.store()
        && let Err(error) = sync_cli::store_from_stdin(store, &mut std::io::stdin().lock())
    {
        println!("{}", SeedError::new("unauthorized", error).line());
        return 1;
    }
    let answer = match command {
        Command::Pull { socket, local, remote, base, .. } => {
            let (mut line, code) = pull::run(&socket, &local, &remote, base);
            // Where the pull went (`pull.read_here`, each git and machine request), as push reports it:
            // Bring Back's pre-freeze pull shows it under the move's `sync` step.
            if code == 0 {
                line.set("sync_phases", super::spans::take());
            }
            println!("{line}");
            return code;
        }
        Command::Promote { socket, local, remote, status: Some(json), .. } => {
            let answer = promote::status(socket.as_deref(), &local, &remote);
            match &answer {
                Ok(line) if json => println!("{line}"),
                Ok(line) => println!("{}", promote::human(line, &local)),
                Err(error) if json => println!("{}", error.line()),
                Err(error) => eprintln!("{} ({})", error.message, error.code),
            }
            return if answer.is_ok() { 0 } else { 1 };
        }
        Command::Promote { socket, local, remote, undo, status: None, .. } => {
            let (line, code) = promote::run(socket.as_deref(), &local, &remote, undo);
            println!("{line}");
            return code;
        }
        Command::Fetch { socket, local, remote, adopt, find_root, .. } => {
            let (line, code) = crate::host::seed_fetch(&socket, &local, &remote, adopt, find_root);
            println!("{line}");
            return code;
        }
        Command::Push { socket, local, remote, since_last, seed_only, head_first, .. } => {
            let pushed = if since_last {
                push_since_last(&socket, &local, &remote)
            } else if seed_only {
                push_seed_only(&socket, &local, &remote, head_first.as_deref())
            } else if head_first.is_none() {
                match project_first(&socket, &local, &remote) {
                    Ok(projected) => Ok(projected),
                    Err(fell) => push(&socket, &local, &remote, None).map(|mut pushed| {
                        pushed.projection_fallback = fell;
                        pushed
                    }),
                }
            } else {
                push(&socket, &local, &remote, head_first.as_deref())
            };
            pushed
                .map(|pushed| {
                    let mut line = pushed.json();
                    line.set("sync_phases", super::spans::take());
                    line
                })
                .map_err(|error| SeedError::of(&error).line())
        }
        Command::Clone { socket, repo, git_ref, remote } => {
            clone(&socket, &repo, git_ref.as_deref(), &remote).map_err(|error| error.line())
        }
    };
    match answer {
        Ok(line) => {
            println!("{line}");
            0
        }
        Err(line) => {
            println!("{line}");
            1
        }
    }
}

#[path = "seed_cli/parse.rs"]
mod parse_args;
use parse_args::*;

/// The machine as `identify` describes it.
struct Machine<'a> {
    socket: &'a Path,
    /// Its store id, when `identify` answered.
    id: Option<String>,
    /// False when it is another build without `git-seed-v1`.
    seeds: bool,
    /// It serves `git-seed-hold-v2` ([`held`]).
    holds: bool,
    /// It serves `git-seed-carry-v1`: a fresh folder takes this Mac's pack of the base instead
    /// of a clone ([`plan_carry`]).
    carries: bool,
    /// It serves `git-seed-borrow-v1`: it says whether a fresh folder would borrow its warm
    /// mirror, so this Mac skips a pack the machine would drop ([`borrows_there`]).
    borrows: bool,
}

impl<'a> Machine<'a> {
    /// Refuses a machine too old for `fs-v1` (`machine_outdated`).
    fn read(socket: &'a Path) -> Result<Self, SeedError> {
        // The first contact after a lease waits for the link (`machine_gate::reach`).
        let identity = machine_gate::reach(socket)
            .map_err(|unreached| SeedError::new("sync_failed", unreached.to_string()))?;
        let lacks = |capability: &str| machine_gate::outdated_identity(&identity, &[capability]);
        if let Some(outdated) = lacks(cmux_tui_git::fs_ops::FS_CAPABILITY) {
            // `machine_outdated` only for an older build: a current one that does not serve
            // `fs-v1` on this connection names it instead (an update would change nothing).
            let outdated = outdated.judged(socket);
            return Err(SeedError::new(outdated.code(), outdated.message()));
        }
        let seeds = lacks(cmux_tui_git::git_seed::GIT_SEED_CAPABILITY).is_none();
        let holds = lacks(cmux_tui_git::git_seed::GIT_SEED_HOLD_CAPABILITY).is_none();
        let carries = lacks(cmux_tui_git::git_seed::GIT_SEED_CARRY_CAPABILITY).is_none();
        let borrows = lacks(cmux_tui_git::git_seed::GIT_SEED_BORROW_CAPABILITY).is_none();
        let id = identity.get("session_id").and_then(Value::as_str).map(str::to_owned);
        Ok(Self { socket, id, seeds, holds, carries, borrows })
    }

    fn outdated() -> SeedError {
        SeedError::new(
            machine_gate::OUTDATED,
            "the machine runs an older cmux-tui without git-seed-v1; update the machine",
        )
    }
}

/// A seeded or copied folder whose chat moved on with it, `.git` byte for byte, from the machine at `from`
/// (`from_root`) to the one at `to` (`to_root`; `cmux link agent move --sync relay`): this Mac's
/// record of `local` follows, so Bring Back Local from the new machine merges against the same
/// seed. False when there is no record, or it is of another machine than `from`.
pub fn follow(
    local: &Path,
    from_root: &str,
    to_root: &str,
    from: &Path,
    to: &Path,
) -> anyhow::Result<bool> {
    let local = std::fs::canonicalize(local)?;
    let Some(mut kept) = record::load(&local, from_root)? else { return Ok(false) };
    let id = |socket: &Path| {
        machine_gate::reach(socket).ok()?.get("session_id")?.as_str().map(str::to_owned)
    };
    if kept.machine.is_some() {
        let source = anyhow::Context::context(
            id(from),
            "the first machine did not say which machine it is",
        )?;
        if kept.machine.as_deref() != Some(source.as_str()) {
            return Ok(false);
        }
    }
    kept.machine =
        Some(anyhow::Context::context(id(to), "the new machine did not say which machine it is")?);
    // A copied folder's Bring Back Local merges against the copy's own base (`link-sync`), which
    // the relay's copy of the machine's record still matches.
    if kept.mode == Kept::Copy {
        sync_cli::carry_base(&local, from_root, to_root)?;
    }
    record::save(&local, to_root, &kept)?;
    Ok(true)
}

/// A full push: the seed, else the copy (module docs). With `head_first` (the
/// chat's folder below `local`, empty for `local` itself) a seed answers once
/// the machine has the head in place, `filling` while it fills the rest.
pub fn push(
    socket: &Path,
    local: &Path,
    remote: &str,
    head_first: Option<&str>,
) -> anyhow::Result<Pushed> {
    push_full(socket, local, remote, head_first, true)
}

/// [`push`] with `--seed-only`: a seed the plan or the machine refuses is
/// `seed_refused`, with the reason and what a copy would send, and nothing
/// goes; the person decides whether the copy goes (the App asks).
pub fn push_seed_only(
    socket: &Path,
    local: &Path,
    remote: &str,
    head_first: Option<&str>,
) -> anyhow::Result<Pushed> {
    push_full(socket, local, remote, head_first, false)
}

fn push_full(
    socket: &Path,
    local: &Path,
    remote: &str,
    head_first: Option<&str>,
    copy_ok: bool,
) -> anyhow::Result<Pushed> {
    let machine = Machine::read(socket)?;
    let local = std::fs::canonicalize(local).map_err(|error| {
        SeedError::new("sync_failed", format!("cannot open {}: {error}", local.display()))
    })?;
    let fallback = match seed_full(&machine, &local, remote, head_first) {
        Ok(pushed) => return Ok(pushed),
        Err(Attempt::Failed(error)) => return Err(error.into()),
        Err(Attempt::Fallback(why)) => why,
    };
    if !copy_ok {
        return Err(refusal(&local, fallback).into());
    }
    // The copy's own lines follow; this one says why, so the card can tell
    // the person (and offer the App install) while the copy runs.
    let mut announce = json!({"phase": "copy", "fallback_code": fallback.code});
    if let Some(url) = &fallback.install_url {
        announce.set("install_url", json!(url));
    }
    eprintln!("{}", json!({ "progress": announce }));
    if let Some(subpath) = head_first
        && let Some(hold) = held::take(&machine, &local, remote, subpath)?
    {
        return held::copy(&machine, &local, remote, subpath, hold, Some(fallback), false);
    }
    copy(&machine, &local, remote, Some(fallback))
}

/// The `--seed-only` answer for a seed refused with `fallback`: its reason in
/// words, then what a copy would send ([`sync_cli::copy_estimate`]).
fn refusal(local: &Path, fallback: SeedError) -> SeedError {
    let estimate = sync_cli::copy_estimate(local);
    let (files, bytes) = estimate.as_ref().map_or((0, 0), |(files, bytes)| (*files, *bytes));
    let what = match &estimate {
        Ok(_) => format!(
            "copying the folder instead would send {} ({})",
            sync_cli::files_text(files),
            sync_cli::bytes_text(bytes)
        ),
        Err(error) => format!("its size could not be read: {error:#}"),
    };
    SeedError {
        code: "seed_refused".to_string(),
        message: format!("The machine can't clone this folder: {}; {what}", fallback.message),
        install_url: fallback.install_url.clone(),
        refused: Some(Refused { fallback_code: fallback.code, files, bytes }),
    }
}

/// Move to Cloud's full push (`cmux link seed push LOCAL REMOTE`, no `--head-first`): the folder
/// is projected (`sync_cli/project.rs`) when projected moves are on (the default; `cmux link
/// project moves off` turns them off) and the machine serves it, as a new Cloud chat's folder is, so
/// the chat moves at once whatever the folder's size or whether it is a git repository, its files
/// read from this Mac on first use while the git carry and the bulk copy fill the tree behind. An
/// error with no fallback when it was not tried; with one ([`sync_cli::project::Fallback`], said on
/// stderr and carried on the answer line) when it failed: the seed or copy goes as before. A seed record of an earlier push of the
/// folder there is dropped, so neither `--since-last` nor Bring Back Local builds on it.
fn project_first(
    socket: &Path,
    local: &Path,
    remote: &str,
) -> Result<Pushed, Option<sync_cli::project::Fallback>> {
    if !sync_cli::project::moves_enabled() {
        return Err(None);
    }
    let Ok(local) = std::fs::canonicalize(local) else {
        return Err(None);
    };
    if route::enabled() && !routed_to_projection(&local) {
        return Err(None);
    }
    let key = sync_cli::project::move_key(remote);
    match sync_cli::project::outcome(sync_cli::project::restart(socket, &local, remote, &key)) {
        Ok(answer) => {
            let _ = record::forget(&local, remote);
            Ok(projected(&answer))
        }
        Err(fell) => {
            if let Some(fell) = &fell {
                fell.announce("cmux link seed push", &local);
            }
            Err(fell)
        }
    }
}

/// With [`route::enabled`]: whether the estimate over this Mac's uplink routes the folder to a
/// projection (RFD 0066 piece 9). A whole snapshot is not built yet (RFD 0066 pieces 2-3), so
/// that route, and an estimate that fails, leave the seed or copy to go as before. The
/// snapshot behind a listing-first route is not built yet either: the line says when the
/// laptop could sleep once it is.
fn routed_to_projection(local: &Path) -> bool {
    let Ok(estimate) = sync_cli::estimate::of_folder(local) else {
        return false;
    };
    // A rate this Mac never measured is the router's conservative default.
    let uplink = if estimate.measured { estimate.rate } else { route::DEFAULT_UPLINK };
    let mut route = route::choose(estimate.folder_bytes, estimate.folder_files, uplink);
    // A listing cut short counts at least this much: never a whole snapshot.
    if !estimate.complete && route == route::Route::WholeSnapshot {
        route = route::Route::ListingFirstSnapshotBehind;
    }
    let sleep = route::sleep_minutes(estimate.folder_bytes, uplink);
    eprintln!(
        "cmux link seed push: route {route:?} ({}, {} files, uplink {uplink} B/s{}; the laptop could sleep in {sleep} min once a snapshot uploads behind)",
        sync_cli::bytes_text(estimate.folder_bytes),
        estimate.folder_files,
        if estimate.measured { "" } else { ", default rate: none measured" },
    );
    route != route::Route::WholeSnapshot
}

/// A push that projected: the machine's answer to it.
fn projected(answer: &Value) -> Pushed {
    Pushed {
        mode: "projected",
        unchanged: false,
        bundle_bytes: 0,
        head: None,
        work: None,
        skipped_files: Value::Array(Vec::new()),
        copy: None,
        fallback: None,
        filling: false,
        projected: Some(answer.get("data").cloned().unwrap_or_default()),
        projection_fallback: None,
    }
}

/// `--since-last` of a folder [`project_first`] projected: projected again, as it is now (the
/// chat may have changed it since, until the move froze it), in place of the older manifest. It
/// never falls back to a copy, which would write the whole folder into the projection.
fn project_again(socket: &Path, local: &Path, remote: &str, key: &str) -> anyhow::Result<Pushed> {
    let failed = |why: String| {
        SeedError::new(
            "sync_failed",
            format!("{} could not be projected again: {why}", local.display()),
        )
    };
    match sync_cli::project::restart(socket, local, remote, key) {
        Ok(Ok(answer)) => Ok(projected(&answer)),
        Ok(Err(why)) => Err(failed(format!("{why:?}")).into()),
        Err(error) => Err(failed(format!("{error:#}")).into()),
    }
}

/// [`push`] with `--since-last` (module docs), for `cmux link agent move
/// --sync seed` too. Its errors' codes are [`failure_code`]'s. A folder the last push projected
/// is projected again ([`project_again`]).
pub fn push_since_last(socket: &Path, local: &Path, remote: &str) -> anyhow::Result<Pushed> {
    // A promoted folder (RFD 0206 option 3) is the Cloud copy's now: refused before the
    // deleted-source answer below, and before anything dials.
    if let Some(refused) = promote::refusal(local, remote) {
        return Err(refused);
    }
    // A deleted source says so, as `cmux link sync push` does, and leaves the Cloud copy as it
    // is (RFD 0206): never a bare "cannot open".
    let canonical = std::fs::canonicalize(local).map_err(|error| {
        if error.kind() == std::io::ErrorKind::NotFound {
            return sync_cli::source_folder_missing(local);
        }
        SeedError::new("sync_failed", format!("cannot open {}: {error}", local.display())).into()
    })?;
    let machine = Machine::read(socket)?;
    if let Some(on) = sync_cli::project::projected_at(machine.id.as_deref(), remote)
        && on.local == canonical
        && machine.id.as_deref().unwrap_or_default() == on.machine
    {
        return project_again(socket, &canonical, remote, &on.chat);
    }
    let local = canonical;
    let no_previous = |why: &str| SeedError::new("seed.no_previous", why);
    let Some(mut record) = record::load(&local, remote)? else {
        return Err(no_previous("this Mac never pushed this folder to that machine folder").into());
    };
    if let (Some(was), Some(now)) = (&record.machine, &machine.id)
        && was != now
    {
        return Err(no_previous("the last push of this folder went to another machine").into());
    }
    if record.mode == Kept::Copy {
        // A held copy that answered at its head: its rest must be in before this one
        // writes over the folder.
        if record.filling.is_some() {
            let partial = match settle(&machine, remote, &mut record) {
                Ok(()) => false,
                Err(error) if error.code == PARTIAL => true,
                Err(error) => return Err(error.into()),
            };
            record.filling = None;
            let _ = record::save(&local, remote, &record);
            if partial {
                return resume_partial(&machine, &local, remote);
            }
        } else if pull::partial_reason(machine.socket, remote)?.is_some() {
            // No fill to wait on, yet the machine folder is still partial (its copy ended short,
            // then a promote and its `--undo` came between): the push resumes it all the same,
            // so it deletes nothing there.
            return resume_partial(&machine, &local, remote);
        }
        return copy(&machine, &local, remote, None);
    }
    if !record.stash_known {
        return Err(no_previous(
            "the older seed record has no refs/stash baseline; seed the folder again before moving",
        )
        .into());
    }
    if !machine.seeds {
        return Err(Machine::outdated().into());
    }
    // The full seed answered at its head: its fill must be done before a delta builds on it.
    if record.filling.is_some() {
        // Read before any shortcut: an unchanged delta never reaches the machine's own check.
        settle(&machine, remote, &mut record)?;
        let _ = record::save(&local, remote, &record);
    }
    let (Some(head), Some(index), Some(work)) = (record.head, record.index, record.work) else {
        return Err(no_previous("the last seed's record is incomplete").into());
    };
    let bundle = LocalBundle::new()?;
    let previous = PreviousSeed { head, index, work, stash: record.stash };
    let planned =
        super::spans::time("seed.plan_since", || plan::plan_since(&local, &bundle.file, &previous))
            .map_err(|fallback| {
                let code = match fallback.code {
                    FallbackCode::NoPrevious => "seed.no_previous".to_string(),
                    code => format!("seed.{}", code.as_str()),
                };
                SeedError::new(code, fallback.why)
            })?;
    if planned.unchanged {
        return Ok(seeded("delta", &planned, &Ended::Done(Value::Null)));
    }
    let ended = run_seed(machine.socket, machine.id.as_deref(), remote, &planned, &bundle, None)?;
    keep_seed(&machine, &local, remote, &planned, ended.filling());
    Ok(seeded("delta", &planned, &ended))
}

/// A held copy's job that ended short of whole because its source folder was gone
/// (cmux-tui-core `git_seed::hold`): the machine folder reads ready with what landed.
const PARTIAL: &str = "seed.partial";

/// `--since-last` of a folder whose last held copy ended [`PARTIAL`] (RFD 0206; Leo,
/// 2026-11-25, #17: "it can go partial and resume whenever."): the source is back, so the
/// copy resumes through a new hold, as the next start's copy does, sending the head first
/// and the rest behind. The folder stays playable throughout (its partial note stays until
/// the rest lands, never failed), and the answer is `filling` as a start's is. A machine that
/// will not hold it gets the plain copy, whose whole sync clears the note too. Says it
/// resumes on stderr first, so a move's card shows a step instead of silence.
fn resume_partial(machine: &Machine<'_>, local: &Path, remote: &str) -> anyhow::Result<Pushed> {
    eprintln!("{}", json!({"progress": {"phase": "resume", "reason": "partial"}}));
    // The resume deletes nothing on the machine (RFD 0206 goal 5): what landed and what the chat
    // wrote there both stay, through the hold's head, its rest and the plain copy alike.
    if let Some(hold) = held::take(machine, local, remote, "")? {
        return held::copy(machine, local, remote, "", hold, None, true);
    }
    let summary = sync_cli::push_sparing(machine.socket, local, remote)?;
    Ok(copied(machine, local, remote, &summary, None, None))
}

/// Why a full seed did not happen.
enum Attempt {
    /// The copy goes instead.
    Fallback(SeedError),
    Failed(SeedError),
}

/// The machine answers that make a full push copy instead.
const FALLBACK_CODES: [&str; 4] =
    ["seed.needs_github", "seed.base_missing", "seed.clone_failed", "seed.unavailable"];

fn seed_full(
    machine: &Machine<'_>,
    local: &Path,
    remote: &str,
    head_first: Option<&str>,
) -> Result<Pushed, Attempt> {
    let from_plan = |fallback: Fallback| {
        Attempt::Fallback(SeedError::new(fallback.code.as_str(), fallback.why))
    };
    if !machine.seeds {
        return Err(Attempt::Fallback(Machine::outdated()));
    }
    let mut bundle = LocalBundle::new().map_err(Attempt::Failed)?;
    let mut planned =
        super::spans::time("seed.plan", || plan::plan(local, &bundle.file)).map_err(from_plan)?;
    plan_carry(machine, local, remote, &planned, &mut bundle);
    let existed = sync_cli::remote_kind(machine.socket, remote)
        .map_err(|error| Attempt::Failed(SeedError::of(&error)))?
        .is_some();
    let mut result =
        run_seed(machine.socket, machine.id.as_deref(), remote, &planned, &bundle, head_first);
    // The remote lacks the base (a force-push, a branch never pushed): once
    // more from the remote default branch's tip.
    if let Err(error) = &result
        && error.code == "seed.base_missing"
        && let Some(tip) = planned.bases.last().filter(|tip| **tip != planned.params.base).cloned()
    {
        planned = plan::plan_with_base(local, &bundle.file, &tip).map_err(from_plan)?;
        plan_carry(machine, local, remote, &planned, &mut bundle);
        result =
            run_seed(machine.socket, machine.id.as_deref(), remote, &planned, &bundle, head_first);
    }
    match result {
        Ok(ended) => {
            keep_seed(machine, local, remote, &planned, ended.filling());
            Ok(seeded("seed", &planned, &ended))
        }
        Err(error) if FALLBACK_CODES.contains(&error.code.as_str()) => {
            // What the seed left is not the copy's to build on.
            if !existed {
                let _ = sync_cli::delete_remote(machine.socket, remote);
            }
            Err(Attempt::Fallback(error))
        }
        Err(error) => Err(Attempt::Failed(error)),
    }
}

/// The base's pack beside the bundle when the machine serves `git-seed-carry-v1` and this Mac
/// may carry it (`seed::carry`); else none, and the machine clones. A failure here is never the
/// seed's: it only costs the clone it would have saved. None either when the machine says a
/// fresh `remote` would borrow its warm mirror ([`borrows_there`]): it would drop the pack.
fn plan_carry(
    machine: &Machine<'_>,
    local: &Path,
    remote: &str,
    planned: &Planned,
    bundle: &mut LocalBundle,
) {
    bundle.carry = None;
    if !machine.carries || !super::seed::carry::enabled() || planned.params.since.is_some() {
        return;
    }
    if machine.borrows
        && super::spans::time("seed.borrow_ask", || {
            borrows_there(&mut machine_calls(machine.socket), remote, &planned.params)
        })
    {
        return;
    }
    let out = bundle.folder.join("carry.pack");
    // The cap from the measured link speed to this machine ([`link_speed`]).
    let cap = link_speed::carry_cap(machine.id.as_deref().and_then(link_speed::rate));
    let packed = super::spans::time("seed.carry_pack", || {
        super::seed::carry::pack(local, &planned.params.base, &out, cap)
    });
    if let Ok(bytes) = packed {
        bundle.carry = Some((out, bytes));
    }
}

/// Whether the machine answers that a fresh seed of `remote` at the base would borrow its warm
/// mirror (`git.seed.borrowable`, `git-seed-borrow-v1`). Any refusal or other answer is `false`:
/// the pack goes as before.
fn borrows_there(call: &mut Call<'_>, remote: &str, params: &plan::SeedParams) -> bool {
    let asked = json!({
        "folder": remote, "url": params.url, "repo": params.repo, "base": params.base,
    });
    call("git.seed.borrowable", asked)
        .is_ok_and(|answer| answer.get("borrow").and_then(Value::as_bool) == Some(true))
}

/// [`settle_fill`] over the machine's own calls.
fn settle(machine: &Machine<'_>, remote: &str, record: &mut Record) -> Result<(), SeedError> {
    let mut whole = || checkout_whole(machine.socket, remote);
    settle_fill(
        &mut machine_calls(machine.socket),
        &mut status_wait(),
        &mut whole,
        record,
        deadline(),
    )
}

/// The streamed copy, kept as this folder's last push.
fn copy(
    machine: &Machine<'_>,
    local: &Path,
    remote: &str,
    fallback: Option<SeedError>,
) -> anyhow::Result<Pushed> {
    let summary = sync_cli::push(machine.socket, local, remote)?;
    Ok(copied(machine, local, remote, &summary, fallback, None))
}

/// A copy's answer, kept as this folder's last push; `filling` is the held copy's job
/// still sending the rest past its head ([`held`]).
fn copied(
    machine: &Machine<'_>,
    local: &Path,
    remote: &str,
    summary: &sync_cli::Summary,
    fallback: Option<SeedError>,
    filling: Option<&str>,
) -> Pushed {
    let record = Record {
        mode: Kept::Copy,
        machine: machine.id.clone(),
        url: None,
        head: None,
        index: None,
        work: None,
        stash: None,
        stash_known: false,
        filling: filling.map(str::to_owned),
        hop: None,
        snapshot: snapshot_base(local, remote),
        promoted: None,
    };
    // A record that could not be kept only makes the next --since-last
    // answer seed.no_previous; the copy itself is done.
    let _ = record::save(local, remote, &record);
    let line = summary.json();
    Pushed {
        mode: "copy",
        unchanged: summary.written == 0 && summary.deleted == 0,
        bundle_bytes: 0,
        head: None,
        work: None,
        skipped_files: line.get("skipped_files").cloned().unwrap_or_default(),
        copy: Some(line),
        fallback,
        filling: filling.is_some(),
        projected: None,
        projection_fallback: None,
    }
}

#[path = "seed_cli/runner.rs"]
mod runner;
use runner::*;

#[cfg(test)]
#[path = "seed_cli/tests.rs"]
mod tests;
