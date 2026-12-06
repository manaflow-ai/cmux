//! `cmux link machine update --socket PATH`: updates a Cloud machine's
//! cmux-tui in place to this client's own build (cx-rppd.13), so a machine
//! whose image baked an older build serves the verbs Move to Cloud, Bring
//! Back Local and local access need ([`super::machine_gate`]).
//!
//! `--socket` is the machine daemon's socket as this Mac reaches it (the
//! socket `cmux link agent move --to-socket` takes). Nothing here takes a
//! path, URL, checksum or command from the caller:
//!
//! 1. The machine's `identify` must show it outdated by the gate's own rule
//!    (another build that lacks one of those verbs); a machine that serves
//!    them all is left alone. (A newer build that lacks one, say without
//!    acpmux configured, is not told apart: there is no version order to
//!    compare yet.) With `--to-bundled` (Update Everything, cx-1mbnu) any
//!    machine whose daemon reports another build than this client's own (or
//!    none) is updated, so every machine runs the build the app bundles.
//!    Two apps of different builds that share a machine therefore each move
//!    it to their own build, also back to an older one; accepted, as Update
//!    Everything only runs when a person asks for it in that app. With
//!    `--if-older` too (the app's automatic update) only a machine whose
//!    build is older than this client's is updated, by the source commit
//!    time both report (`build_time`, [`machine_is_older`]), so two apps of
//!    different builds never move a machine back. It
//!    must serve `fs-v1` and `detached-terminals-v1`, and run the daemon from
//!    `<home>/.cmux/bin/cmux-tui`, the binary its supervisor restarts.
//! 2. The new build is this client's own Linux build, pinned by the signed
//!    manifest beside this executable (`cmux_remote::pinned_linux_payload`):
//!    shipped there, or downloaded once from the immutable per-commit release
//!    and checked against the pin. A payload that does not match is refused
//!    before anything reaches the machine. A build without a manifest (dev
//!    builds) pins its own commit's published manifest, or that of the commit
//!    that published its cmux-tui tree.
//! 3. It is written beside the daemon's binary through `fs-v1`, then run once
//!    in a detached terminal of the machine's own daemon, as the daemon's own
//!    user, with a fixed argv ([`apply`]): it checks its own checksum again,
//!    keeps the running binary as `cmux-tui.prev`, renames itself over the
//!    binary and ends the daemon with SIGTERM (SIGKILL once a minute passes),
//!    which leaves every terminal
//!    host and chat running. The supervisor starts the new binary, which
//!    adopts them. A new daemon that does not serve within 10 minutes is
//!    rolled back to `cmux-tui.prev`. On a self-updating image (the daemon runs
//!    from the store) the step hands the build to the machine's updater
//!    instead ([`install_target`]). That updater refuses a build older than
//!    one it applied (`older`); for `--to-bundled` without `--if-older` the
//!    step then renames the build over the work user's store link and restarts
//!    the daemon and acpmux on it, which turns the machine's updater off for
//!    that machine ([`route_args`]); otherwise the machine is left as it is
//!    (`machine_update_foreign_daemon`).
//! 4. This command waits for the outcome the apply step records next to the
//!    binary and answers one JSON line: `{"ok":true,"updated":true,"build":..,
//!    "previous_build":..}`, `{"ok":true,"updated":false,..}` for a machine
//!    that needs nothing, or `{"ok":false,"error":..,"error_code":..}` (exit 1;
//!    bad usage exits 64).

use cmux_json::JsonSet as _;

pub mod apply;

use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use super::machine_gate;

const USAGE: &str =
    "usage: cmux link machine update --socket MACHINE_DAEMON_SOCKET [--to-bundled [--if-older]]";
