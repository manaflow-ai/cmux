//! `cmux link project`: a Mac folder projected onto a Cloud machine, not copied (RFD 0007,
//! "projected folders"; Leo, 2026-11-17: "Big folders: projection is the chosen design;
//! build it next").
//!
//! Listed by the copy's rules through a streaming external-sort builder ([`build`]), sent as a
//! stat-only compressed manifest from an unlinked temporary file ([`snapshot`]), and served from a
//! flat fixed-record disk-backed catalog ([`catalog`]). The machine mounts it (`projection-v1`,
//! `cmux_tui_core::projection`): the first turn starts at once, with every file, not a first pass.
//! Bytes come from this Mac on first read; this process serves over its own dial, redialing on drop
//! (the machine never dials in), against Cloud via `<socket>.quiet` so a dropped link never wakes
//! a paused machine.
//!
//! On by default for local-folder chats (GitHub-repo chats clone on the machine);
//! `project disable` or `CMUX_PROJECTED_FOLDERS=0` turns it off.
//!
//! Agent writes stay in the upper layer until Bring Back. `sync pull` uses a streamed base kept
//! here ([`base`], survives redial; [`stand_in`] by size+mtime), so only remote changes are hashed
//! and local changes conflict; `project back` plans from upper layer and whiteouts
//! ([`super::project_back`]).
//!
//!     cmux link project serve|back|release|pins --socket S --at REMOTE FOLDER
//!     (serve [--name N]; release [--why archived|deleted]; pin|unpin ... FOLDER PATH, offline)
//!     cmux link project enable|disable|status
//!     cmux link project sync-back|read-only on|off|status FOLDER  (RFD 0211, [`super::sync_back`])

use std::io::{BufRead as _, BufReader, Write as _};
use std::os::unix::fs::{FileExt as _, FileTypeExt as _, MetadataExt as _};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::{Context as _, bail};
use cmux_projection::link::{Source, answer_asks, answer_asks_packed};
use cmux_projection::wire::{self, Part};
use serde_json::{Value, json};

use super::local;
use crate::link::seed::carry;
use cmux_tui_core::projection::PROJECTION_EXTEND_CAPABILITY;

#[path = "project_base.rs"]
mod base;
#[path = "project_build.rs"]
mod build;
#[path = "project_cache.rs"]
mod cache;
#[path = "project_catalog.rs"]
pub(super) mod catalog;
#[path = "project_fit.rs"]
mod fit;
#[path = "project_fit_hint.rs"]
mod fit_hint;
#[path = "project_head.rs"]
mod head;
#[path = "project_plain.rs"]
mod plain;
#[path = "project_registry.rs"]
mod registry;
#[path = "project_snapshot.rs"]
pub(super) mod snapshot;
#[path = "project_sort.rs"]
mod sort;
#[path = "project_stream.rs"]
mod stream;

/// How long a start waits for the machine to mount the folder.
const START_WAIT: Duration = Duration::from_secs(120);
/// How long the server keeps dialing a machine it cannot reach before it stops.
const GIVE_UP_AFTER: Duration = Duration::from_secs(6 * 60 * 60);
/// How long the server keeps dialing once the machine's link socket file itself is gone (its link daemon exited and
/// nothing made it again): it then stops and frees the folder's listing, which it holds in memory. Leo's Mac,
/// 2026-12-03: a chat move's server for ~/Projects (3.26 M entries) held 2.1 GB for hours after its socket was gone,
/// with swap full (Leo: "so idk why the daemon/the gui itself being interactive is so dependent on ram/swap").
const GONE_GIVE_UP_AFTER: Duration = Duration::from_secs(15 * 60);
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

