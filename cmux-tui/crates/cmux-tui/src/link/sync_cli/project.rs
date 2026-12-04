//! `cmux link project`: a Mac folder projected onto a Cloud machine, not copied (RFD 0007,
//! "projected folders"; Leo, 2026-11-17: "Big folders: projection is the chosen design;
//! build it next").
//!
//! Listed by the copy's rules ([`super::local::listed`]), sent as a stat-only manifest. The
//! machine mounts it (`projection-v1`, `cmux_tui_core::projection`): the first turn starts at
//! once, with every file, not a first pass. Bytes come from this Mac on first read; this
//! process serves over its own dial, redialing on drop (the machine never dials in), against
//! Cloud via `<socket>.quiet` so a dropped link never wakes a paused machine.
//!
//! On by default for local-folder chats (GitHub-repo chats clone on the machine);
//! `project disable` or `CMUX_PROJECTED_FOLDERS=0` turns it off.
//!
//! Agent writes stay in the upper layer until Bring Back. `sync pull` uses a base kept
//! here ([`keep_base`], survives redial; [`stand_in`] by size+mtime), so only remote changes
//! are hashed and local changes conflict; `project back` plans from upper layer and
//! whiteouts ([`super::project_back`]).
//!
//!     cmux link project serve|back|release|pins --socket S --at REMOTE FOLDER
//!     (serve [--name N]; release [--why archived|deleted]; pin|unpin ... FOLDER PATH, offline)
//!     cmux link project enable|disable|status
//!     cmux link project sync-back|read-only on|off|status FOLDER  (RFD 0211, [`super::sync_back`])

use std::collections::BTreeMap;
use std::io::{BufRead as _, BufReader, Write as _};
use std::os::unix::fs::{FileExt as _, FileTypeExt as _, MetadataExt as _};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

use anyhow::{Context as _, bail};
use cmux_projection::link::{Source, answer_asks, answer_asks_packed};
use cmux_projection::manifest::{Item, Kind, Manifest};
use cmux_projection::wire::{self, Part};
use serde_json::{Value, json};

use super::local::Source as Origin;
use super::local::{self, LocalFile};
use crate::link::seed::carry;
use cmux_tui_core::projection::PROJECTION_EXTEND_CAPABILITY;

#[path = "project_head.rs"]
mod head;

#[path = "project_fit.rs"]
mod fit;

/// How long a start waits for the machine to mount the folder.
const START_WAIT: Duration = Duration::from_secs(120);
/// How long a restart waits for the older server to exit.
const STOP_WAIT: Duration = Duration::from_secs(5);
/// How long the server keeps dialing a machine it cannot reach before it stops.
const GIVE_UP_AFTER: Duration = Duration::from_secs(6 * 60 * 60);
/// How often the server redials over a quiet socket: a refused quiet dial costs no platform call.
const QUIET_RETRY: Duration = Duration::from_millis(500);
/// The folder this process serves (`serve`), named on each of its dials as `from`.
static SERVED_FOLDER: std::sync::OnceLock<String> = std::sync::OnceLock::new();
/// The env switch that overrides the setting (`1`/`true` on, `0`/`false` off).
const ENV: &str = "CMUX_PROJECTED_FOLDERS";

/// A start's outcome when the folder is not projected: it goes as a copy, as before.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum NotProjected {
    /// Projection is off.
    Off,
    /// The folder is within the copy's limits: a copy is the right answer for it.
    Small,
    /// The machine does not serve `projection-v1`.
    Unserved,
}

/// Why a projection that was tried did not go, and the seed or copy went in its place: never
/// silent. The push's answer line carries it (`projection_fallback`), and a progress line on
/// stderr says it as it happens, so the app can say it and the fleet can page on it. `Off` (the
/// person turned projection off) and `Small` (a copy is the right answer) are choices, not
/// fallbacks, and carry none.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Fallback {
    /// `projection.unserved` (the machine's image predates `projection-v1`) or
    /// `projection.failed`.
    pub(crate) code: &'static str,
    /// The reason's first line.
    pub(crate) why: String,
}

impl Fallback {
    pub(crate) fn json(&self) -> Value {
        json!({"code": self.code, "why": self.why})
    }

    /// Says it on stderr: one progress line the app reads, then words for a person.
    pub(crate) fn announce(&self, who: &str, local: &Path) {
        eprintln!(
            "{}",
            json!({"progress": {"phase": "projection_fallback", "code": self.code, "why": self.why}})
        );
        eprintln!(
            "{who}: {} was not projected ({}: {}); seeding or copying it",
            local.display(),
            self.code,
            self.why
        );
    }
}

/// A projection's outcome as the projected answer, or why it fell back ([`Fallback`]; none for a
/// projection that was off or not asked for).
pub(crate) fn outcome(
    result: anyhow::Result<Result<Value, NotProjected>>,
) -> Result<Value, Option<Fallback>> {
    match result {
        Ok(Ok(answer)) => Ok(answer),
        Ok(Err(NotProjected::Off | NotProjected::Small)) => Err(None),
        Ok(Err(NotProjected::Unserved)) => Err(Some(Fallback {
            code: "projection.unserved",
            why: "the machine does not serve projection-v1 (its image predates it)".to_owned(),
        })),
        Err(error) => Err(Some(Fallback {
            code: "projection.failed",
            why: first_line(&format!("{error:#}")),
        })),
    }
}

fn first_line(text: &str) -> String {
    let line =
        text.lines().map(str::trim).find(|line| !line.is_empty()).unwrap_or("no reason given");
    line.chars().take(400).collect()
}

/// The listed folder: its manifest and, by manifest entry, what each file is read from.
struct Listed {
    manifest: Manifest,
    served: Vec<Option<Served>>,
    /// The symlinks kept as symlinks, as a push records them.
    links: BTreeMap<String, super::Linked>,
    /// The folder, and its device and inode when listed: a file re-listed after a change is
    /// opened below it again, one name at a time ([`super::place::open_beneath`]).
    root: PathBuf,
    root_identity: Option<(u64, u64)>,
}

/// The depth-1 pack and its base that a projected machine may carry into its own git object
/// store. These files are generated outside the folder, then exposed as read-only manifest
/// entries so the projection can fetch them without asking the configured remote.
struct CarryFiles {
    base_path: PathBuf,
    pack_path: PathBuf,
    folder: PathBuf,
}

impl Drop for CarryFiles {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.folder);
    }
}

fn ok(answer: &Value) -> bool {
    answer.get("ok").and_then(Value::as_bool) == Some(true)
}

/// Whether the machine's answer says it reads binary lines and packed answers (`"wire": 2`,
/// `cmux_tui_core::projection`'s module docs): this Mac then writes both on the dial.
fn packs(answer: &Value) -> bool {
    answer
        .pointer("/data/wire")
        .and_then(Value::as_u64)
        .is_some_and(|wire| wire >= u64::from(cmux_tui_core::projection::WIRE))
}

fn code(answer: &Value) -> Option<&str> {
    answer.get("error_code").and_then(Value::as_str)
}

/// One file of the manifest as this Mac reads it, for as long as the folder is served: no path of
/// its own (the manifest names it, [`Manifest::path_of`]). With the absolute and relative paths
/// it held before, a server of a 3.6 million file folder kept 2.2 GB for its whole life, one per
/// projected chat (cmux#74045).
struct Served {
    /// What it is read from: the file listed, or the file at its path since a change re-listed it
    /// (a rewrite by rename, as git writes its index, is a new inode).
    place: Mutex<Place>,
    /// Its size and modification time in the manifest.
    size: u64,
    mtime_ns: i64,
}

/// Where a [`Served`] file's bytes are.
#[derive(Clone)]
enum Place {
    /// The file at its manifest path below the folder listed ([`Listed::root`]), with the device
    /// and inode it had when listed (or since a change re-listed it): nearly every file.
    Here(Option<(u64, u64)>),
    /// Any other (a linked worktree's git state, the carry files, bytes made here).
    Other(Box<LocalFile>),
}

impl Place {
    /// `file`, listed at `relative` of `folder`, kept without its path when it is the file there.
    fn of(folder: &Path, relative: &str, file: LocalFile) -> Self {
        match &file.source {
            Origin::Here => Self::Here(file.id),
            Origin::File(path)
                if path.strip_prefix(folder).is_ok_and(|rest| rest == Path::new(relative)) =>
            {
                Self::Here(file.id)
            }
            _ => Self::Other(Box::new(file)),
        }
    }
}

const USAGE: &str = "usage: cmux link project serve --socket S --at REMOTE [--name N] FOLDER | stop --at \
                     REMOTE | back --socket S --at REMOTE FOLDER | release --socket S --at REMOTE FOLDER [--why \
                     archived|deleted] | detach --socket S --at REMOTE [--name NAME] [--chat ID] FOLDER | pin --socket S --at REMOTE FOLDER PATH | unpin --socket S --at \
                     REMOTE FOLDER PATH | pins --socket S --at REMOTE FOLDER | sync-status --socket S [--chat ID] [--name N] [--json] | enable | disable | status | \
                     moves on|off | sync-back off|on|status FOLDER | read-only on|off|status FOLDER";