/// Every Cloud image bakes an x86_64 machine (images/cmux-vm inputs.lock.json).
const CLOUD_ARCH: &str = "x86_64";
/// The verbs whose absence makes a machine worth updating.
const NEEDED: [&str; 4] = [
    cmux_tui_core::fs_ops::FS_CAPABILITY,
    cmux_tui_core::server::agent_transfer::AGENT_TRANSFER_CAPABILITY,
    cmux_tui_core::server::agent_transfer::access_requests::ACCESS_REQUEST_CAPABILITY,
    cmux_tui_core::server::agent_transfer::chat_folders::CHAT_FOLDER_CAPABILITY,
];
/// What the old daemon must serve for the update to reach it.
const REACHES: [&str; 2] = [cmux_tui_core::fs_ops::FS_CAPABILITY, "detached-terminals-v1"];
/// Longer than the apply step's own waits (its daemon exit, the new
/// daemon, a rollback): a daemon replays its journal before it listens.
const OUTCOME_TIMEOUT: Duration = Duration::from_secs(25 * 60);
/// Once the new build answers, how long to wait for the recorded outcome.
const OUTCOME_GRACE: Duration = Duration::from_secs(60);

struct Failed {
    code: &'static str,
    error: String,
    /// `build`: the machine's `build_commit` this answer is about (a machine too old to update
    /// in place: what the caller may install over by other means, and only while it still runs it).
    build: Option<String>,
}

impl Failed {
    fn new(code: &'static str, error: impl Into<String>) -> Self {
        Self { code, error: error.into(), build: None }
    }

    /// Names the build the machine ran when this answer was decided.
    fn about(mut self, identity: &Value) -> Self {
        self.build = identity["build_commit"].as_str().filter(|b| !b.is_empty()).map(str::to_owned);
        self
    }
}

pub(super) fn run(args: &[String]) -> i32 {
    if matches!(args.first().map(String::as_str), Some("-h" | "--help" | "help")) {
        println!("{USAGE}");
        return 0;
    }
    let Some(request) = parse(args) else {
        eprintln!("{USAGE}");
        return 64;
    };
    match update_when_free(&request, BUSY_PATIENCE) {
        Ok(mut line) => {
            line.set("ok", json!(true));
            println!("{line}");
            0
        }
        Err(failed) => {
            let mut line = json!({"ok": false, "error": failed.error, "error_code": failed.code});
            if let Some(build) = failed.build {
                line.set("build", json!(build));
            }
            println!("{line}");
            1
        }
    }
}

/// How long a `busy` machine (another update of it runs, or its daemon
/// restarted since it was read) is waited for: the update starts over by
/// itself, and a machine the other update already moved to this build ends
/// as `updated: false`.
const BUSY_PATIENCE: Duration = Duration::from_secs(120);

/// [`update`], started over while the machine answers `busy`.
fn update_when_free(request: &Request, patience: Duration) -> Result<Value, Failed> {
    retry_busy(patience, || update(request))
}

fn retry_busy<T>(
    patience: Duration,
    mut attempt: impl FnMut() -> Result<T, Failed>,
) -> Result<T, Failed> {
    use cmux_tui_core::retry::{Attempt, Patience};
    Patience::new("the machine's other update to finish", patience)
        .spaced(Duration::from_secs(2), Duration::from_secs(15))
        .run(|| match attempt() {
            Err(failed) if failed.code == "machine_update_busy" => Err(Attempt::Retry(failed)),
            Err(failed) => Err(Attempt::Fail(failed)),
            Ok(value) => Ok(value),
        })
}

/// One `link machine update`'s arguments.
#[derive(Debug, PartialEq, Eq)]
struct Request {
    socket: PathBuf,
    /// `--to-bundled`: update whenever the machine runs another build than
    /// this client's own, not only when it lacks one of [`NEEDED`] (also to
    /// an older build: two apps that share a machine each move it to their
    /// own).
    to_bundled: bool,
    /// `--if-older`, only with `--to-bundled`: and only when the machine's
    /// build is older than this client's ([`machine_is_older`]).
    if_older: bool,
}

/// `update --socket PATH [--to-bundled [--if-older]]`, flags in any order;
/// None for anything else.
fn parse(args: &[String]) -> Option<Request> {
    let mut rest = args.iter();
    if rest.next().map(String::as_str) != Some("update") {
        return None;
    }
    let (mut socket, mut to_bundled, mut if_older) = (None, false, false);
    while let Some(arg) = rest.next() {
        match arg.as_str() {
            "--socket" if socket.is_none() => socket = Some(PathBuf::from(rest.next()?)),
            "--to-bundled" if !to_bundled => to_bundled = true,
            "--if-older" if !if_older => if_older = true,
            _ => return None,
        }
    }
    if if_older && !to_bundled {
        return None;
    }
    Some(Request { socket: socket?, to_bundled, if_older })
}

