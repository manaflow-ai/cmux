//! The share host (cmuxterm-hq docs/design/remote-screen-share-zero-touch.md, Z1, Z2, Z5), "Share
//! This Mac" with the app closed: on a joined Mac `cmux share-host serve` ([`serve`]), which
//! launchd keeps alive with the app closed, is this Mac's one device hub device and serves screen
//! shares with no app running. Moved out of acpmux's `share_host/` (its daemon ran it); its
//! state stays in the same node home (the build's former acpmux home), passed in by the caller.
//!
//! - Identity: a software P-256 device in `<acpmux home>/share-host/` (0700, its files 0600),
//!   beside the machine credential it signs in with (`POST /v1/auth/machine`), registered as
//!   platform `macos` with `shareByJoin` from the join.
//! - The link ([`link`]): the User DO socket, held as `cmux-rd linux-host` holds it; each host
//!   ticket is routed once ([`route`]): the daemon serves a Mac viewer through a session process,
//!   the app serves an iPhone viewer, and every push reaches the app's device channel with
//!   `servedBy` on host tickets.
//! - A session process per share ([`session`], `acpmux share-host session`): its own session
//!   (`setsid`), so it outlives a daemon handoff; its record under `sessions/` lets the next
//!   daemon adopt it.
//! - The app's device channel ([`channel`], `device.sock`): the JSON lines cmux Remote's worker
//!   speaks, so the app signs and opens with this same device.
//!
//! A machine that is not joined, or whose join record was copied from another box, runs no hub
//! device and no share process; the device channel still answers its status, consent and person
//! calls. The daemon reads the join again when its credential file changes
//! (a kqueue watch on the home's entries, with no timer: an idle daemon read it every minute), or
//! every [`JOIN_CHECK_EVERY`] where it cannot watch, and at once when `share-host status` finds a join the last check did not
//! ([`state::status_now`], [`recheck`]): a machine joined while the daemon runs (`acpmux machine
//! join` with no daemon restart) starts its share host then, with no restart (Leo: "if you have
//! indeed connected a machine, you should be able to just screen share onto it freely").
//!
//! On a joined Linux machine the host is cmux-rd's (`cmux-rd linux-host`), which the daemon sets
//! up ([`linux`]); `share-host status` says how that went.

pub(crate) mod cli;
mod consent;
mod consent_grant;
#[cfg(target_os = "macos")]
mod dir_watch;
mod fsutil;
mod home;
mod host_fingerprint;
#[cfg(unix)]
mod machine_consent;
mod machine_record;
#[cfg(unix)]
mod person;
pub mod share_approval;
mod user_settings;

pub use cli::{OffHere, ScreenLink, ShareHostCmd};
pub use consent::signed_in_machines_granted_here;
pub use share_approval::{
    Asker, AskerKeys, Refused, SameAccountGrant, ShareApproval, Target, VERSION, admit,
    target_entry,
};

#[cfg(unix)]
pub(crate) mod approval;
#[cfg(unix)]
mod channel;
#[cfg(unix)]
mod helper;
#[cfg(unix)]
mod hub_read;
#[cfg(unix)]
pub mod join;
#[cfg(unix)]
mod link;
#[cfg(unix)]
pub(crate) mod linux;
#[cfg(unix)]
mod records;
#[cfg(unix)]
mod route;
#[cfg(unix)]
mod session;
#[cfg(unix)]
mod state;
#[cfg(unix)]
mod verbs;

/// The pids the session records of `home` name, read only: a daemon that came through a restart's
/// exec in place reaps those that are its children (`daemon/handoff.rs`).
#[cfg(unix)]
pub fn session_pids(home: &Path) -> Vec<u32> {
    records::pids(&records::dir(home))
}

/// `cmux share-host serve`: runs the share host for the node home `home` until SIGTERM or
/// Ctrl-C (what acpmux's daemon started with itself: [`start`] on macOS, `linux::start` on
/// Linux). On a machine that is not joined it waits for a join and starts then. Run it under
/// launchd (macOS) or a user systemd unit (Linux) so it serves with the app closed. The app's
/// device channel ([`channel`]) answers from the start, joined or not.
///
/// `person_key_fd`: an unsigned build (DEV, tests) reads the person key from this descriptor
/// once, at start ([`person`]); a signed build closes it unread and takes the key only from the
/// signed app.
#[cfg(unix)]
pub async fn serve(home: PathBuf, person_key_fd: Option<i32>) -> anyhow::Result<()> {
    home::enter(&home);
    if let Some(fd) = person_key_fd
        && let Err(why) = person::enroll_from_fd(fd)
    {
        eprintln!("cmux share-host: the person key was not taken: {why}");
    }
    let scope = cmux_scope::Scope::new("share-host");
    scope.spawn_until_cancelled(
        "share-host-device-channel",
        channel::serve(dir(&home).join(SOCKET)),
    );
    #[cfg(target_os = "macos")]
    start(&scope);
    #[cfg(target_os = "linux")]
    linux::start(&scope);
    let mut term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
    tokio::select! {
        _ = term.recv() => {}
        _ = tokio::signal::ctrl_c() => {}
    }
    let report = scope.close(std::time::Duration::from_secs(5)).await;
    drop(report);
    Ok(())
}