/// `cmux link project ...`: one JSON line on stdout, exit 0 on success.
pub(crate) fn run(args: &[String]) -> i32 {
    // Asked-for help is a success on stdout; before, it was a `project_failed` error, exit 1.
    if matches!(args.first().map(String::as_str), Some("-h" | "--help" | "help")) {
        println!("{USAGE}");
        return 0;
    }
    let outcome = match args.first().map(String::as_str) {
        Some("serve") => serve_command(args.get(1..).unwrap_or_default()),
        Some("enable") => set_enabled(true).map(|()| json!({"ok": true, "enabled": true})),
        Some("disable") => set_enabled(false).map(|()| json!({"ok": true, "enabled": false})),
        Some("status") => Ok(json!({"ok": true, "enabled": enabled(), "moves": moves_enabled()})),
        Some("moves") => match args.get(1).map(String::as_str) {
            Some("on") => set_moves(true).map(|()| json!({"ok": true, "moves": true})),
            Some("off") => set_moves(false).map(|()| json!({"ok": true, "moves": false})),
            _ => Err(anyhow::anyhow!("usage: cmux link project moves on|off")),
        },
        Some("stop") => stop(args.get(1..).unwrap_or_default()),
        Some("sync-back") => super::sync_back::command(args.get(1..).unwrap_or_default()),
        Some("read-only") => super::sync_back::read_only_command(args.get(1..).unwrap_or_default()),
        Some("back") => super::project_back::back_command(args.get(1..).unwrap_or_default()),
        Some("release") => super::project_back::release_command(args.get(1..).unwrap_or_default()),
        Some("detach") => super::project_back::detach_command(args.get(1..).unwrap_or_default()),
        Some("sync-status") => super::project_sync::command(args.get(1..).unwrap_or_default()),
        Some(cmd @ ("pin" | "unpin" | "pins")) => {
            super::project_pin::command(cmd, args.get(1..).unwrap_or_default())
        }
        _ => Err(anyhow::anyhow!(USAGE)),
    };
    match outcome {
        Ok(Value::Null) => 0,
        Ok(answer) => {
            println!("{answer}");
            0
        }
        // The start already read the ready line: a second line would never be read.
        Err(error) if error.is::<head::AfterHeadReady>() => {
            eprintln!("cmux link project: {error:#}");
            1
        }
        Err(error) => {
            println!(
                "{}",
                json!({"ok": false, "error": format!("{error:#}"), "error_code": "project_failed"})
            );
            1
        }
    }
}

/// Whether chats from attached local folders are projected: on unless [`ENV`] or
/// `cmux link project disable` turned it off.
pub(crate) fn enabled() -> bool {
    match std::env::var(ENV).ok().as_deref() {
        Some("1" | "true") => return true,
        Some("0" | "false") => return false,
        _ => {}
    }
    !off_path().is_some_and(|path| path.exists())
}

/// The env switch for a moved chat's folder (`1`/`true` on, `0`/`false` off), over the setting.
const MOVES_ENV: &str = "CMUX_PROJECTED_MOVES";

/// Whether Move to Cloud projects the chat's folder (`cmux link seed push`, seed_cli.rs): on
/// unless [`MOVES_ENV`] or `cmux link project moves off` turned it off, and never while projection
/// itself is off. Leo, 2026-11-27: "you mark as autocloud, it starts instantly and works like
/// dropbox to sync your thing first with projectionfs then with the full or compressed amount fast
/// through git carry". The machine sees the tree as soon as it mounts the manifest, the git carry
/// pack and the background bulk copy fill it behind, and Bring Back Local brings the projection's
/// edits home from its upper layer (`project_back.rs`), so the move back takes the same path.
pub(crate) fn moves_enabled() -> bool {
    if !enabled() {
        return false;
    }
    match std::env::var(MOVES_ENV).ok().as_deref() {
        Some("1" | "true") => return true,
        Some("0" | "false") => return false,
        _ => {}
    }
    !moves_off_path().is_some_and(|path| path.exists())
}

/// The opt-out marker for moves: present only after `cmux link project moves off`.
fn moves_off_path() -> Option<PathBuf> {
    Some(
        cmux_tui_core::platform::workspace_state_dir()?
            .join("link-sync")
            .join("projected-moves-off"),
    )
}

fn set_moves(on: bool) -> anyhow::Result<()> {
    let path = moves_off_path().context("this Mac has no state folder")?;
    if on {
        if path.exists() {
            std::fs::remove_file(&path)?;
        }
    } else {
        std::fs::create_dir_all(path.parent().context("no state folder")?)?;
        std::fs::write(&path, b"off\n")?;
    }
    Ok(())
}

/// The opt-out marker: present only after `cmux link project disable`.
fn off_path() -> Option<PathBuf> {
    Some(
        cmux_tui_core::platform::workspace_state_dir()?
            .join("link-sync")
            .join("projected-folders-off"),
    )
}

fn set_enabled(on: bool) -> anyhow::Result<()> {
    let path = off_path().context("this Mac has no state folder")?;
    if on {
        if path.exists() {
            std::fs::remove_file(&path)?;
        }
    } else {
        std::fs::create_dir_all(path.parent().context("no state folder")?)?;
        std::fs::write(&path, b"off\n")?;
    }
    Ok(())
}

/// The projection name for the chat whose start key is `key` (the page's UUID). There is one per
/// chat, so two chats on the same folder never share an upper layer. A later step (Bring Back)
/// finds that chat's edits under this name, in `projections/<name>/upper` and `whiteouts` in the
/// machine daemon's state folder, which an unmount never deletes.
#[must_use]
pub(crate) fn chat_name(key: &str) -> String {
    format!("chat-{key}")
}

/// What this Mac names the server it runs for the mount point `remote` (its log and pid files),
/// and the projection's name when it was started without a chat (`serve` by hand).
fn name_of(remote: &str) -> String {
    let hash = remote.bytes().fold(0xcbf2_9ce4_8422_2325_u64, |hash, byte| {
        (hash ^ u64::from(byte)).wrapping_mul(0x0100_0000_01b3)
    });
    format!("p{hash:016x}")
}

/// Projects `local` at `remote` on the machine at `socket` when projection is on, the folder is
/// attached from this Mac (always, when on) and the machine serves it: starts this Mac's server for it (a process of
/// its own, which outlives this one) and answers once the machine has mounted it. Otherwise why
/// not, and the caller copies as before.
pub(crate) fn start(
    socket: &Path,
    local: &Path,
    remote: &str,
    chat: &str,
) -> anyhow::Result<Result<Value, NotProjected>> {
    if !enabled() {
        return Ok(Err(NotProjected::Off));
    }
    let Some(identity) = serving_identity(socket) else {
        return Ok(Err(NotProjected::Unserved));
    };
    let machine = identity.get("session_id").and_then(Value::as_str).unwrap_or_default();
    let exe = std::env::current_exe().context("cannot find this cmux binary")?;
    let log = cmux_tui_core::platform::workspace_state_dir()
        .map(|dir| dir.join("link-sync").join("projections"))
        .context("this Mac has no state folder")?;
    std::fs::create_dir_all(&log)?;
    // The server's files go by its mount point (`stop --at`), the projection by its chat.
    let server = name_of(remote);
    let name = chat_name(chat);
    // Publish the PID and served record together with respect to a concurrent stop.
    let _registration = registration_lock(&log, &server)?;
    let stderr = std::fs::File::create(log.join(format!("{server}.log")))?;
    let mut command = cmux_process::Command::new(exe);
    // The store this Mac signs in to goes to the server on its stdin (never its arguments), so
    // it can keep the folder's listing there and fetch it by hash on a resume.
    let handoff = super::store::handoff();
    command
        .args(["link", "project", "serve", "--socket"])
        .arg(socket)
        .args(["--at", remote, "--name", &name]);
    // This start's identify decides for the child: a machine with `projection-extend-v1` mounts the
    // folder's head first, so the chat starts before the whole folder is listed, sent and mounted.
    command.arg(if supports(&identity, PROJECTION_EXTEND_CAPABILITY) {
        "--head-first"
    } else {
        "--whole-folder"
    });
    if handoff.is_some() {
        command.arg("--store-stdin");
    }
    command
        .arg(local)
        .stdin(if handoff.is_some() {
            cmux_process::Stdio::piped()
        } else {
            cmux_process::Stdio::null()
        })
        .stdout(cmux_process::Stdio::piped())
        .stderr(stderr)
        // Its own process group: the server outlives this command and the app's run of it.
        .process_group(0);
    let mut child = command.spawn().context("cannot start the folder's server")?;
    if let (Some(handoff), Some(mut stdin)) = (handoff, child.stdin.take()) {
        let _ = stdin.write_all(handoff.as_bytes());
    }
    let stdout = child.stdout.take().context("no pipe from the folder's server")?;
    // The server answers one line once the machine mounted the folder or refused it; its own dial
    // waits are bounded (START_WAIT), and an exit closes the pipe.
    let mut line = String::new();
    BufReader::new(stdout).read_line(&mut line).context("reading the folder's server")?;
    let answer: Value = serde_json::from_str(line.trim())
        .with_context(|| format!("the folder's server answered {line:?}"))?;
    if ok(&answer) {
        // It runs on as the folder's server; `cmux link project stop --at REMOTE` ends it.
        let _ = std::fs::write(log.join(format!("{server}.pid")), child.id().to_string());
        // What it serves and to which machine: a moved chat's frozen push projects it again
        // ([`projected_at`], [`restart`]).
        let served = ServerRecord {
            machine: machine.to_owned(),
            chat: chat.to_owned(),
            local: local.to_path_buf(),
        };
        let _ = std::fs::write(log.join(format!("{server}.served")), served.encode());
        child.detach("the folder's server outlives the start that made it");
        drop(child);
        let mut answer = answer;
        if let Some(data) = answer.get_mut("data").and_then(Value::as_object_mut) {
            data.insert("name".into(), Value::from(name));
        }
        return Ok(Ok(answer));
    }
    let _ = child.wait();
    match code(&answer) {
        Some("projection.small") => return Ok(Err(NotProjected::Small)),
        Some("projection.unavailable") => return Ok(Err(NotProjected::Unserved)),
        _ => {}
    }
    bail!(
        "{}",
        answer.get("error").and_then(Value::as_str).unwrap_or("the machine refused the projection")
    )
}