/// Whether a machine whose daemon reports `remote` as its `build_time` runs
/// an older build than this client, built at `local` (unix seconds of each
/// source commit). A daemon that reports none (a build from before
/// `build_time` in `identify`, or one that does not know its time) is
/// older, as `cmux_remote::update_need` counts a remote without facts. A
/// client that does not know its own time orders nothing. The same time is
/// the same source tree: not older.
pub(super) fn machine_is_older(remote: Option<u64>, local: u64) -> bool {
    local != 0 && remote.is_none_or(|remote| remote == 0 || remote < local)
}

fn update(request: &Request) -> Result<Value, Failed> {
    let socket = request.socket.as_path();
    let before = machine_gate::reach(socket)
        .map_err(|unreached| Failed::new("machine_unreachable", unreached.to_string()))?;
    let previous = machine_gate::build_id(&before).map(str::to_owned);
    let current = if request.to_bundled {
        previous.as_deref() == Some(cmux_tui_support::build_identity_store::identity())
    } else {
        machine_gate::outdated_identity(&before, &NEEDED).is_none()
    };
    if current {
        return Ok(json!({"updated": false, "build": previous}));
    }
    if request.if_older {
        // The build time only comes with `revisions`; a daemon from before it
        // answers without one. One that does not answer now is not ordered:
        // a newer machine must never be moved back on a lost reply.
        let revisions = machine_gate::call(socket, json!({"cmd": "identify", "revisions": true}))
            .map_err(|error| {
            Failed::new(
                "machine_unreachable",
                format!("the machine daemon did not say its build time: {error}"),
            )
        })?;
        if !machine_is_older(revisions["build_time"].as_u64(), cmux_tui_support::build_identity_store::time()) {
            return Ok(json!({"updated": false, "build": previous, "not_older": true}));
        }
    }
    let served = machine_gate::served(&before).unwrap_or_default();
    if let Some(missing) = REACHES.iter().find(|capability| !served.contains(capability)) {
        return Err(Failed::new(
            "machine_update_unsupported",
            format!(
                "the machine's cmux-tui is too old to update in place (no {missing}); recreate the machine"
            ),
        )
        .about(&before));
    }
    let (install, route) = install_target(&before).ok_or_else(|| {
        Failed::new(
            "machine_update_unsupported",
            "the machine's daemon does not run from ~/.cmux/bin/cmux-tui; recreate the machine",
        )
        .about(&before)
    })?;
    let daemon_pid = before["pid"].as_u64().ok_or_else(|| {
        Failed::new("machine_update_unsupported", "the machine daemon named no pid").about(&before)
    })?;
    let (payload, sha256, pinned_commit) = pinned_payload()?;
    // A tree-mode DEV bundle pins the build its tree's publishing commit
    // made, which identifies as that commit: a machine already on it runs
    // this client's tree, and updating it again would never end.
    if previous.as_deref() == Some(pinned_commit.as_str()) {
        return Ok(json!({"updated": false, "build": previous, "same_tree": true}));
    }
    let folder = install.rsplit_once('/').map_or("", |(folder, _)| folder).to_owned();
    let nonce = nonce();
    // Both named by this update alone, so two updates never share a file.
    let staged = format!("{folder}/.cmux-tui.update-{nonce}");
    let result = format!("{folder}/.cmux-tui.update-{nonce}.json");
    if let Err(failed) = stage(socket, &payload, &sha256, &staged, &nonce) {
        let _ = super::sync_cli::delete_remote(socket, &staged);
        return Err(failed);
    }
    let mut argv = apply::argv(&staged, &sha256, &install, daemon_pid, &result);
    argv.extend(route_args(route, request));
    let terminal = match start(socket, &argv, &folder, &staged, &result, daemon_pid) {
        Ok(terminal) => terminal,
        Err(failed) => {
            let _ = super::sync_cli::delete_remote(socket, &staged);
            return Err(failed);
        }
    };
    let outcome = wait_for_outcome(socket, &result, daemon_pid);
    // Best effort: the apply step has ended (or the wait gave up), so its
    // terminal, its outcome and a staged copy it did not rename go.
    if let Some(terminal) = terminal {
        let _ =
            machine_gate::call(socket, json!({"cmd": "close-terminal", "terminal_id": terminal}));
    }
    let _ = super::sync_cli::delete_remote(socket, &result);
    let _ = super::sync_cli::delete_remote(socket, &staged);
    let claim = apply::claim_path(Path::new(&result));
    if let Some(claim) = claim.to_str() {
        let _ = super::sync_cli::delete_remote(socket, claim);
    }
    let build = outcome?;
    Ok(json!({"updated": true, "build": build, "previous_build": previous}))
}