/// The `share-host` CLI ([`ShareHostCmd`]) for the node home `home`.
pub async fn run(cmd: ShareHostCmd, json_out: bool, home: &Path) -> anyhow::Result<()> {
    home::enter(home);
    cli::run(cmd, json_out).await
}

/// `cmux remote-host share off` on a joined machine, for the node home `home` ([`OffHere`]).
/// Blocking.
pub fn share_off_here(home: &Path) -> OffHere {
    home::enter(home);
    cli::share_off_here()
}

/// What `share-host status` prints, read from the running `share-host serve` (its device
/// channel) or, with none running, why it does not run. Blocking.
pub fn status(home: &Path) -> serde_json::Value {
    home::enter(home);
    cli::status_blocking()
}

use std::path::{Path, PathBuf};

/// The folder under the acpmux home that holds the device, the session records and the app's
/// device channel.
#[cfg(unix)]
pub(crate) const DIR: &str = "share-host";
/// The app's device channel in [`DIR`].
#[cfg(unix)]
pub(crate) const SOCKET: &str = "device.sock";
/// The prefix of this host's log lines.
#[cfg(unix)]
pub(crate) const LOG: &str = "share-host";

#[cfg(unix)]
pub(crate) fn dir(home: &Path) -> PathBuf {
    home.join(DIR)
}

/// The device hub of the cmux-platform deployment a machine credential was joined at
/// (`MachineCredential::hub_origin` is the platform's origin, not the device hub's): each
/// deployment's own, from the table cmux-rd reads too (`cmux_hub_host::deployment`), so the
/// daemon and the host it sets up pick the same hub for a credential. None for an origin no
/// deployment has.
#[cfg(unix)]
pub(crate) fn device_hub_origin(platform_origin: &str) -> Option<String> {
    cmux_hub_host::deployment::device_hub_of(platform_origin).map(str::to_owned)
}

/// How often a share host that is not running reads the join again.
#[cfg(unix)]
pub(crate) const JOIN_CHECK_EVERY: std::time::Duration = std::time::Duration::from_secs(60);

/// The states of a share host that does not run because of the join: a new join may start it.
#[cfg(unix)]
pub(crate) const JOIN_STATES: [&str; 4] = ["not_joined", "cloned", "revoked", "no_device_hub"];

/// Wakes the daemon's join check now, rather than at its next tick.
#[cfg(unix)]
static RECHECK: tokio::sync::Notify = tokio::sync::Notify::const_new();

/// Asks the join check to run now (one stored wake; repeated asks before it runs are one).
#[cfg(unix)]
pub(crate) fn recheck() {
    RECHECK.notify_one();
}

/// Waits for the next join check of a daemon whose join is `watched` ([`watch_join`]).
#[cfg(unix)]
pub(crate) async fn next_join_check(watched: bool) {
    join_check_on(&RECHECK, watched).await;
}

/// [`next_join_check`] on `recheck`: a test waits on its own, since the daemon's is one per
/// process and any test whose `share-host status` finds a join stores a wake in it.
#[cfg(unix)]
async fn join_check_on(recheck: &tokio::sync::Notify, watched: bool) {
    if watched {
        recheck.notified().await;
    } else {
        tokio::select! {
            () = tokio::time::sleep(JOIN_CHECK_EVERY) => {}
            () = recheck.notified() => {}
        }
    }
}

/// A watch on the join's files in `home`; `on_change` runs when the join may have changed.
#[cfg(target_os = "macos")]
pub(crate) fn watch_join(
    home: &Path,
    on_change: impl FnMut() + Send + 'static,
) -> Option<dir_watch::DirWatch> {
    let file = home.join(machine_record::CREDENTIAL_FILE);
    let mut last = join_stamp(&file);
    let mut on_change = on_change;
    // The home's entries: the credential is written by rename (`write_atomic`) and removed by a
    // leave. Other entries' changes wake the watch's thread, not the check.
    dir_watch::DirWatch::start(&[home.to_path_buf()], move || {
        let now = join_stamp(&file);
        if now != last {
            last = now;
            on_change();
        }
        false
    })
}