/// `stop --at REMOTE`: ends the server [`start`] left running for the projection at `REMOTE`.
fn stop(args: &[String]) -> anyhow::Result<Value> {
    let at = match args {
        [flag, at] if flag == "--at" => at,
        _ => bail!("usage: cmux link project stop --at REMOTE"),
    };
    let stopped = stop_server(at)?;
    Ok(json!({"ok": true, "stopped": stopped}))
}

/// This Mac's folder for its projection servers' pid and record files.
fn servers_dir() -> anyhow::Result<PathBuf> {
    cmux_tui_core::platform::workspace_state_dir()
        .map(|dir| dir.join("link-sync").join("projections"))
        .context("this Mac has no state folder")
}

fn registration_lock(dir: &Path, server: &str) -> anyhow::Result<std::fs::File> {
    let lock = std::fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(dir.join(format!("{server}.registration")))?;
    lock.lock()?;
    Ok(lock)
}

/// Only stop the server registered for this projection on this machine. A path can be reused
/// while the removal RPC is in flight, including by another machine or a different chat.
pub(super) fn stop_recorded_server(
    socket: &Path,
    record: &super::project_back::Recorded,
) -> anyhow::Result<bool> {
    let dir = servers_dir()?;
    let server = name_of(&record.remote);
    let Some(on) = projected_at(&record.remote) else { return Ok(false) };
    if chat_name(&on.chat) != record.name
        || std::fs::canonicalize(&on.local).ok().as_ref() != Some(&record.local)
        || on.machine.is_empty()
        || machine_id(socket).as_deref() != Some(on.machine.as_str())
    {
        return Ok(false);
    }
    let _registration = registration_lock(&dir, &server)?;
    if projected_at(&record.remote).as_ref() != Some(&on) {
        return Ok(false);
    }
    stop_registered(&dir, &server, &record.remote)
}

/// Ends the server [`start`] left running for the projection at `remote`, and forgets what it
/// served. Whether there was one to end.
pub(crate) fn stop_server(remote: &str) -> anyhow::Result<bool> {
    let dir = servers_dir()?;
    let server = name_of(remote);
    if !dir.exists() {
        return Ok(false);
    }
    let _registration = registration_lock(&dir, &server)?;
    stop_registered(&dir, &server, remote)
}

fn stop_registered(dir: &Path, server: &str, remote: &str) -> anyhow::Result<bool> {
    let pid_file = dir.join(format!("{server}.pid"));
    let _ = std::fs::remove_file(dir.join(format!("{server}.served")));
    let Ok(pid) = std::fs::read_to_string(&pid_file) else {
        return Ok(false);
    };
    let pid = pid.trim().parse::<u32>().context("a bad pid file")?;
    // `start` creates a new process group whose id is its pid. Signalling that group avoids
    // terminating an unrelated process if the pid file outlives the server and the pid is reused.
    let process_group = format!("-{pid}");
    if !still_serving(remote) {
        // A server that ended (it gives up, or the Mac restarted) leaves its pid file; that pid
        // may be another process's now.
        let _ = std::fs::remove_file(&pid_file);
        return Ok(false);
    }
    let stopped = cmux_process::Command::new("kill")
        .args(["-TERM", "--", &process_group])
        .status()
        .is_ok_and(|status| status.success());
    let _ = std::fs::remove_file(&pid_file);
    if stopped {
        // Gone before the next server dials: a server that lived on would dial the machine again
        // with its older manifest and mount that one back over the new one.
        let deadline = Instant::now() + STOP_WAIT;
        while Instant::now() < deadline && alive(pid) {
            std::thread::sleep(Duration::from_millis(20));
        }
    }
    Ok(stopped)
}

/// The lock file a server for `remote` holds for as long as it runs ([`hold_lock`]).
fn lock_path(remote: &str) -> anyhow::Result<PathBuf> {
    Ok(servers_dir()?.join(format!("{}.lock", name_of(remote))))
}

/// Held by the server for `remote` until it exits, however it exits: its pid file outlives it (it
/// gives up, the Mac restarts), and that pid may be another process's by then. None when the lock
/// cannot be taken; the server runs on without it.
fn hold_lock(remote: &str) -> Option<std::fs::File> {
    let path = lock_path(remote).ok()?;
    std::fs::create_dir_all(path.parent()?).ok()?;
    let file =
        std::fs::OpenOptions::new().create(true).truncate(false).write(true).open(path).ok()?;
    file.try_lock().ok()?;
    Some(file)
}

/// Whether the pid on record for `remote` is still its server: its lock is held. A server from an
/// older build left no lock file, and its pid is taken at its word, as before.
fn still_serving(remote: &str) -> bool {
    let Ok(path) = lock_path(remote) else {
        return true;
    };
    let Ok(file) = std::fs::OpenOptions::new().write(true).open(path) else {
        return true;
    };
    matches!(file.try_lock(), Err(std::fs::TryLockError::WouldBlock))
}

/// Whether process `pid` still runs (`kill -0`).
fn alive(pid: u32) -> bool {
    cmux_process::Command::new("kill")
        .args(["-0", &pid.to_string()])
        .stderr(cmux_process::Stdio::null())
        .status()
        .is_ok_and(|status| status.success())
}

/// What a projection server [`start`] left serves (its `.served` file beside its pid file): the
/// machine it projects to (`identify`'s `session_id`, empty when it answers none), the chat key its projection is named for
/// ([`chat_name`]) and this Mac's folder, NUL-separated, the folder last.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct ServerRecord {
    pub(crate) machine: String,
    pub(crate) chat: String,
    pub(crate) local: PathBuf,
}

impl ServerRecord {
    fn encode(&self) -> Vec<u8> {
        use std::os::unix::ffi::OsStrExt as _;
        let mut bytes = self.machine.as_bytes().to_vec();
        bytes.push(0);
        bytes.extend_from_slice(self.chat.as_bytes());
        bytes.push(0);
        bytes.extend_from_slice(self.local.as_os_str().as_bytes());
        bytes
    }

    fn decode(bytes: &[u8]) -> Option<Self> {
        use std::os::unix::ffi::OsStrExt as _;
        let mut parts = bytes.splitn(3, |byte| *byte == 0);
        let (machine, chat, local) = (parts.next()?, parts.next()?, parts.next()?);
        if chat.is_empty() || local.is_empty() {
            return None;
        }
        Some(Self {
            machine: String::from_utf8(machine.to_vec()).ok()?,
            chat: String::from_utf8(chat.to_vec()).ok()?,
            local: PathBuf::from(std::ffi::OsStr::from_bytes(local)),
        })
    }
}

/// What the server [`start`] left for `remote` serves; None when none is on record. Read by the
/// folder and the machine's id, not the link socket: the app's link to the machine may have been
/// made again between a move's push and its push once the chat is frozen.
pub(crate) fn projected_at(remote: &str) -> Option<ServerRecord> {
    let dir = servers_dir().ok()?;
    let server = name_of(remote);
    if !dir.join(format!("{server}.pid")).exists() {
        return None;
    }
    ServerRecord::decode(&std::fs::read(dir.join(format!("{server}.served"))).ok()?)
}

/// A new projection name for a chat that moves to a machine (Move to Cloud's `cmux link seed
/// push`): one per move, so a later move of the folder there never mounts an earlier move's edits
/// over the Mac's newer files. The move's push once the chat is frozen (`--since-last`) reuses it
/// from the server's record ([`projected_at`]), its upper layer kept.
#[must_use]
pub(crate) fn move_key(remote: &str) -> String {
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |since| since.as_nanos());
    // 64 bits of the time: the daemon's names are at most 64 letters, digits, - or _.
    format!("move-{}-{:x}", name_of(remote), u64::try_from(now).unwrap_or(u64::MAX))
}