/// The apply step's flags past [`apply::argv`] for `route`: `--route store`, and with it
/// [`apply::IN_PLACE_FLAG`] for the explicit ask (`--to-bundled` without `--if-older`), so
/// a store that refuses this build as older than one it applied gets it in place. The
/// automatic update (`--if-older`) never moves a machine back.
fn route_args(route: apply::Route, request: &Request) -> Vec<String> {
    let mut args = Vec::new();
    // The app's automatic update (`--if-older`) never restarts a machine whose agents work: its daemon and acpmux
    // restart under them, which dropped a Cloud chat mid-start and lost its credential (cmux#57192). It answers
    // busy and the app asks again later. A start's own update (no `--if-older`) must run, and runs.
    if request.if_older {
        args.push(apply::IF_IDLE_FLAG.to_owned());
    }
    if route != apply::Route::Store {
        return args;
    }
    args.extend(["--route".to_owned(), "store".to_owned()]);
    if request.to_bundled && !request.if_older {
        args.push(apply::IN_PLACE_FLAG.to_owned());
    }
    args
}

/// How long to wait before each look at a machine whose answer to the start
/// was lost, and so how many tries the start gets.
const LOST_START_BACKOFF: [Duration; 3] =
    [Duration::from_secs(5), Duration::from_secs(10), Duration::from_secs(20)];

/// Starts the apply step in a detached terminal: its terminal id (None when
/// the daemon named none, or the answer was lost but the step had begun).
///
/// A daemon that refuses fails the update. An answer that never came (a
/// timeout, a close, an answer past the limit) does not say whether the
/// terminal started: the apply step may already have replaced the daemon,
/// which ends the connection. So each time the machine is looked at again
/// after a backoff: a step that began goes on to wait for its outcome, and
/// one that did not is started again. Still lost after every try is
/// `machine_unreachable`, a quiet retry for the app, not a failure.
fn start(
    socket: &Path,
    argv: &[String],
    folder: &str,
    staged: &str,
    result: &str,
    daemon_pid: u64,
) -> Result<Option<String>, Failed> {
    let request = json!({"cmd": "create-terminal", "detached": true, "argv": argv, "cwd": folder,
                         "name": "cmux machine update"});
    let mut lost = String::new();
    for (attempt, backoff) in std::iter::once(None).chain(LOST_START_BACKOFF.map(Some)).enumerate()
    {
        if let Some(backoff) = backoff {
            std::thread::sleep(backoff);
            let seen = AfterLostStart {
                daemon_pid: machine_gate::identify(socket)
                    .map(|now| now.get("pid").and_then(Value::as_u64)),
                apply_seen: !matches!(super::sync_cli::remote_kind(socket, result), Ok(None)),
                staged_present: matches!(super::sync_cli::remote_kind(socket, staged), Ok(Some(_))),
            };
            if lost_start_began(&seen, daemon_pid) {
                return Ok(None);
            }
        }
        match machine_gate::call_checked(socket, request.clone()) {
            Ok(data) => return Ok(data["terminal_id"].as_str().map(str::to_owned)),
            Err(machine_gate::CallFailure::Refused(why)) => {
                return Err(Failed::new(
                    "machine_update_failed",
                    format!("the update did not start: {why}"),
                ));
            }
            Err(machine_gate::CallFailure::Lost(why)) => {
                lost = format!("{why} (try {})", attempt + 1);
            }
        }
    }
    Err(Failed::new(
        "machine_unreachable",
        format!("the update did not start: {lost}; it is tried again later"),
    ))
}

/// What a machine shows a while after a start whose answer was lost.
struct AfterLostStart {
    /// The pid `identify` names: `Some(None)` for an answer without one,
    /// None when the daemon did not answer.
    daemon_pid: Option<Option<u64>>,
    /// The apply step's outcome file exists (it writes `running` once it
    /// holds the update lock), or whether it does is not known.
    apply_seen: bool,
    /// The staged build is known to be still at its staged path.
    staged_present: bool,
}