/// The depth-1 pack and its base that a projected machine may carry into its own git object
/// store. These files are generated outside the folder, then exposed as read-only manifest
/// entries so the projection can fetch them without asking the configured remote.
pub(super) struct CarryFiles {
    pub(super) base_path: PathBuf,
    pub(super) pack_path: PathBuf,
    pub(super) folder: PathBuf,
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

const USAGE: &str = "usage: cmux link project serve --socket S --at REMOTE [--name N] FOLDER | prewarm [--max-age S] FOLDER | stop --at \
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
        Some("prewarm") => prewarm_command(args.get(1..).unwrap_or_default()),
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
/// itself is off.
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
/// chat, so two chats on the same folder never share an upper layer.
#[must_use]
pub(crate) fn chat_name(key: &str) -> String {
    format!("chat-{key}")
}

/// Legacy mount-only name for `remote`, and the default projection name when `serve` is called
/// without `--name`.
pub(super) fn name_of(remote: &str) -> String {
    let hash = remote.bytes().fold(0xcbf2_9ce4_8422_2325_u64, |hash, byte| {
        (hash ^ u64::from(byte)).wrapping_mul(0x0100_0000_01b3)
    });
    format!("p{hash:016x}")
}

/// Projects `local` at `remote` on the machine at `socket` when projection is on and the machine
/// serves it: starts this Mac's server for it (a process of its own, which outlives this one) and
/// answers once the machine has mounted it.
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
    let log = registry::servers_dir()?;
    std::fs::create_dir_all(&log)?;
    let name = chat_name(chat);
    // Scoped by (machine, remote, projection name) so concurrent machines on the same remote path
    // keep distinct PID, lock, log, and served records.
    let slot = registry::slot_key(machine, remote, &name);
    let _registration = registry::registration_lock(&log, &slot)?;
    let stderr = std::fs::File::create(log.join(format!("{slot}.log")))?;
    let mut command = cmux_process::Command::new(exe);
    let handoff = super::store::handoff();
    command
        .args(["link", "project", "serve", "--socket"])
        .arg(socket)
        .args(["--at", remote, "--name", &name]);
    if !machine.is_empty() {
        command.args(["--machine", machine]);
    }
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
    let mut line = String::new();
    BufReader::new(stdout).read_line(&mut line).context("reading the folder's server")?;
    let answer: Value = serde_json::from_str(line.trim())
        .with_context(|| format!("the folder's server answered {line:?}"))?;
    if ok(&answer) {
        let scoped = registry::ScopedRecord {
            remote: remote.to_owned(),
            name: name.clone(),
            served: ServerRecord {
                machine: machine.to_owned(),
                chat: chat.to_owned(),
                local: local.to_path_buf(),
            },
        };
        let _ = registry::write_registration(&log, &slot, child.id(), &scoped);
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

/// `stop --at REMOTE`: ends the server(s) [`start`] left running for projections at `REMOTE`.
fn stop(args: &[String]) -> anyhow::Result<Value> {
    let at = match args {
        [flag, at] if flag == "--at" => at,
        _ => bail!("usage: cmux link project stop --at REMOTE"),
    };
    let stopped = stop_server(at)?;
    Ok(json!({"ok": true, "stopped": stopped}))
}

/// Stops only the server registered for this projection on this machine.
pub(super) fn stop_recorded_server(
    socket: &Path,
    record: &super::project_back::Recorded,
) -> anyhow::Result<bool> {
    registry::stop_recorded_server(socket, record)
}

/// Stops the server for a released or brought-back projection without touching other machines.
pub(super) fn stop_released_server(
    socket: &Path,
    record: &super::project_back::Recorded,
) -> anyhow::Result<bool> {
    registry::stop_released_server(socket, record)
}

/// Ends all servers [`start`] left running for `remote`. Whether any was ended.
pub(crate) fn stop_server(remote: &str) -> anyhow::Result<bool> {
    registry::stop_all_at(remote)
}

/// What a projection server [`start`] left serves (its legacy `.served` file or scoped record's
/// payload): machine id (`identify`'s `session_id`), chat key, and this Mac's folder.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct ServerRecord {
    pub(crate) machine: String,
    pub(crate) chat: String,
    pub(crate) local: PathBuf,
}

impl ServerRecord {
    #[cfg(test)]
    fn encode(&self) -> Vec<u8> {
        use std::os::unix::ffi::OsStrExt as _;
        let mut bytes = self.machine.as_bytes().to_vec();
        bytes.push(0);
        bytes.extend_from_slice(self.chat.as_bytes());
        bytes.push(0);
        bytes.extend_from_slice(self.local.as_os_str().as_bytes());
        bytes
    }