/// [`start`] after ending the server already projecting `local` at `remote` to the same machine
/// (an earlier push of this move, or of an earlier move of the folder there; a server projecting it
/// to another machine runs on). The new server lists the
/// folder as it is now: the machine mounts that manifest in place of the older one, which it would
/// otherwise answer every read of a changed file from as `changed`, and never list a new one.
pub(crate) fn restart(
    socket: &Path,
    local: &Path,
    remote: &str,
    chat: &str,
) -> anyhow::Result<Result<Value, NotProjected>> {
    if enabled() {
        if let Some(on) = projected_at(remote) {
            if on.local == local && machine_id(socket).unwrap_or_default() == on.machine {
                stop_server(remote)?;
            }
        }
    }
    start(socket, local, remote, chat)
}

/// The machine's `identify` when it lists `projection-v1`.
fn serving_identity(socket: &Path) -> Option<Value> {
    super::machine_call(socket, "identify", json!({})).ok().filter(|identity| {
        identity.get("capabilities").and_then(Value::as_array).is_some_and(|served| {
            served.iter().any(|name| name == cmux_tui_core::projection::PROJECTION_CAPABILITY)
        })
    })
}

/// Whether the machine's `identify` lists `capability`.
fn supports(identity: &Value, capability: &str) -> bool {
    identity
        .get("capabilities")
        .and_then(Value::as_array)
        .is_some_and(|served| served.iter().any(|name| name == capability))
}

/// The machine's store id (`identify`'s `session_id`).
fn machine_id(socket: &Path) -> Option<String> {
    let identity = super::machine_call(socket, "identify", json!({})).ok()?;
    identity.get("session_id").and_then(Value::as_str).map(str::to_owned)
}

/// `serve`: lists the folder, dials the machine, sends the manifest and prints the machine's
/// answer as one line; then answers the machine's reads until the dial ends, and dials again.
fn serve_command(args: &[String]) -> anyhow::Result<Value> {
    let (mut socket, mut at, mut name, mut folder, mut any_size) = (None, None, None, None, false);
    let mut store_handed = false;
    let mut head_first = None;
    let mut words = args.iter();
    while let Some(word) = words.next() {
        match word.as_str() {
            "--socket" => socket = words.next().map(PathBuf::from),
            "--at" => at = words.next().cloned(),
            "--name" => name = words.next().cloned(),
            "--head-first" => head_first = Some(true),
            "--whole-folder" => head_first = Some(false),
            // Projects a folder within the copy's limits too (tests and the bench).
            "--any-size" => any_size = true,
            // The store this server keeps the folder's listing in, on stdin ([`start`]).
            "--store-stdin" => store_handed = true,
            other if other.starts_with("--") => bail!("unknown flag {other}"),
            other => folder = Some(PathBuf::from(other)),
        }
    }
    if store_handed {
        if let Err(error) = super::store::take_handoff(&mut std::io::stdin().lock()) {
            eprintln!("cmux link project: no store for the listing: {error:#}");
        }
    }
    let socket = socket.context("--socket is required")?;
    let at = at.context("--at is required")?;
    let folder = folder.context("the folder is required")?;
    let name = name.unwrap_or_else(|| name_of(&at));
    let folder = std::fs::canonicalize(&folder)
        .with_context(|| format!("cannot open {}", folder.display()))?;
    // Every dial of this server names the folder, so the machine's mount says which it mirrors.
    let _ = SERVED_FOLDER.set(folder.to_string_lossy().into_owned());
    let started = Instant::now();
    // A machine with `projection-extend-v1` mounts a small head first (the root's entries and the
    // harness folders), and the whole folder extends it in place: the chat's start no longer
    // waits on the listing, sending and mounting of every file (cmux#53069).
    if head_first.unwrap_or_else(|| {
        serving_identity(&socket).is_some_and(|id| supports(&id, PROJECTION_EXTEND_CAPABILITY))
    }) {
        return head::serve_head(&socket, &name, &at, &folder, started);
    }
    let carry = projection_carry(&folder);
    let listed = list_with_carry(&folder, carry.as_ref())?;
    let listed_ms = elapsed_ms(started);
    // Every attached folder is projected, a small one too (`--any-size` stays for old callers).
    let _ = any_size;
    let encoded = listed.manifest.encode()?;
    let encoded_ms = elapsed_ms(started);
    // Bring Back's base, made here while the machine mounts the folder, unless one is kept.
    let kept_already = super::base::kept(&folder, &at);
    let (dialed, made) = std::thread::scope(|scope| {
        let made = (!kept_already).then(|| scope.spawn(|| base_of_listing(&folder, &listed)));
        (dial(&socket, &name, &at, &encoded, Offer::Full, false), made.map(|made| made.join()))
    });
    let (stream, mut answer) = dialed?;
    if !ok(&answer) {
        return Ok(answer);
    }
    let packed = packs(&answer);
    // The folder is mounted and the chat can start; without a base, Bring Back says so
    // (`sync_no_base`) rather than guess.
    let kept = match made {
        None => Ok(()),
        Some(Ok(made)) => made.and_then(|base| keep_base(&folder, &at, &base)),
        Some(Err(_)) => Err(anyhow::anyhow!("its thread panicked")),
    };
    if let Err(error) = kept {
        eprintln!("cmux link project: no base for Bring Back: {error:#}");
    }
    let timing = ready_timing(
        listed.manifest.len(),
        listed_ms,
        encoded_ms,
        encoded.len(),
        elapsed_ms(started),
        answer.pointer("/data/mount_ms").and_then(Value::as_u64),
    );
    // The start's gate, split, in the server's log (`start` makes it `projections/<server>.log`): the
    // start-chat answer does not reach `cloud start-chat --from-folder`'s caller, and the log does
    // (cmuxterm-hq goals/cloud-no-network-wait.md, "Ceiling": is the O(files) cost the listing or the send).
    stamp_ready(&mut answer, timing, listed.manifest.kept_count());
    // Taken before the answer, so the pid [`start`] writes on it is never one without the lock.
    let _lock = hold_lock(&at);
    // What Bring Back plans against (project_back.rs): the manifest this session starts from.
    record_listing(&name, &at, &folder, &encoded);
    print_ready(&answer);
    serve_full(&socket, &name, &at, &folder, &encoded, &listed, (stream, packed));
    Ok(Value::Null)
}

fn record_listing(name: &str, at: &str, folder: &Path, encoded: &[u8]) {
    if let Err(error) = super::project_back::record(name, at, folder, encoded) {
        eprintln!("cmux link project: cannot keep the manifest for Bring Back: {error:#}");
    }
}

/// Logs the start's gate split ([`ready_timing`]) and puts it on the ready answer's data.
/// `kept_on_mac` is how many of the listed files stay on the Mac (the manifest's kept entries).
fn stamp_ready(answer: &mut Value, timing: Value, kept_on_mac: usize) {
    eprintln!("cmux link project: ready {timing}");
    if let (Some(data), Value::Object(timing)) =
        (answer.get_mut("data").and_then(Value::as_object_mut), timing)
    {
        data.extend(timing);
        data.insert("kept_on_mac".into(), json!(kept_on_mac));
    }
}

/// The one line [`start`] waits for: the folder is mounted and the chat can start.
fn print_ready(answer: &Value) {
    let mut stdout = std::io::stdout().lock();
    let _ = writeln!(stdout, "{answer}");
    let _ = stdout.flush();
}

/// Serves the whole listing on `stream` and every redial after it, until the machine is gone.
fn serve_full(
    socket: &Path,
    name: &str,
    at: &str,
    folder: &Path,
    encoded: &[u8],
    listed: &Listed,
    stream: (BufReader<UnixStream>, bool),
) {
    // The listing's build is over: what it let go goes back to the system, not kept for the
    // server's whole life (cmux#74045).
    release_free_pages();
    // The listing goes to the store in the background: the chat is already running, and a resume
    // fetches it from there instead of sending it over this Mac's uplink.
    let published: Published = Arc::new(Mutex::new(None));
    let mut revisions = Revisions { published: Arc::clone(&published), resent: 0 };
    let pair = pair_of(name);
    std::thread::scope(|scope| {
        if super::store::on() {
            scope.spawn(|| match super::store::publish(&listed.manifest, &pair) {
                Ok(done) => {
                    eprintln!(
                        "cmux link project: the listing is in the store: {} pieces, {} bytes sent",
                        done.pieces, done.sent
                    );
                    if let Ok(mut slot) = published.lock() {
                        *slot = Some(done.root);
                    }
                }
                Err(error) => {
                    eprintln!("cmux link project: the listing stays off the store: {error:#}");
                }
            });
        }
        // The files the agent reads first (project_hot.rs), warmed beside the serving loop that
        // answers their fetches: after the chat's start, never in front of it (git's dirty set
        // takes a second or more on a big checkout).
        if super::project_hot::enabled() {
            scope.spawn(|| {
                let dirty = super::project_hot::dirty(folder);
                let hot = super::project_hot::pick(&listed.manifest, &dirty);
                super::project_hot::warm(socket, name, &hot);
            });
        }
        serve_until_gone(socket, name, at, encoded, listed, stream, &mut revisions);
    });
}