/// What the join check reads changed when this did: the credential file's identity, size and time.
#[cfg(target_os = "macos")]
fn join_stamp(file: &Path) -> Option<(u64, u64, u64, i64, i64)> {
    use std::os::unix::fs::MetadataExt;
    let m = std::fs::symlink_metadata(file).ok()?;
    Some((m.dev(), m.ino(), m.size(), m.mtime(), m.mtime_nsec()))
}

/// Waits for the next join check: `every`, or sooner on a [`recheck`].
#[cfg(unix)]
pub(crate) async fn next_check(every: std::time::Duration) {
    tokio::select! {
        () = tokio::time::sleep(every) => {}
        () = RECHECK.notified() => {}
    }
}

/// Whether a status that says the share host does not run because of the join (`state`, one of
/// [`JOIN_STATES`], not `running`) is out of date: the machine is joined now (`joined_now`, asked
/// only then).
#[cfg(unix)]
pub(crate) fn joined_since(state: &str, running: bool, joined_now: impl FnOnce() -> bool) -> bool {
    !running && JOIN_STATES.contains(&state) && joined_now()
}

/// This machine's join as the share host reads it.
#[cfg(unix)]
pub(crate) enum Join {
    /// Joined here: its credential.
    Joined(Box<machine_record::MachineCredential>),
    /// No join record.
    NotJoined,
    /// The record was copied here from another box: its credential is never used here.
    Cloned,
    /// The hub revoked this machine.
    Revoked,
}

#[cfg(unix)]
pub(crate) fn join() -> Join {
    match machine_record::load() {
        Ok(Some(record)) if record.revoked => Join::Revoked,
        Ok(Some(_)) => match machine_record::machine_credential() {
            Ok(Some(credential)) => Join::Joined(Box::new(credential)),
            Ok(None) | Err(_) => Join::Cloned,
        },
        Ok(None) | Err(_) => Join::NotJoined,
    }
}

/// This machine's credential and the device hub of its deployment, when it is joined here (not
/// copied from another box, not revoked).
#[cfg(unix)]
pub(crate) fn joined() -> Result<(Box<machine_record::MachineCredential>, String), NotRunning> {
    let credential = match join() {
        Join::Joined(credential) => credential,
        Join::NotJoined => return Err(NotRunning::new("not_joined", "this machine is not joined")),
        Join::Cloned => {
            return Err(NotRunning::new(
                "cloned",
                "this machine's join record was copied from another box; join it again here",
            ));
        }
        Join::Revoked => return Err(NotRunning::new("revoked", "the hub revoked this machine")),
    };
    let Some(origin) = device_hub_origin(&credential.hub_origin) else {
        return Err(NotRunning::new(
            "no_device_hub",
            &format!("no device hub serves {}", cmux_hub_host::printable(&credential.hub_origin)),
        ));
    };
    Ok((credential, origin))
}

/// The hub client a share-host process signs in with: this Mac's device and the machine
/// credential, at the device hub of the credential's deployment. The device is made (and saved)
/// when `create` and there is none yet.
#[cfg(unix)]
pub(crate) fn machine_hub(
    home: &Path,
    create: bool,
) -> Result<cmux_hub_host::hub::Hub, NotRunning> {
    use cmux_hub_host::hub::{Hub, Renewal};
    use cmux_hub_host::identity::{self, Device};
    let (credential, origin) = joined()?;
    let folder = dir(home);
    let failed = |e: Box<dyn std::error::Error + Send + Sync>| {
        NotRunning::new("identity_unreadable", &format!("{}: {e}", folder.display()))
    };
    identity::private_dir(&folder).map_err(failed)?;
    let device = match Device::load(&folder).map_err(failed)? {
        Some(device) => device,
        None if create => {
            let device = Device::generate(&computer_name()).map_err(failed)?;
            device.save(&folder).map_err(failed)?;
            device
        }
        None => {
            return Err(NotRunning::new(
                "not_registered",
                "the daemon has not made this Mac's device yet",
            ));
        }
    };
    let renewal = Renewal::Machine { credential: credential.credential };
    Hub::with_renewal(&origin, device, None, renewal).map_err(failed)
}

/// Why the share host does not run: a code and one line for a person.
#[cfg(unix)]
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct NotRunning {
    pub code: &'static str,
    pub detail: String,
}

#[cfg(unix)]
impl NotRunning {
    pub(crate) fn new(code: &'static str, detail: &str) -> Self {
        Self { code, detail: detail.to_owned() }
    }
}

#[cfg(unix)]
impl std::fmt::Display for NotRunning {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}: {}", self.code, self.detail)
    }
}

#[cfg(unix)]
impl std::error::Error for NotRunning {}