    pub(super) fn decode(bytes: &[u8]) -> Option<Self> {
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

/// What the live server for `(machine, remote)` serves; None when none is live.
pub(crate) fn projected_at(machine: Option<&str>, remote: &str) -> Option<ServerRecord> {
    registry::projected_at(machine, remote)
}

/// A new projection name for a chat that moves to a machine (Move to Cloud's `cmux link seed
/// push`): one per move, so a later move never mounts an earlier move's edits over newer files.
#[must_use]
pub(crate) fn move_key(remote: &str) -> String {
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |since| since.as_nanos());
    format!("move-{}-{:x}", name_of(remote), u64::try_from(now).unwrap_or(u64::MAX))
}

/// [`start`] after ending any server already projecting `local` at `remote` to the same machine
/// (servers projecting to other machines continue running).
pub(crate) fn restart(
    socket: &Path,
    local: &Path,
    remote: &str,
    chat: &str,
) -> anyhow::Result<Result<Value, NotProjected>> {
    if enabled() {
        let machine = machine_id(socket).unwrap_or_default();
        registry::stop_matching_on_machine(&machine, local, remote)?;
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
pub(super) fn machine_id(socket: &Path) -> Option<String> {
    let identity = super::machine_call(socket, "identify", json!({})).ok()?;
    identity.get("session_id").and_then(Value::as_str).map(str::to_owned)
}

/// `prewarm [--max-age S] FOLDER`: builds and caches `FOLDER`'s projection manifest and catalog
/// under its per-folder single-flight lock so a subsequent Cloud start extends immediately.
fn prewarm_command(args: &[String]) -> anyhow::Result<Value> {
    let mut folder: Option<PathBuf> = None;
    let mut max_age: Option<Duration> = None;
    let mut words = args.iter();
    while let Some(word) = words.next() {
        match word.as_str() {
            "--max-age" => {
                let raw = words.next().context("--max-age expects seconds")?;
                let secs: u64 = raw.parse().context("--max-age must be non-negative seconds")?;
                max_age = Some(Duration::from_secs(secs));
            }
            other if other.starts_with("--") => bail!("unknown flag {other}"),
            other => folder = Some(PathBuf::from(other)),
        }
    }
    let folder = folder.context("the folder is required")?;
    cache::prewarm(&folder, max_age)
}

/// `serve`: builds the streaming catalog and compressed snapshot, dials the machine, streams the
/// manifest, prints the machine's ready line, and serves reads until the machine is gone.
fn serve_command(args: &[String]) -> anyhow::Result<Value> {
    let (mut socket, mut at, mut name, mut folder, mut any_size) = (None, None, None, None, false);
    let mut machine_arg: Option<String> = None;
    let mut store_handed = false;
    let mut head_first = None;
    let mut words = args.iter();
    while let Some(word) = words.next() {
        match word.as_str() {
            "--socket" => socket = words.next().map(PathBuf::from),
            "--at" => at = words.next().cloned(),
            "--name" => name = words.next().cloned(),
            "--machine" => machine_arg = words.next().cloned(),
            "--head-first" => head_first = Some(true),
            "--whole-folder" => head_first = Some(false),
            "--any-size" => any_size = true,
            "--store-stdin" => store_handed = true,
            other if other.starts_with("--") => bail!("unknown flag {other}"),
            other => folder = Some(PathBuf::from(other)),
        }
    }
    if store_handed && let Err(error) = super::store::take_handoff(&mut std::io::stdin().lock()) {
        eprintln!("cmux link project: no store for the listing: {error:#}");
    }
    let socket = socket.context("--socket is required")?;
    let at = at.context("--at is required")?;
    let folder = folder.context("the folder is required")?;
    let name = name.unwrap_or_else(|| name_of(&at));
    let folder = std::fs::canonicalize(&folder)
        .with_context(|| format!("cannot open {}", folder.display()))?;
    let _ = SERVED_FOLDER.set(folder.to_string_lossy().into_owned());
    let started = Instant::now();
    let _ = any_size;

    let identity = if head_first.is_none() || machine_arg.is_none() {
        serving_identity(&socket)
    } else {
        None
    };
    let machine = machine_arg.unwrap_or_else(|| {
        identity
            .as_ref()
            .and_then(|id| id.get("session_id").and_then(Value::as_str))
            .unwrap_or_default()
            .to_owned()
    });
    let use_head = head_first.unwrap_or_else(|| {
        identity.as_ref().is_some_and(|id| supports(id, PROJECTION_EXTEND_CAPABILITY))
    });
    if use_head {
        return head::serve_head(&socket, &machine, &name, &at, &folder, started);
    }

    let want_base = !super::base::kept(&folder, &at);
    let (built, carry, cached) = cache::load_or_build(&folder, &[], want_base, None)?;
    if cached {
        eprintln!(
            "cmux link project: cache hit {}",
            json!({
                "entries": built.entries,
                "manifest_bytes": built.snapshot.len(),
            })
        );
    }
    let listed_ms = elapsed_ms(started);
    let encoded_ms = listed_ms;
    let (stream, mut answer) =
        dial(&socket, &name, &at, Some(&built.snapshot), Offer::Full, false)?;
    if !ok(&answer) {
        return Ok(answer);
    }
    let packed = packs(&answer);
    if let Some(base_stage) = built.base_stage
        && let Err(error) = base_stage.commit(&folder, &at)
    {
        eprintln!("cmux link project: no base for Bring Back: {error:#}");
    }
    let timing = ready_timing(
        built.entries,
        listed_ms,
        encoded_ms,
        built.snapshot.len(),
        elapsed_ms(started),
        answer.pointer("/data/mount_ms").and_then(Value::as_u64),
    );
    stamp_ready(&mut answer, timing, built.kept_count);
    let slot = registry::slot_key(&machine, &at, &name);
    let _lock = registry::hold_lock(&slot);
    record_listing(Some(&machine), &name, &at, &folder, &built.snapshot);
    print_ready(&answer);
    serve_full(
        &socket,
        &name,
        &at,
        &folder,
        &built.snapshot,
        &built.catalog,
        built.hot_newest,
        (stream, packed),
    );
    drop(carry);
    Ok(Value::Null)
}

fn record_listing(
    machine: Option<&str>,
    name: &str,
    at: &str,
    folder: &Path,
    snap: &snapshot::Snapshot,
) {
    if let Err(error) = super::project_back::record_snapshot(machine, name, at, folder, snap) {
        eprintln!("cmux link project: cannot keep the manifest for Bring Back: {error:#}");
    }
}

/// Logs the start's gate split ([`ready_timing`]) and puts it on the ready answer's data.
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
#[allow(clippy::too_many_arguments, reason = "forwards projection serving context cleanly")]
fn serve_full(
    socket: &Path,
    name: &str,
    at: &str,
    folder: &Path,
    snap: &snapshot::Snapshot,
    catalog: &catalog::Catalog,
    hot_newest: Vec<u32>,
    stream: (BufReader<UnixStream>, bool),
) {
    let published: Published = Arc::new(Mutex::new(None));
    let mut revisions = Revisions { published: Arc::clone(&published), resent: 0 };
    let pair = pair_of(name);
    std::thread::scope(|scope| {
        if super::store::on() {
            scope.spawn(|| match super::store::publish_catalog(catalog, &pair) {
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
        if super::project_hot::enabled() {
            scope.spawn(move || {
                let dirty = super::project_hot::dirty(folder);
                let hot = super::project_hot::pick_catalog(catalog, &dirty, &hot_newest);
                super::project_hot::warm(socket, name, &hot);
            });
        }
        serve_until_gone(socket, name, at, snap, catalog, stream, &mut revisions);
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

/// The machine's link socket and its quiet socket are both missing: no link daemon serves that path now.
fn socket_gone(socket: &Path) -> bool {
    !socket.exists() && quiet_socket(socket).is_none()
}

fn elapsed_ms(since: Instant) -> u64 {
    u64::try_from(since.elapsed().as_millis()).unwrap_or(u64::MAX)
}

fn serve_until_gone(
    socket: &Path,
    name: &str,
    at: &str,
    snap: &snapshot::Snapshot,
    source: &(dyn Source + Sync),
    first: (BufReader<UnixStream>, bool),
    revisions: &mut Revisions,
) {
    let mut stream = Some(first);
    let sent = Sent::default();
    let counted = Counted { source, sent: &sent };
    let mut unreachable_since: Option<Instant> = None;
    let mut socket_gone_since: Option<Instant> = None;
    let mut backoff = Duration::from_millis(200);
    let mut via_quiet = quiet_socket(socket).is_some();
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
        if socket_gone(socket) {
            if socket_gone_since.get_or_insert_with(Instant::now).elapsed() > GONE_GIVE_UP_AFTER {
                eprintln!(
                    "cmux link project: {at}: the machine's socket {} is gone for {} s; stopping",
                    socket.display(),
                    GONE_GIVE_UP_AFTER.as_secs()
                );
                return;
            }
        } else {
            socket_gone_since = None;
        }
        if since.elapsed() > GIVE_UP_AFTER {
            eprintln!(
                "cmux link project: {at} unreachable for {} s; stopping",
                GIVE_UP_AFTER.as_secs()
            );
            return;
        }
        std::thread::sleep(retry_wait(via_quiet, &mut backoff));
        let (dialed, quiet) = redial(socket, name, at, None, Offer::Attach);
        via_quiet = quiet;
        match dialed {
            Ok((reader, answer)) if ok(&answer) => stream = Some((reader, packs(&answer))),
            Ok((_, answer)) if code(&answer) == Some("projection.unknown") => {
                let by_store = revisions
                    .reference()
                    .map(|reference| redial(socket, name, at, None, Offer::Revision(&reference)).0);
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
                        revisions.resent = revisions.resent.saturating_add(1);
                        eprintln!(
                            "cmux link project: sending the whole listing ({} so far)",
                            revisions.resent
                        );
                        redial(socket, name, at, Some(snap), Offer::Full).0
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
    Attach,
    Full,
    Revision(&'a Value),
    Head,
    Extend,
}

fn note_failure(last: &mut Option<String>, error: &anyhow::Error) {
    let text = format!("{error:#}");
    if last.as_deref() != Some(text.as_str()) {
        eprintln!("cmux link project: {text}");
        *last = Some(text);
    }
}

fn retry_wait(via_quiet: bool, backoff: &mut Duration) -> Duration {
    if via_quiet {
        return QUIET_RETRY;
    }
    let wait = *backoff;
    *backoff = (*backoff * 2).min(Duration::from_secs(10));
    wait
}

fn quiet_socket(socket: &Path) -> Option<PathBuf> {
    let mut path = socket.as_os_str().to_owned();
    path.push(".quiet");
    let path = PathBuf::from(path);
    std::fs::symlink_metadata(&path).ok().filter(|meta| meta.file_type().is_socket())?;
    Some(path)
}

fn redial(
    socket: &Path,
    name: &str,
    at: &str,
    snap: Option<&snapshot::Snapshot>,
    offer: Offer<'_>,
) -> (anyhow::Result<(BufReader<UnixStream>, Value)>, bool) {
    if let Some(quiet) = quiet_socket(socket)
        && let Ok(stream) = UnixStream::connect(&quiet)
    {
        return (ask(stream, name, at, snap, offer, true), true);
    }
    (dial(socket, name, at, snap, offer, true), false)
}

fn dial(
    socket: &Path,
    name: &str,
    at: &str,
    snap: Option<&snapshot::Snapshot>,
    offer: Offer<'_>,
    redial: bool,
) -> anyhow::Result<(BufReader<UnixStream>, Value)> {
    let stream = UnixStream::connect(socket)
        .with_context(|| format!("cannot reach the machine at {}", socket.display()))?;
    ask(stream, name, at, snap, offer, redial)
}

const UNANSWERED: &str = "the machine closed the link without answering (asleep or unreachable)";

fn unanswered(error: std::io::Error) -> anyhow::Error {
    use std::io::ErrorKind::{
        BrokenPipe, ConnectionAborted, ConnectionReset, TimedOut, UnexpectedEof, WouldBlock,
    };
    match error.kind() {
        ConnectionReset | ConnectionAborted | BrokenPipe | UnexpectedEof => {
            anyhow::anyhow!("{UNANSWERED}: {error}")
        }
        // A read past its timeout: `WouldBlock` on macOS ("Resource temporarily unavailable (os
        // error 35)"), `TimedOut` on Linux. Named as the wait it is, never as the errno.
        WouldBlock | TimedOut => {
            anyhow::anyhow!("the machine did not answer within {START_WAIT:?}")
        }
        _ => error.into(),
    }
}

fn ask(
    mut stream: UnixStream,
    name: &str,
    at: &str,
    snap: Option<&snapshot::Snapshot>,
    offer: Offer<'_>,
    redial: bool,
) -> anyhow::Result<(BufReader<UnixStream>, Value)> {
    let manifest_bytes = snap.map_or(0, snapshot::Snapshot::len);
    let mut line = json!({
        "id": 1,
        "cmd": cmux_tui_core::projection::SERVE,
        "name": name,
        "at": at,
        "manifest_bytes": manifest_bytes,
        "redial": redial,
        "lines": true,
        "wire": cmux_tui_core::projection::WIRE,
    });
    if let (Some(from), Some(object)) = (SERVED_FOLDER.get(), line.as_object_mut()) {
        object.insert("from".into(), json!(from));
    }
    let read_only = SERVED_FOLDER
        .get()
        .is_some_and(|from| super::sync_back::read_only(Path::new(from)).is_some());
    if let (true, Some(object)) = (read_only, line.as_object_mut()) {
        object.insert("read_only".into(), json!(true));
    }
    let extra = match offer {
        Offer::Attach | Offer::Full => None,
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
        .and_then(|()| match snap {
            Some(snap) => snap.send(&stream),
            None => snapshot::Snapshot::send_slice(&[], &stream),
        })
        .and_then(|()| stream.flush());
    if let Err(error) = sent {
        return Err(unanswered(error));
    }
    stream.set_read_timeout(Some(START_WAIT))?;
    let mut reader = BufReader::with_capacity(256 * 1024, stream);
    let mut answer = String::new();
    if reader.read_line(&mut answer).map_err(unanswered)? == 0 {
        bail!(UNANSWERED);
    }
    reader.get_ref().set_read_timeout(Some(cmux_projection::link::MAC_IDLE))?;
    reader.get_ref().set_write_timeout(Some(cmux_projection::link::MAC_IDLE))?;
    let answer: Value = serde_json::from_str(answer.trim())
        .with_context(|| format!("the machine answered {answer:?}"))?;
    read_only_kept(read_only, &answer)?;
    Ok((reader, answer))
}

/// The error code when a read-only folder's machine mounted it writable.
pub(crate) const READ_ONLY_UNSUPPORTED: &str = "projection.read_only_unsupported";

/// `Err` when `read_only` was asked and the machine's mount answer does not say it is.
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

/// Builds the carry files for the default-on projection swap.
fn projection_carry(folder: &Path) -> Option<CarryFiles> {
    if !cmux_projection::git_swap::enabled() {
        return None;
    }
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

/// What a projected file's bytes are named by in Bring Back's base until a pull reads them.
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

pub(super) fn mtime_ns(meta: &std::fs::Metadata) -> i64 {
    meta.mtime().saturating_mul(1_000_000_000).saturating_add(meta.mtime_nsec())
}

/// Up to `len` bytes of `opened` at `offset`, cut at `size`; `None` when it cannot be read.
pub(super) fn read_range(
    opened: &std::fs::File,
    size: u64,
    offset: u64,
    len: u32,
) -> Option<Vec<u8>> {
    let want = u64::from(len).min(size.saturating_sub(offset));
    let mut bytes = vec![0u8; usize::try_from(want).unwrap_or(0)];
    let mut got = 0usize;
    while let Some(rest) = bytes.get_mut(got..).filter(|rest| !rest.is_empty()) {
        match opened.read_at(rest, offset.saturating_add(got as u64)) {
            Ok(0) => break,
            Ok(read) => got = got.saturating_add(read),
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
            Err(_) => return None,
        }
    }
    bytes.truncate(got);
    Some(bytes)
}

/// File bytes this server answered the machine with, over every connection of one projection.
#[derive(Default)]
struct Sent {
    reads: AtomicU64,
    bytes: AtomicU64,
    logged: Mutex<Option<Instant>>,
}

impl Sent {
    fn line(&self) -> Value {
        json!({
            "reads": self.reads.load(Ordering::Relaxed),
            "bytes": self.bytes.load(Ordering::Relaxed),
        })
    }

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