/// The revision of the listing this server published, once it has.
type Published = Arc<Mutex<Option<String>>>;

/// How a redial names the listing without sending it.
struct Revisions {
    published: Published,
    /// Redials that fell back to the whole manifest.
    resent: u32,
}

impl Revisions {
    /// The reference to send in place of the manifest, when the listing is in the store.
    fn reference(&self) -> Option<Value> {
        let root = self.published.lock().ok()?.clone()?;
        match super::store::reference(&root) {
            Ok(reference) => Some(reference),
            Err(error) => {
                eprintln!("cmux link project: no read grant for the listing: {error:#}");
                None
            }
        }
    }
}

/// The store pair that keeps projection `name`'s listing alive.
fn pair_of(name: &str) -> String {
    let clean: String = name
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-') { c } else { '-' })
        .collect();
    format!("listing.{clean}").chars().take(128).collect()
}

/// What the start waited for, by step: the listing, the manifest's encoding and the machine's
/// answer (`ready_ms`, the whole gate), each from the server's start, and the machine's own
/// decode and mount (`mount_ms`, its answer's); `ready_ms - encoded_ms - mount_ms` is the send.
fn ready_timing(
    entries: usize,
    listed_ms: u64,
    encoded_ms: u64,
    manifest_bytes: usize,
    ready_ms: u64,
    mount_ms: Option<u64>,
) -> Value {
    json!({
        "entries": entries,
        "listed_ms": listed_ms,
        "encoded_ms": encoded_ms,
        "manifest_bytes": manifest_bytes,
        "ready_ms": ready_ms,
        "mount_ms": mount_ms,
    })
}

fn elapsed_ms(since: Instant) -> u64 {
    u64::try_from(since.elapsed().as_millis()).unwrap_or(u64::MAX)
}

/// Answers the machine over `stream` until it ends, then dials again (attaching to the mount the
/// machine still has, or mounting the manifest again after the machine's daemon restarted), until
/// the machine has been unreachable for [`GIVE_UP_AFTER`]. A redial goes to the quiet socket when
/// `socket` has one ([`redial`]), every [`QUIET_RETRY`]; otherwise to `socket` with a backoff of
/// 200 ms doubling to 10 s.
fn serve_until_gone(
    socket: &Path,
    name: &str,
    at: &str,
    encoded: &[u8],
    listed: &Listed,
    first: (BufReader<UnixStream>, bool),
    revisions: &mut Revisions,
) {
    let mut stream = Some(first);
    // What this server sent, for its log: a start's bytes moved, read back by
    // scripts/cmux-next/cloud-chat-matrix.py (every folder kind on prod, RFD 0007).
    let sent = Sent::default();
    let counted = Counted { source: listed, sent: &sent };
    let mut unreachable_since: Option<Instant> = None;
    let mut backoff = Duration::from_millis(200);
    let mut via_quiet = quiet_socket(socket).is_some();
    // The last failure written: a quiet socket refuses every 500 ms while the machine sleeps, and
    // each refusal is the same line.
    let mut last_error: Option<String> = None;
    loop {
        if let Some((reader, packed)) = stream.take() {
            unreachable_since = None;
            backoff = Duration::from_millis(200);
            last_error = None;
            serve_reads(reader, &counted, packed);
            eprintln!("cmux link project: sent {}", sent.line());
        }
        let since = *unreachable_since.get_or_insert_with(Instant::now);
        if since.elapsed() > GIVE_UP_AFTER {
            eprintln!(
                "cmux link project: {at} unreachable for {} s; stopping",
                GIVE_UP_AFTER.as_secs()
            );
            return;
        }
        std::thread::sleep(retry_wait(via_quiet, &mut backoff));
        let (dialed, quiet) = redial(socket, name, at, &[], Offer::Attach);
        via_quiet = quiet;
        match dialed {
            Ok((reader, answer)) if ok(&answer) => stream = Some((reader, packs(&answer))),
            Ok((_, answer)) if code(&answer) == Some("projection.unknown") => {
                // The machine forgot the folder: it fetches the listing from the store when it
                // can, and only then is the whole manifest sent over this Mac's uplink.
                let by_store = revisions
                    .reference()
                    .map(|reference| redial(socket, name, at, &[], Offer::Revision(&reference)).0);
                let again = match by_store {
                    Some(Ok((reader, answer))) if ok(&answer) => Some(Ok((reader, answer))),
                    Some(Ok((_, answer))) => {
                        eprintln!(
                            "cmux link project: the machine would not fetch the listing: {answer}"
                        );
                        None
                    }
                    Some(Err(error)) => Some(Err(error)),
                    None => None,
                };
                let again = match again {
                    Some(done) => done,
                    None => {
                        revisions.resent += 1;
                        eprintln!(
                            "cmux link project: sending the whole listing ({} so far)",
                            revisions.resent
                        );
                        redial(socket, name, at, encoded, Offer::Full).0
                    }
                };
                match again {
                    Ok((reader, answer)) if ok(&answer) => stream = Some((reader, packs(&answer))),
                    Ok((_, answer)) => {
                        eprintln!(
                            "cmux link project: the machine refused the folder again: {answer}"
                        );
                        return;
                    }
                    Err(error) => note_failure(&mut last_error, &error),
                }
            }
            Ok((_, answer)) => {
                eprintln!("cmux link project: the machine refused: {answer}");
                return;
            }
            Err(error) => note_failure(&mut last_error, &error),
        }
    }
}

/// Answers the machine's reads on `reader` until it closes. Lines both ways: the Cloud carrier
/// moves whole lines only (`dial`). A machine that said `"wire": 2` (`packed`) gets binary lines
/// and packed answers.
fn serve_reads(reader: BufReader<UnixStream>, source: &(dyn Source + Sync), packed: bool) {
    if let Ok(writer) = reader.get_ref().try_clone() {
        let reader = cmux_tui_core::projection::LineReader::new(reader);
        let _ = if packed {
            answer_asks_packed(
                reader,
                cmux_tui_core::projection::LineWriter::binary(writer),
                source,
            )
        } else {
            answer_asks(reader, cmux_tui_core::projection::LineWriter::new(writer), source)
        };
    }
}

/// What a dial offers the machine besides the manifest bytes it carries.
#[derive(Clone, Copy)]
enum Offer<'a> {
    /// No manifest: attach again to the projection already mounted.
    Attach,
    /// The whole manifest, mounted as is.
    Full,
    /// No manifest: the listing is in the store, fetched by this reference.
    Revision(&'a Value),
    /// `projection-extend-v1`: a head manifest; the folder's sync barrier waits for the extend.
    Head,
    /// `projection-extend-v1`: the whole folder's manifest, for the head already mounted.
    Extend,
}

/// Writes `error` unless it is the one written last.
fn note_failure(last: &mut Option<String>, error: &anyhow::Error) {
    let text = format!("{error:#}");
    if last.as_deref() != Some(text.as_str()) {
        eprintln!("cmux link project: {text}");
        *last = Some(text);
    }
}

/// How long to wait before the next redial: [`QUIET_RETRY`] after a dial over the quiet socket,
/// else `backoff`, which doubles (to 10 s) for the next one.
fn retry_wait(via_quiet: bool, backoff: &mut Duration) -> Duration {
    if via_quiet {
        return QUIET_RETRY;
    }
    let wait = *backoff;
    *backoff = (*backoff * 2).min(Duration::from_secs(10));
    wait
}

/// `carrier serve`'s quiet socket beside `socket` (`<socket>.quiet`), when there is one: a dial
/// there rides the machine's session or, with none, is closed unanswered while the machine sleeps
/// instead of waking it. An older `carrier serve`, or a daemon's own socket, has none.
fn quiet_socket(socket: &Path) -> Option<PathBuf> {
    let mut path = socket.as_os_str().to_owned();
    path.push(".quiet");
    let path = PathBuf::from(path);
    std::fs::symlink_metadata(&path).ok().filter(|meta| meta.file_type().is_socket())?;
    Some(path)
}

/// One redial: on the quiet socket when `socket` has one that accepts, else on `socket` (as
/// before there was a quiet socket). The dial's outcome and whether it went over the quiet socket.
fn redial(
    socket: &Path,
    name: &str,
    at: &str,
    encoded: &[u8],
    offer: Offer<'_>,
) -> (anyhow::Result<(BufReader<UnixStream>, Value)>, bool) {
    if let Some(quiet) = quiet_socket(socket)
        && let Ok(stream) = UnixStream::connect(&quiet)
    {
        return (ask(stream, name, at, encoded, offer, true), true);
    }
    (dial(socket, name, at, encoded, offer, true), false)
}