/// This Mac's name for a new device: its ComputerName (what Sharing settings shows), else the
/// host name.
#[cfg(unix)]
fn computer_name() -> String {
    #[cfg(target_os = "macos")]
    {
        let name = cmux_process::Command::new("/usr/sbin/scutil")
            .args(["--get", "ComputerName"])
            .stdin(cmux_process::Stdio::null())
            .output()
            .ok()
            .filter(|out| out.status.success())
            .map(|out| String::from_utf8_lossy(&out.stdout).trim().to_owned())
            .filter(|name| !name.is_empty());
        if let Some(name) = name {
            return name;
        }
    }
    let mut buffer = [0_u8; 256];
    // SAFETY: gethostname writes at most `buffer.len()` bytes into the live buffer.
    let ok = unsafe { libc::gethostname(buffer.as_mut_ptr().cast(), buffer.len()) } == 0;
    let end = buffer.iter().position(|b| *b == 0).unwrap_or(buffer.len());
    let name = buffer.get(..end).map(String::from_utf8_lossy).unwrap_or_default();
    if ok && !name.trim().is_empty() { name.trim().to_owned() } else { "Mac".to_owned() }
}

/// Starts the share host with the daemon, as tasks of `scope` (the hub's), so it ends with the
/// daemon: the app's device channel and the hub link on its own thread (the hub client is
/// blocking). Session processes are left running when the daemon stops: the next daemon adopts
/// them, and with no daemon the hub ends them after its offline grace. On a machine not joined
/// yet, a task reads the join every [`JOIN_CHECK_EVERY`] (or on a [`recheck`]) and starts the
/// host once it is joined; it ends with the daemon.
#[cfg(unix)]
#[cfg_attr(
    not(target_os = "macos"),
    allow(
        dead_code,
        reason = "the daemon starts it on macOS; elsewhere it is compiled and tested"
    )
)]
pub(crate) fn start(scope: &cmux_scope::Scope) {
    let home = home::get();
    let why = match machine_hub(&home, true) {
        Ok(hub) => return serve_host(scope, home, hub),
        Err(why) => why,
    };
    tracing::info!("{LOG}: not running: {why}");
    state::not_running(why.clone());
    // Its own scope inside the hub's, held by the waiting task until the daemon stops: the host
    // it starts is joined and cancelled with the daemon as one started here would be.
    let host = scope.child("share-host");
    // A join comes by its file (or a `share-host status` that finds it, [`recheck`]): checked then,
    // not every minute. Without a watch (it could not start, or off macOS) the check keeps its tick.
    #[cfg(target_os = "macos")]
    let watch = watch_join(&home, recheck);
    #[cfg(not(target_os = "macos"))]
    let watch: Option<()> = None;
    let watched = watch.is_some();
    scope.spawn_until_cancelled("share-host-join-wait", async move {
        let _watch = watch;
        let mut said = why;
        let hub = loop {
            next_join_check(watched).await;
            match machine_hub(&home, true) {
                Ok(hub) => break hub,
                Err(why) if why != said => {
                    tracing::info!("{LOG}: not running: {why}");
                    state::not_running(why.clone());
                    said = why;
                }
                Err(_) => {}
            }
        };
        tracing::info!("{LOG}: this machine is joined now; the share host starts");
        serve_host(&host, home, hub);
        host.cancelled().await;
    });
}

/// [`start`]'s host for `hub`, as tasks of `scope`.
#[cfg(unix)]
fn serve_host(scope: &cmux_scope::Scope, home: PathBuf, hub: cmux_hub_host::hub::Hub) {
    let shared = state::Shared::install(home, hub);
    let token = scope.token();
    scope.spawn_named("share-host-link", async move {
        let (done, ended) = tokio::sync::oneshot::channel::<()>();
        let spawned = std::thread::Builder::new().name("share-host-link".into()).spawn(move || {
            link::run(&shared, &token);
            let _ = done.send(());
        });
        match spawned {
            Ok(_) => {
                let _ = ended.await;
            }
            Err(e) => tracing::warn!("{LOG}: the hub link did not start: {e}"),
        }
    });
}

/// What the device hub says of machine `host`'s screen (`peers`' `deviceHub` on a row only the
/// mesh hub reaches): read from the running share host's device list; None when no share host
/// runs here or it has not read the list yet.
pub fn device_hub_of(host: &str) -> Option<serde_json::Value> {
    #[cfg(unix)]
    {
        state::device_hub_of(host)
    }
    #[cfg(not(unix))]
    {
        let _ = host;
        None
    }
}

/// The status of the share host running in this process (`share-host serve`'s, for the node
/// home `home`), or why it does not run. Another process reads it with [`status`].
pub fn status_now(home: &Path) -> serde_json::Value {
    home::enter(home);
    #[cfg(unix)]
    {
        state::status_now()
    }
    #[cfg(not(unix))]
    {
        serde_json::json!({"schema": "acpmux.share-host.status/1", "running": false,
            "state": "unsupported", "detail": "the share host runs on macOS and Linux"})
    }
}