/// Whether the apply step began despite the lost answer: its outcome file
/// exists (`running` from the moment it holds the update lock), the staged
/// build was renamed over the binary, or the daemon it was to replace no
/// longer answers or is another process. Anything not known counts as
/// began. Only the same daemon still serving, the staged build in place and
/// no outcome file mean it never ran, so starting it again cannot run it
/// twice (and a second run would find the lock held and leave the first
/// run's outcome file alone).
fn lost_start_began(seen: &AfterLostStart, old_pid: u64) -> bool {
    seen.apply_seen || !seen.staged_present || seen.daemon_pid != Some(Some(old_pid))
}

/// Where the new build goes and how, from `identify`'s `cli_path` (the daemon's own
/// binary, its symlinks resolved): a daemon run from `<home>/.cmux/bin/cmux-tui` gets
/// the build renamed over that file ([`apply::Route::Work`]). A Cloud machine of the
/// self-updating image runs it from its store (`/opt/cmux/store/<sha>/cmux-tui`, which
/// the work user's `~/.cmux/bin/cmux-tui` links to through `/opt/cmux/current`): there
/// the build goes into the store as the machine's next profile, so the session host,
/// acpmux (which starts every agent) and `cmux host` all run it
/// ([`apply::Route::Store`], `cmux host update install`). None for any other place.
fn install_target(identity: &Value) -> Option<(String, apply::Route)> {
    let path = identity["cli_path"].as_str()?;
    let plain = path.starts_with('/') && path.split('/').all(|part| part != ".." && part != ".");
    if plain && path.ends_with("/.cmux/bin/cmux-tui") {
        return Some((path.to_owned(), apply::Route::Work));
    }
    let entry = path.strip_prefix(STORE_PREFIX)?.strip_suffix("/cmux-tui")?;
    (plain && apply::is_sha256(entry)).then(|| (CLOUD_WORK_LINK.to_owned(), apply::Route::Store))
}

/// The self-updating image's store (cmux-host `updater::store::STORE_DIR`).
const STORE_PREFIX: &str = "/opt/cmux/store/";
/// The Cloud work user's cmux-tui, a link into the store's current profile
/// (cmux-host `updater::WORK_CMUX_TUI_LINK`).
const CLOUD_WORK_LINK: &str = "/home/cmux/.cmux/bin/cmux-tui";

/// This client's pinned Linux build, its SHA-256 and the commit that built it.
fn pinned_payload() -> Result<(PathBuf, String, String), Failed> {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| Failed::new("machine_update_failed", e.to_string()))?;
    match runtime
        .block_on(cmux_remote::pinned_linux_payload(CLOUD_ARCH, cmux_tui_support::build_identity_store::identity()))
    {
        Ok(Some(pinned)) if apply::is_sha256(&pinned.sha256) => {
            Ok((pinned.path, pinned.sha256, pinned.commit))
        }
        Ok(Some(_)) => {
            Err(Failed::new("machine_update_payload_rejected", "the pinned checksum is malformed"))
        }
        Ok(None) => Err(Failed::new(
            "machine_update_unavailable",
            "this cmux build carries no pinned machine build, and none is published for its commit or cmux-tui tree yet",
        )),
        Err(cmux_remote::ssh_bootstrap::BootstrapError::PayloadDownload(why)) => {
            Err(Failed::new("machine_update_download_failed", why))
        }
        Err(error) => Err(Failed::new("machine_update_payload_rejected", error.to_string())),
    }
}