/// Dials the machine and asks it to serve projection `name` at `at` (`encoded`: the manifest, or
/// nothing to attach again). The stream, buffered, and the machine's answer.
fn dial(
    socket: &Path,
    name: &str,
    at: &str,
    encoded: &[u8],
    offer: Offer<'_>,
    redial: bool,
) -> anyhow::Result<(BufReader<UnixStream>, Value)> {
    let stream = UnixStream::connect(socket)
        .with_context(|| format!("cannot reach the machine at {}", socket.display()))?;
    ask(stream, name, at, encoded, offer, redial)
}

/// A dial the machine closed before it answered (a quiet socket while the machine sleeps).
const UNANSWERED: &str = "the machine closed the link without answering (asleep or unreachable)";

/// A dial's I/O error: a close by the other side before any answer (a reset or a broken pipe,
/// which is how Linux reports a close with the ask still unread) is [`UNANSWERED`]; anything else
/// keeps its own words.
fn unanswered(error: std::io::Error) -> anyhow::Error {
    use std::io::ErrorKind::{BrokenPipe, ConnectionAborted, ConnectionReset};
    match error.kind() {
        ConnectionReset | ConnectionAborted | BrokenPipe => {
            anyhow::anyhow!("{UNANSWERED}: {error}")
        }
        _ => error.into(),
    }
}

/// Asks the machine on `stream` to serve projection `name` at `at`, as [`dial`] does.
fn ask(
    mut stream: UnixStream,
    name: &str,
    at: &str,
    encoded: &[u8],
    offer: Offer<'_>,
    redial: bool,
) -> anyhow::Result<(BufReader<UnixStream>, Value)> {
    let mut line = json!({
        "id": 1,
        "cmd": cmux_tui_core::projection::SERVE,
        "name": name,
        "at": at,
        "manifest_bytes": encoded.len(),
        "redial": redial,
        // The carrier only preserves complete lines; frame every byte after the dial line too.
        "lines": true,
        // This Mac reads binary lines and packed answers; it writes them once the answer says
        // the machine does too (an older machine ignores this and keeps base64 lines).
        "wire": cmux_tui_core::projection::WIRE,
    });
    if let (Some(from), Some(object)) = (SERVED_FOLDER.get(), line.as_object_mut()) {
        // The folder on this Mac: the machine names it in its mount table, for the agent.
        object.insert("from".into(), json!(from));
    }
    // RFD 0211: a read-only folder (policy or this Mac's list) mounts with no upper layer.
    let read_only = SERVED_FOLDER
        .get()
        .is_some_and(|from| super::sync_back::read_only(Path::new(from)).is_some());
    if let (true, Some(object)) = (read_only, line.as_object_mut()) {
        object.insert("read_only".into(), json!(true));
    }
    let extra = match offer {
        Offer::Attach | Offer::Full => None,
        // The listing is in the store: the machine fetches it from there by this reference.
        Offer::Revision(revision) => Some(("revision", revision.clone())),
        Offer::Head => Some(("head", Value::Bool(true))),
        Offer::Extend => Some(("extend", Value::Bool(true))),
    };
    if let (Some((key, value)), Some(object)) = (extra, line.as_object_mut()) {
        object.insert(key.into(), value);
    }
    let mut bytes = serde_json::to_vec(&line)?;
    bytes.push(b'\n');
    let sent = stream
        .write_all(&bytes)
        .and_then(|()| cmux_tui_core::projection::LineWriter::new(&stream).write_all(encoded))
        .and_then(|()| stream.flush());
    if let Err(error) = sent {
        return Err(unanswered(error));
    }
    stream.set_read_timeout(Some(START_WAIT))?;
    let mut reader = BufReader::with_capacity(256 * 1024, stream);
    let mut answer = String::new();
    // A quiet socket closes the dial unanswered while the machine sleeps: an end of file, or on
    // Linux a reset, since the ask it never read was still queued when it closed.
    if reader.read_line(&mut answer).map_err(unanswered)? == 0 {
        bail!(UNANSWERED);
    }
    // The machine pings every few seconds: a stream silent for `MAC_IDLE`, or one that takes an
    // answer no further for as long, is dead without having ended (a half-open connection, a
    // stalled carrier), and the server dials again rather than wait on it forever.
    reader.get_ref().set_read_timeout(Some(cmux_projection::link::MAC_IDLE))?;
    reader.get_ref().set_write_timeout(Some(cmux_projection::link::MAC_IDLE))?;
    let answer: Value = serde_json::from_str(answer.trim())
        .with_context(|| format!("the machine answered {answer:?}"))?;
    read_only_kept(read_only, &answer)?;
    Ok((reader, answer))
}

/// The error code when a read-only folder's machine mounted it writable (a daemon older than
/// RFD 0211's `"read_only"` serve field ignores it).
pub(crate) const READ_ONLY_UNSUPPORTED: &str = "projection.read_only_unsupported";

/// `Err` when `read_only` was asked and the machine's mount answer does not say it is: the server
/// stops serving rather than feed a writable mount of a folder that must stay read-only.
pub(crate) fn read_only_kept(read_only: bool, answer: &Value) -> anyhow::Result<()> {
    let mounted = answer.get("ok").and_then(Value::as_bool) == Some(true);
    if read_only
        && mounted
        && answer.pointer("/data/read_only").and_then(Value::as_bool) != Some(true)
    {
        bail!(
            "{READ_ONLY_UNSUPPORTED}: the machine mounted this read-only folder writable; update its \
             cmux before projecting it"
        );
    }
    Ok(())
}

/// The folder as the copy lists it ([`local::listed`], no cap), with every file's size and
/// modification time, as a manifest; and every tracked file the copy's rules keep here, listed by
/// its stat alone ([`super::project_kept`]), whose bytes are never served.
fn list(folder: &Path) -> anyhow::Result<Listed> {
    list_with_carry(folder, None)
}

fn list_with_carry(folder: &Path, carry: Option<&CarryFiles>) -> anyhow::Result<Listed> {
    let set = local::listed_lean(folder)?;
    fitted(folder, set, Vec::new(), carry)
}

/// [`from_set`] of a whole folder, its listing first fitted to what a machine takes
/// ([`fit::fit`]: past it, folders stay on this Mac, named in a note), and refused here with why
/// when it still does not fit, never sent to be refused after a head mounted.
fn fitted(
    folder: &Path,
    mut set: local::LocalSet,
    mut dirs: Vec<String>,
    carry: Option<&CarryFiles>,
) -> anyhow::Result<Listed> {
    if let Some(left) = fit::fit(folder, &mut set, &mut dirs, fit::budget())? {
        eprintln!(
            "cmux link project: {} is more than a Cloud machine lists; left on this Mac {}",
            folder.display(),
            json!({"folders": left.folders.len(),
                   "entries": left.folders.iter().map(|(_, files)| files).sum::<u64>(),
                   "bytes_before": left.before, "bytes_after": left.after})
        );
    }
    let listed = from_set(folder, set, dirs, carry)?;
    let raw = listed.manifest.raw_len()?;
    let most = cmux_projection::manifest::MAX_DECODED_BYTES;
    anyhow::ensure!(
        raw <= most,
        "{}'s listing is {raw} bytes, more than the {most} a Cloud machine takes",
        folder.display()
    );
    Ok(listed)
}