/// Writes `payload` to `staged` on the machine, executable, once its local
/// copy hashes to `sha256`.
fn stage(
    socket: &Path,
    payload: &Path,
    sha256: &str,
    staged: &str,
    nonce: &str,
) -> Result<(), Failed> {
    use std::os::unix::fs::{DirBuilderExt as _, PermissionsExt as _};
    let local = std::env::temp_dir().join(format!("cmux-machine-update-{nonce}"));
    let copy = local.join("cmux-tui");
    // A fresh private folder: never one somebody planted.
    let staged_locally = std::fs::DirBuilder::new()
        .mode(0o700)
        .create(&local)
        .and_then(|()| std::fs::copy(payload, &copy))
        .and_then(|_| std::fs::set_permissions(&copy, std::fs::Permissions::from_mode(0o755)));
    let checked = staged_locally.and_then(|()| apply::file_sha256(&copy));
    match checked {
        Ok(actual) if actual == sha256 => {}
        Ok(_) => {
            let _ = std::fs::remove_dir_all(&local);
            return Err(Failed::new(
                "machine_update_payload_rejected",
                "the build's copy does not match its pin",
            ));
        }
        Err(error) => {
            let _ = std::fs::remove_dir_all(&local);
            return Err(Failed::new(
                "machine_update_failed",
                format!("cannot stage the build here: {error}"),
            ));
        }
    }
    let written = super::sync_cli::copy_file(socket, &copy, staged);
    let _ = std::fs::remove_dir_all(&local);
    written.map_err(|e| {
        Failed::new("machine_update_failed", format!("cannot copy the build to the machine: {e:#}"))
    })
}

/// Waits for the apply step's recorded outcome; the new build on success.
fn wait_for_outcome(socket: &Path, result: &str, daemon_pid: u64) -> Result<String, Failed> {
    let own = cmux_tui_support::build_identity_store::identity();
    let deadline = Instant::now() + OUTCOME_TIMEOUT;
    let mut new_seen: Option<Instant> = None;
    while Instant::now() < deadline {
        std::thread::sleep(Duration::from_secs(1));
        if let Some(outcome) = read_outcome(socket, result) {
            return ended(&outcome, own);
        }
        let Some(now) = machine_gate::identify(socket) else { continue };
        if machine_gate::build_id(&now) == Some(own) && now["pid"].as_u64() != Some(daemon_pid) {
            let seen = *new_seen.get_or_insert_with(Instant::now);
            if seen.elapsed() > OUTCOME_GRACE {
                return Ok(own.to_owned());
            }
        }
    }
    Err(Failed::new(
        "machine_update_unresolved",
        "the machine did not report how the update ended; check it, then run the update again",
    ))
}

/// The update's end, from the apply step's final outcome: the new build, or
/// what kept it from the machine.
fn ended(outcome: &Value, own: &str) -> Result<String, Failed> {
    match outcome["state"].as_str() {
        Some("updated") => Ok(own.to_owned()),
        Some("pending") => Err(Failed::new(
            "machine_update_pending",
            "the new build is installed but the daemon did not stop, even after SIGKILL; the next update stops it",
        )),
        Some("busy") => Err(Failed::new(
            "machine_update_busy",
            format!("the machine stayed busy: {}", detail(outcome)),
        )),
        // The daemon runs someone's own build from another path, or the
        // machine's updater kept its build (off, this build rolled back
        // before, or a newer one applied for `--if-older`): left as it is,
        // and no failure (the app shows nothing for it).
        Some("foreign") => Err(Failed::new("machine_update_foreign_daemon", detail(outcome))),
        Some("rolled_back") => Err(Failed::new(
            "machine_update_rolled_back",
            format!(
                "the new daemon did not serve, so the machine runs its old build again: {}",
                detail(outcome)
            ),
        )),
        _ => Err(Failed::new("machine_update_failed", detail(outcome))),
    }
}

fn detail(outcome: &Value) -> String {
    outcome["detail"].as_str().unwrap_or("no detail").to_owned()
}

/// The apply step's outcome file, once it holds a final state.
fn read_outcome(socket: &Path, result: &str) -> Option<Value> {
    let data = super::sync_cli::machine_call(
        socket,
        "fs.read",
        json!({"path": result, "offset": 0, "max_bytes": 64 * 1024}),
    )
    .ok()?;
    let outcome: Value = serde_json::from_str(data["text"].as_str()?).ok()?;
    (outcome["state"].as_str()? != "running").then_some(outcome)
}

/// 16 random hex digits, naming this update's outcome file.
fn nonce() -> String {
    let mut bytes = [0u8; 8];
    getrandom::fill(&mut bytes).unwrap_or_else(|_| {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |elapsed| elapsed.as_nanos());
        bytes = (now as u64 ^ u64::from(std::process::id())).to_le_bytes();
    });
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

#[cfg(test)]
#[path = "machine_update/tests.rs"]
mod tests;