/// The manifest of a listed `set`, with `dirs` as explicit folder entries (a head's folders, so
/// the whole folder's listing holds them too) and the carry files when there are some.
fn from_set(
    folder: &Path,
    set: local::LocalSet,
    dirs: Vec<String>,
    carry: Option<&CarryFiles>,
) -> anyhow::Result<Listed> {
    let home = super::project_kept::tracked_kept(folder, &set);
    let root_mtime = std::fs::metadata(folder).map(|meta| mtime_ns(&meta)).unwrap_or(0);
    let mut files: Vec<(String, LocalFile)> = set.files.into_iter().collect();
    if set.git {
        if let Some(carry) = carry {
            // The names are reserved for this projection. If an old checkout already has either
            // file, do not replace its bytes or create duplicate manifest entries.
            if !files.iter().any(|(path, _)| path == ".git/cmux-carry.base")
                && !files.iter().any(|(path, _)| path == ".git/cmux-carry.pack")
            {
                files.push((
                    ".git/cmux-carry.base".into(),
                    LocalFile {
                        source: Origin::File(carry.base_path.clone()),
                        permissions: 0o600,
                        id: None,
                    },
                ));
                files.push((
                    ".git/cmux-carry.pack".into(),
                    LocalFile {
                        source: Origin::File(carry.pack_path.clone()),
                        permissions: 0o600,
                        id: None,
                    },
                ));
            }
        }
    }
    let stats = stat_all(folder, &files);
    let mut items = Vec::with_capacity(dirs.len() + files.len() + set.links.len());
    items.extend(dirs.into_iter().map(|path| Item {
        path,
        kind: Kind::Dir,
        mode: 0o755,
        size: 0,
        mtime_ns: root_mtime,
        link: None,
    }));
    // Each file served, by its place among `items`: the manifest's build says its entry, so no
    // second copy of every path is held to look it up.
    let mut kept = Vec::with_capacity(files.len());
    for ((relative, file), stat) in files.into_iter().zip(stats) {
        // A file gone or changed into something else since the listing is left out.
        let Some((size, mtime)) = stat else { continue };
        let mode = file.permissions;
        let place = Place::of(folder, &relative, file);
        kept.push((items.len(), Served { place: Mutex::new(place), size, mtime_ns: mtime }));
        items.push(Item {
            path: relative,
            kind: Kind::File,
            mode,
            size,
            mtime_ns: mtime,
            link: None,
        });
    }
    for (relative, linked) in &set.links {
        let mtime = std::fs::symlink_metadata(folder.join(relative))
            .map(|meta| mtime_ns(&meta))
            .unwrap_or(0);
        items.push(Item {
            path: relative.clone(),
            kind: Kind::Link,
            mode: 0o777,
            size: 0,
            mtime_ns: mtime,
            link: Some(linked.target.clone()),
        });
    }
    let case = cmux_projection::manifest::Case::Insensitive;
    let (manifest, placed) = if home.is_empty() {
        Manifest::build_indexed(root_mtime, items, case)?
    } else {
        // The kept files go after the listing's, one clone at a time, so `items` stays for a
        // build without them and is never copied whole.
        let with = items.iter().cloned().chain(home.iter().map(|kept| kept.item.clone()));
        match Manifest::build_indexed(root_mtime, with, case) {
            Ok((mut manifest, placed)) => {
                for kept in &home {
                    if let Some(index) = manifest.resolve(&kept.item.path) {
                        manifest.keep_home(index, kept.why.text())?;
                    }
                }
                (manifest, placed)
            }
            // A kept file that no longer fits the listing (its folder became a file since): the
            // folder goes without them, as before.
            Err(error) => {
                eprintln!("cmux link project: tracked files kept here are not listed: {error:#}");
                Manifest::build_indexed(root_mtime, items, case)?
            }
        }
    };
    let mut served: Vec<Option<Served>> = Vec::new();
    served.resize_with(manifest.len(), || None);
    for (item, file) in kept {
        if let Some(slot) = placed
            .get(item)
            .filter(|&&index| index != cmux_projection::manifest::ROOT)
            .and_then(|&index| served.get_mut(index as usize))
        {
            *slot = Some(file);
        }
    }
    let root_identity = std::fs::metadata(folder).ok().map(|meta| (meta.dev(), meta.ino()));
    Ok(Listed { manifest, served, links: set.links, root: folder.to_path_buf(), root_identity })
}

/// Builds the carry files for the default-on projection swap. The live git probes make carry
/// opportunistic, so a repository without a commit, or one that is itself a partial clone, simply
/// keeps its projected `.git` and continues normally.
fn projection_carry(folder: &Path) -> Option<CarryFiles> {
    if !cmux_projection::git_swap::enabled() {
        return None;
    }
    // Keep carry eligibility identical to the projection listing. In particular, a bare
    // repository can resolve `HEAD`, but it has no working-tree `.git` directory for the
    // receiver's swap and is therefore listed as a plain folder.
    local::GitDirs::of(folder).ok().flatten()?;
    let output = |args: &[&str]| {
        cmux_process::Command::new("git")
            .current_dir(folder)
            .args(args)
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .env("GIT_TERMINAL_PROMPT", "0")
            .output()
            .ok()
            .filter(|output| output.status.success())
    };
    // The listing accepts repository roots (including worktrees and submodules),
    // but refuses a subfolder. Do not pack the parent's history before that refusal.
    if output(&["rev-parse", "--show-prefix"])?.stdout != b"\n" {
        return None;
    }
    if output(&["config", "--get", "extensions.partialClone"]).is_some() {
        return None;
    }
    let base = String::from_utf8(output(&["rev-parse", "--verify", "HEAD^{commit}"])?.stdout)
        .ok()?
        .trim()
        .to_owned();
    if !(base.len() == 40 || base.len() == 64) || !base.bytes().all(|byte| byte.is_ascii_hexdigit())
    {
        return None;
    }
    let unique = format!("cmux-projection-carry-{}", std::process::id());
    let folder_out = std::env::temp_dir().join(unique);
    if std::fs::create_dir(&folder_out).is_err() {
        return None;
    }
    let pack_path = folder_out.join("carry.pack");
    if carry::pack_projection(folder, &base, &pack_path).is_err() {
        let _ = std::fs::remove_dir_all(&folder_out);
        return None;
    }
    let base_path = folder_out.join("carry.base");
    if std::fs::write(&base_path, format!("{base}\n")).is_err() {
        let _ = std::fs::remove_dir_all(&folder_out);
        return None;
    }
    Some(CarryFiles { base_path, pack_path, folder: folder_out })
}

/// What a projected file's bytes are named by in Bring Back's base until a pull reads them: its
/// size and modification time on this Mac when the folder was projected. Its bytes are this Mac's
/// file's for as long as that file still has both ([`stand_in_matches`]); a pull hashes only the
/// files the machine changed.
pub(super) fn stand_in(size: u64, mtime_ns: i64) -> String {
    format!("{STAND_IN}s{size}-n{mtime_ns}")
}

const STAND_IN: &str = "projected:";

/// Whether `sha256` is a [`stand_in`], not a hash.
pub(super) fn is_stand_in(sha256: &str) -> bool {
    sha256.starts_with(STAND_IN)
}

/// Whether this Mac's file `meta` is still the one the [`stand_in`] `sha256` names.
pub(super) fn stand_in_matches(sha256: &str, meta: &std::fs::Metadata) -> bool {
    meta.is_file() && sha256 == stand_in(meta.len(), mtime_ns(meta))
}

/// Keeps `base` as Bring Back's base for `folder` projected at `at`, unless one is kept already.
/// That one stays whether the machine attaches to its old mount or mounts this newer listing: the
/// mount's upper layer survives either way, with the record a Bring Back since left there, and
/// that record matches the kept base, not this listing. Replacing it made every Bring Back after
/// the server restarted a `sync_base_mismatch`. With no Bring Back yet, the older base still
/// merges: what changed here since reads the same on both sides.
fn keep_base(folder: &Path, at: &str, base: &super::Manifest) -> anyhow::Result<()> {
    if super::base::kept(folder, at) {
        return Ok(());
    }
    super::base::save(folder, at, base)
}

/// Bring Back's base for `folder` as [`list`] found it: the files by [`stand_in`] (their
/// revision the one the machine's `fs-v1` gives a file of that size and mtime, which the
/// projection reports for every file it did not change), the symlinks, and in git the branch and
/// staged changes. `cmux link sync pull` merges against it as against a push's record.
fn base_of_listing(folder: &Path, listed: &Listed) -> anyhow::Result<super::Manifest> {
    let manifest = &listed.manifest;
    let mut files = BTreeMap::new();
    for index in 0..u32::try_from(manifest.len()).unwrap_or(u32::MAX) {
        let Some(entry) = manifest.entry(index).filter(|entry| entry.kind == Kind::File) else {
            continue;
        };
        let path = manifest.path_of(index);
        if matches!(path.as_str(), ".git/cmux-carry.base" | ".git/cmux-carry.pack") {
            continue;
        }
        let mtime_ms = u64::try_from(entry.mtime_ns / 1_000_000).ok();
        files.insert(
            path,
            super::Pushed {
                sha256: stand_in(entry.size, entry.mtime_ns),
                permissions: entry.mode,
                revision: cmux_tui_core::fs_ops::revision(entry.size, mtime_ms),
            },
        );
    }
    let git = local::GitDirs::of(folder)?.map(|_| super::git_back::base_of(folder)).transpose()?;
    let repos = super::git_back::nested_bases(folder, files.keys());
    Ok(super::Manifest {
        version: 1,
        files,
        git,
        links: listed.links.clone(),
        projected: true,
        repos,
    })
}

/// Gives the allocator's free pages back to the system. A listing's build peaks at several times
/// what the server keeps; macOS's malloc and glibc's keep those pages after they are freed, so a
/// server that peaked at 5 GB held 2 GB more than its listing for as long as it served
/// (cmux#74045). The musl builds' mimalloc returns them on its own.
pub(super) fn release_free_pages() {
    #[cfg(all(target_os = "linux", target_env = "gnu"))]
    {
        unsafe extern "C" {
            fn malloc_trim(pad: usize) -> std::ffi::c_int;
        }
        // SAFETY: no pointer is passed; glibc documents malloc_trim as MT-Safe, and zero asks it
        // to return every free whole page.
        let _ = unsafe { malloc_trim(0) };
    }
    #[cfg(target_os = "macos")]
    {
        unsafe extern "C" {
            fn malloc_zone_pressure_relief(zone: *mut std::ffi::c_void, goal: usize) -> usize;
        }
        // SAFETY: the thread-safe allocator API takes NULL for every zone and zero for no goal;
        // no pointer of ours is passed.
        let _ = unsafe { malloc_zone_pressure_relief(std::ptr::null_mut(), 0) };
    }
}

fn mtime_ns(meta: &std::fs::Metadata) -> i64 {
    meta.mtime().saturating_mul(1_000_000_000).saturating_add(meta.mtime_nsec())
}

/// Every file's size and modification time, read on a few threads (a stat each, no bytes).
fn stat_all(folder: &Path, files: &[(String, LocalFile)]) -> Vec<Option<(u64, i64)>> {
    let threads = std::thread::available_parallelism().map_or(4, std::num::NonZero::get).min(16);
    let per = files.len().div_ceil(threads).max(1);
    std::thread::scope(|scope| {
        let parts: Vec<_> = files
            .chunks(per)
            .map(|part| {
                scope.spawn(move || {
                    part.iter()
                        .map(|(relative, file)| stat(folder, relative, file))
                        .collect::<Vec<_>>()
                })
            })
            .collect();
        parts.into_iter().flat_map(|part| part.join().unwrap_or_default()).collect()
    })
}

/// `file`'s size and modification time, listed at `relative` of `folder`.
fn stat(folder: &Path, relative: &str, file: &LocalFile) -> Option<(u64, i64)> {
    let regular = |path: &Path| {
        let meta = std::fs::symlink_metadata(path).ok().filter(std::fs::Metadata::is_file)?;
        Some((meta.len(), mtime_ns(&meta)))
    };
    match &file.source {
        Origin::File(path) => regular(path),
        Origin::Here => regular(&folder.join(relative)),
        Origin::Checked(_) => {
            let meta = open(file).ok()?.metadata().ok()?;
            Some((meta.len(), mtime_ns(&meta)))
        }
        Origin::Bytes(bytes) => Some((bytes.len() as u64, 0)),
    }
}

/// Opens `file` the way the copy does: no symlink followed, and only the file that was listed.
fn open(file: &LocalFile) -> anyhow::Result<std::fs::File> {
    match &file.source {
        Origin::File(path) => local::open_listed(path, file.id),
        Origin::Checked(checked) => {
            let (opened, identity, root) =
                super::place::open_beneath(&checked.root, &checked.relative)?;
            if identity != checked.identity || root != checked.root_identity {
                bail!("{} changed after it was checked", checked.relative);
            }
            Ok(opened)
        }
        Origin::Bytes(_) => bail!("made here, not a file"),
        // Served from its manifest path ([`Place::Here`]), never opened from the listing.
        Origin::Here => bail!("listed below the folder: opened at its path there"),
    }
}

/// Up to `len` bytes of `opened` at `offset`, cut at `size`; `None` when it cannot be read.
fn read_range(opened: &std::fs::File, size: u64, offset: u64, len: u32) -> Option<Vec<u8>> {
    let want = u64::from(len).min(size.saturating_sub(offset));
    let mut bytes = vec![0u8; usize::try_from(want).unwrap_or(0)];
    let mut got = 0usize;
    while let Some(rest) = bytes.get_mut(got..).filter(|rest| !rest.is_empty()) {
        match opened.read_at(rest, offset.saturating_add(got as u64)) {
            Ok(0) => break,
            Ok(read) => got += read,
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
            Err(_) => return None,
        }
    }
    bytes.truncate(got);
    Some(bytes)
}

/// How many times a read of a file being written right then is tried before it fails.
const STABLE_TRIES: u32 = 3;

impl Listed {
    /// Opens served `entry` from `place`, as the copy does: no symlink followed, and only the
    /// file that was listed.
    fn open(&self, entry: u32, place: &Place) -> anyhow::Result<std::fs::File> {
        match place {
            Place::Here(id) => {
                local::open_listed(&self.root.join(self.manifest.path_of(entry)), *id)
            }
            Place::Other(file) => open(file),
        }
    }

    /// The file at `entry`'s path now (RFD 0007, hard case 7: the Mac re-lists a file that
    /// changed): opened below the folder one name at a time with no symlink followed, a regular
    /// file, the folder still the one listed. It becomes what `served` is read from.
    fn relist(&self, entry: u32, served: &Served) -> Option<std::fs::File> {
        let (opened, identity, root) =
            super::place::open_beneath(&self.root, &self.manifest.path_of(entry)).ok()?;
        if self.root_identity.is_some_and(|listed| listed != root) {
            return None;
        }
        let mut place = served.place.lock().unwrap_or_else(PoisonError::into_inner);
        match &mut *place {
            Place::Here(id) => *id = Some(identity),
            Place::Other(file) => match &mut file.source {
                Origin::File(_) | Origin::Here => file.id = Some(identity),
                Origin::Checked(checked) => {
                    if checked.root_identity != root {
                        return None;
                    }
                    checked.identity = identity;
                }
                Origin::Bytes(_) => return None,
            },
        }
        Some(opened)
    }
}

impl Source for Listed {
    fn read(&self, entry: u32, offset: u64, len: u32) -> Part {
        let Some(Some(served)) = self.served.get(entry as usize) else {
            return Part::status(wire::REFUSED);
        };
        let place = served.place.lock().unwrap_or_else(PoisonError::into_inner).clone();
        if let Place::Other(file) = &place
            && let Origin::Bytes(bytes) = &file.source
        {
            let start = usize::try_from(offset).unwrap_or(usize::MAX).min(bytes.len());
            let end = start.saturating_add(len as usize).min(bytes.len());
            return Part::ok(bytes.get(start..end).unwrap_or_default().to_vec());
        }
        for _ in 0..STABLE_TRIES {
            // The file read so far; another one at its path once it was replaced.
            let place = served.place.lock().unwrap_or_else(PoisonError::into_inner).clone();
            let Some(opened) = self.open(entry, &place).ok().or_else(|| self.relist(entry, served))
            else {
                return Part::status(wire::FAILED);
            };
            let Ok(before) = opened.metadata() else { return Part::status(wire::FAILED) };
            let Some(bytes) = read_range(&opened, before.len(), offset, len) else {
                return Part::status(wire::FAILED);
            };
            // Read while it was being written: again.
            let Ok(after) = opened.metadata() else { return Part::status(wire::FAILED) };
            if (after.len(), mtime_ns(&after)) != (before.len(), mtime_ns(&before)) {
                continue;
            }
            if (before.len(), mtime_ns(&before)) == (served.size, served.mtime_ns) {
                return Part::ok(bytes);
            }
            // Changed since the manifest: its stat now, which the machine takes as the file's,
            // and the bytes as they are now. Answered so for as long as it differs from the
            // manifest, so an answer lost with a dropped stream is given again.
            let stat = wire::Restat {
                size: before.len(),
                mtime_ns: mtime_ns(&before),
                mode: local::permissions_of(before.mode()),
            };
            return Part::restated(stat, &bytes);
        }
        Part::status(wire::FAILED)
    }

    fn whole(&self, entry: u32) -> Part {
        let size = self
            .served
            .get(entry as usize)
            .and_then(Option::as_ref)
            .map_or(0, |served| served.size);
        if size > u64::from(wire::MAX_READ) {
            return Part::status(wire::FAILED);
        }
        // The whole file as it is now, which may have grown since the manifest.
        let mut part = self.read(entry, 0, wire::MAX_READ);
        if part.restat().is_some_and(|(stat, _)| stat.size > u64::from(wire::MAX_READ)) {
            // Too big for a batch now: the machine reads it in ranges.
            part.keep_stat_only();
        }
        part
    }
}

/// File bytes this server answered the machine with, over every connection of one projection.
/// The log gets a `sent` line at most once a second while reads come, and after each connection.
#[derive(Default)]
struct Sent {
    reads: AtomicU64,
    bytes: AtomicU64,
    logged: Mutex<Option<Instant>>,
}

impl Sent {
    /// The log's `sent` line: reads answered and their file bytes (the wire's framing not counted).
    fn line(&self) -> Value {
        json!({
            "reads": self.reads.load(Ordering::Relaxed),
            "bytes": self.bytes.load(Ordering::Relaxed),
        })
    }

    /// Writes the `sent` line when the last was a second ago or more.
    fn log_now_and_then(&self) {
        let Ok(mut logged) = self.logged.lock() else { return };
        if logged.is_some_and(|at| at.elapsed() < Duration::from_secs(1)) {
            return;
        }
        *logged = Some(Instant::now());
        eprintln!("cmux link project: sent {}", self.line());
    }
}

/// A [`Source`] that counts what it answers in [`Sent`].
struct Counted<'a> {
    source: &'a (dyn Source + Sync),
    sent: &'a Sent,
}

impl Counted<'_> {
    fn note(&self, part: Part) -> Part {
        if part.status == wire::OK || part.status == wire::OK_ZSTD {
            self.sent.reads.fetch_add(1, Ordering::Relaxed);
            self.sent.bytes.fetch_add(part.bytes.len() as u64, Ordering::Relaxed);
            self.sent.log_now_and_then();
        }
        part
    }
}

impl Source for Counted<'_> {
    fn read(&self, entry: u32, offset: u64, len: u32) -> Part {
        self.note(self.source.read(entry, offset, len))
    }

    fn whole(&self, entry: u32) -> Part {
        self.note(self.source.whole(entry))
    }

    fn stored(&self, since: u32) -> Vec<Part> {
        self.source.stored(since)
    }
}

#[cfg(test)]
#[path = "project_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "project_heap_tests.rs"]
mod heap_tests;
