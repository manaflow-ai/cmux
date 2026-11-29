#![cfg_attr(not(target_os = "macos"), allow(dead_code))]
use std::collections::HashMap;
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{Receiver, SyncSender};
use std::sync::{Arc, Mutex, PoisonError, Weak};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use crate::backoff::Backoff;

#[path = "capture.rs"]
mod capture;
#[path = "capture_lease.rs"]
mod capture_lease;
#[cfg(target_os = "macos")]
#[path = "capture_macos.rs"]
mod capture_platform;
#[cfg(test)]
#[path = "capture_tests.rs"]
mod capture_tests;
#[path = "computer_use_lifecycle.rs"]
mod computer_use_lifecycle;
#[path = "computer_use_preview_place.rs"]
mod computer_use_preview_place;

#[cfg(any(target_os = "linux", test))]
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
#[path = "linux_screen.rs"]
mod linux_screen;
#[cfg(test)]
#[path = "linux_screen_tests.rs"]
mod linux_screen_tests;
#[cfg(target_os = "macos")]
#[path = "macos.rs"]
mod platform;

/// Advertised by `identify` once `remote-host-status` and `remote-host-call` exist.
/// The supervisor protocol range this daemon speaks (the host picks one in it).
const PROTOCOL_MIN: u64 = 1;
const PROTOCOL_MAX: u64 = 1;
/// What this daemon offers the host beside the version (hq RFD 0224: features are gated on caps,
/// not on version numbers). The host ignores names it does not know.
const SUPERVISOR_CAPS: &[&str] = &["remote-host-status", "remote-host-call"];
/// The typed kind of a refusal for a host whose protocol range does not overlap ours.
const VERSION_INCOMPATIBLE: &str = "version.incompatible";

/// The fix when cmux Remote is the older side: no local CLI can serve it.
const UPDATE_REMOTE: &str = "update cmux Remote (it is older than this daemon speaks)";

/// The fix when this daemon is the older side: the exact command for its install channel.
fn update_this_daemon() -> String {
    let hint = crate::release::InstallChannel::current().update_hint();
    format!("this daemon is older than cmux Remote serves: {hint}")
}

/// Checks the host's answer to our hello (hq RFD 0224). A host with no protocol in common is the
/// typed `version.incompatible`, naming the side to update; so is a host that picked a version
/// outside our range. A host from before the `protocol` field speaks 1.
fn hello_answer(answer: &Value) -> Result<u64, String> {
    if answer.get("type").and_then(Value::as_str) != Some("hello") {
        let code = answer.pointer("/error/code").and_then(Value::as_str).unwrap_or("");
        let message = answer.pointer("/error/message").and_then(Value::as_str).unwrap_or("refused");
        if code == "protocol" || code == VERSION_INCOMPATIBLE {
            let side = match answer.pointer("/error/details/update").and_then(Value::as_str) {
                Some("peer") => update_this_daemon(),
                Some("self") => UPDATE_REMOTE.to_string(),
                _ => format!("{}; {UPDATE_REMOTE}", update_this_daemon()),
            };
            return Err(format!(
                "{VERSION_INCOMPATIBLE}: cmux Remote speaks no supervisor protocol in \
                 {PROTOCOL_MIN}..={PROTOCOL_MAX} ({message}); {side}"
            ));
        }
        return Err(format!("the host refused this daemon: {message}"));
    }
    let version = answer.get("protocol").and_then(Value::as_u64).unwrap_or(1);
    if !(PROTOCOL_MIN..=PROTOCOL_MAX).contains(&version) {
        let side =
            if version > PROTOCOL_MAX { update_this_daemon() } else { UPDATE_REMOTE.to_string() };
        return Err(format!(
            "{VERSION_INCOMPATIBLE}: cmux Remote chose supervisor protocol {version}, this daemon \
             speaks {PROTOCOL_MIN}..={PROTOCOL_MAX}; {side}"
        ));
    }
    Ok(version)
}

/// How long a starting host may take to report that it serves.
const READY_TIMEOUT: Duration = Duration::from_secs(15);
/// How long one request to the host may take (a permission prompt answers at once).
const CALL_TIMEOUT: Duration = Duration::from_secs(20);
/// A host that ran at least this long before it stopped restarts at the
/// first backoff delay again.
const HEALTHY_RUN: Duration = Duration::from_secs(30);
/// Status reason after the person quit cmux Remote.
const QUIT_REASON: &str = "cmux Remote was quit; it starts again with `cmux remote-host restart` or when a feature is turned on";
/// What the stop intent says stopped it (cmux-supervise-core `intent`, F17).
const QUIT_INTENT: &str = "person quit cmux Remote";

/// What the person turned on (`config.json`, kept for the next daemon start).
/// The app sends its switches at every launch; until then this file is the last word.
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub(crate) struct RemoteConfig {
    #[serde(default)]
    pub(crate) computer_use: bool,
    #[serde(default)]
    pub(crate) screen_sharing: bool,
    #[serde(default = "yes")]
    pub(crate) headless: bool,
}

fn yes() -> bool {
    true
}

impl Default for RemoteConfig {
    fn default() -> Self {
        Self { computer_use: false, screen_sharing: false, headless: true }
    }
}

impl RemoteConfig {
    fn wanted(&self) -> bool {
        self.computer_use || self.screen_sharing
    }
}

/// The adoption record (`host.json`, 0600), written by the daemon that started the host.
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
struct HostRecord {
    pid: u32,
    start_sec: u64,
    start_usec: u64,
    /// 64 lowercase hex digits.
    secret: String,
    /// The staged bundle's digest: another digest means another build.
    bundle_digest: String,
    socket: PathBuf,
}

impl HostRecord {
    /// This host's epoch for the stop intent: its process start time, so a later start is
    /// always newer than the one the person quit.
    fn epoch(&self) -> u64 {
        self.start_sec.saturating_mul(1_000_000).saturating_add(self.start_usec)
    }
}

/// Where one daemon's host lives.
#[derive(Clone, Debug)]
pub(crate) struct Paths {
    /// Sockets and the record: `rh-<digest>` beside the daemon socket (0700).
    pub(crate) runtime: PathBuf,
    /// Persistent: the staged bundle, `config.json`, the worker's device state.
    pub(crate) state: PathBuf,
    /// This app build's scope (the worker's Keychain items, one device per build).
    pub(crate) scope: String,
    /// The daemon's own socket: the host admits a supervisor only when it is the process serving it.
    pub(crate) daemon_socket: PathBuf,
}

impl Paths {
    fn record(&self) -> PathBuf {
        self.runtime.join("host.json")
    }
    fn supervisor_socket(&self) -> PathBuf {
        self.runtime.join("s.sock")
    }
    fn config(&self) -> PathBuf {
        self.state.join("config.json")
    }
    fn log(&self) -> PathBuf {
        self.runtime.join("host.log")
    }
    /// The person's Quit (F17): durable, so neither a restart after the host exits nor the
    /// next daemon start brings the host back. Only an explicit start clears it.
    fn stop_intent(&self) -> cmux_supervise_core::intent::Intent {
        cmux_supervise_core::intent::Intent::new(self.state.join("stop-intent.json"))
    }
}

/// The paths for the daemon on `daemon_socket` with durable state under `state_root`.
pub(crate) fn paths_for(daemon_socket: &Path, state_root: &Path) -> Paths {
    use sha2::{Digest, Sha256};
    let digest = |bytes: &[u8]| format!("{:x}", Sha256::digest(bytes));
    let socket_digest = digest(daemon_socket.as_os_str().as_encoded_bytes());
    let leaf = format!("rh-{}", &socket_digest[..12]);
    let mut runtime = daemon_socket.parent().unwrap_or_else(|| Path::new("/tmp")).join(&leaf);
    #[cfg(unix)]
    if !crate::socket_path::unix_socket_path_fits(&runtime.join("w-screen.sock")) {
        runtime = crate::platform::fallback_runtime_dir().join(leaf);
    }
    // The name from before NEXT's folder move: the build keeps its Keychain items, so its device.
    let scope_root = cmux_agent_pane_policy::build_identity::path_identity(state_root);
    let scope_digest = digest(scope_root.as_os_str().as_encoded_bytes());
    Paths {
        runtime,
        state: state_root.join("remote"),
        scope: format!("s{}", &scope_digest[..16]),
        daemon_socket: daemon_socket.to_path_buf(),
    }
}

/// The daemon's view of its host.
#[derive(Default)]
pub(crate) struct RemoteHostSupervisor {
    inner: Arc<Inner>,
}

#[derive(Default)]
struct Inner {
    /// The daemon owner is weak so the host reader never keeps a Mux alive.
    owner: Mutex<Weak<crate::mux::Mux>>,
    /// Last validated worker screen UUID, replayed to local app subscribers.
    screen_device_id: Mutex<Option<String>>,
    paths: Mutex<Option<Paths>>,
    config: Mutex<RemoteConfig>,
    state: Mutex<State>,
    /// Held while a host starts or is adopted, so two callers never start two.
    starting: Mutex<()>,
    capture: Mutex<capture_lease::Admission>,
    backoff: Mutex<Option<Backoff>>,
    /// Why there is no host, for status.
    unavailable: Mutex<Option<String>>,
    /// A newer embedded build waits for the running host to become idle.
    upgrade_pending: Mutex<bool>,
    /// Told whether a viewer is connected (the host's `busy`) on each status, and false when
    /// the host goes away: the agent share's auto-off timer (`agent_share.rs`).
    viewer_observer: std::sync::OnceLock<Box<dyn Fn(bool) + Send + Sync>>,
    /// The Computer Use worker's activity the host reported last
    /// (`workers["computer-use"].activity`), and where a change goes (the
    /// mux's `computer-use-activity` event, set by `configure_remote_host`).
    activity: Mutex<Value>,
    on_activity: Mutex<Option<ActivitySink>>,
    /// Set while the daemon's `preview/watch` connection to the worker is
    /// open (computer_use_lifecycle.rs).
    preview_watching: std::sync::atomic::AtomicBool,
    /// Where each session's preview card sits and whether it shows
    /// (computer_use_preview_place.rs).
    preview_places: Mutex<computer_use_preview_place::PreviewPlaces>,
    /// The verified app's own grants (memory only; the app reports them again on connect).
    app_permissions: Mutex<Option<super::AppPermissions>>,
}

/// Where the Computer Use worker's activity goes (any thread; must not block).
type ActivitySink = Arc<dyn Fn(Value) + Send + Sync>;

#[derive(Default)]
enum State {
    #[default]
    Idle,
    Running(Arc<Connection>),
}

/// One supervisor connection to a host.
struct Connection {
    pid: u32,
    record: HostRecord,
    adopted: bool,
    started: Instant,
    writer: Mutex<std::os::unix::net::UnixStream>,
    pending: Mutex<HashMap<u64, SyncSender<Value>>>,
    next_id: std::sync::atomic::AtomicU64,
    /// The latest `status` the host reported (its hello, then each event).
    status: Mutex<Value>,
    /// Set when the host's connection ended (it exited or drained).
    closed: (Mutex<bool>, std::sync::Condvar),
    /// The person quit cmux Remote (its `quit` event): no restart on its own.
    quit: std::sync::atomic::AtomicBool,
}

impl RemoteHostSupervisor {
    /// Lets this daemon run cmux Remote: reads the person's last choices and
    /// adopts or starts the host when one is wanted.
    pub(crate) fn configure(&self, paths: Paths, owner: Weak<crate::mux::Mux>) {
        *lock(&self.inner.owner) = owner;
        let config = read_config(&paths.config());
        *lock(&self.inner.capture) = capture_lease::Admission::load(&paths.state);
        *lock(&self.inner.paths) = Some(paths);
        *lock(&self.inner.config) = config.clone();
        if config.wanted() {
            let inner = Arc::clone(&self.inner);
            // Off the daemon's start path: staging and adoption touch the disk.
            let _ = std::thread::Builder::new().name("remote-host-start".into()).spawn(move || {
                if let Err(error) = Inner::ensure(&inner) {
                    eprintln!("cmux-tui: cmux Remote: {error}");
                }
            });
        }
    }

    /// Where the Computer Use worker's activity goes from now on.
    fn on_activity(&self, sink: ActivitySink) {
        *lock(&self.inner.on_activity) = Some(sink);
    }

    /// The person's choices changed (the app's settings): saved, sent to the
    /// host, and the host started or stopped to match.
    pub(crate) fn set_config(&self, update: &Value) -> Result<Value, String> {
        let _starting = lock(&self.inner.starting);
        capture::require_open(&self.inner)?;
        let previous = lock(&self.inner.config).clone();
        let mut config = previous.clone();
        if let Some(value) = update.get("computer_use").and_then(Value::as_bool) {
            config.computer_use = value;
        }
        if let Some(value) = update.get("screen_sharing").and_then(Value::as_bool) {
            config.screen_sharing = value;
        }
        if let Some(value) = update.get("headless").and_then(Value::as_bool) {
            config.headless = value;
        }
        if previous.computer_use && !config.computer_use {
            // Only the app turns it off (its Computer Use mode `off`, or a managed
            // setting): never silent, so a switch nobody meant to flip shows in the log.
            eprintln!(
                "cmux-tui: cmux Remote: Computer Use turned off by the app (Settings > Computer Use mode is off, or a managed setting)"
            );
        }
        *lock(&self.inner.config) = config.clone();
        if let Some(paths) = lock(&self.inner.paths).clone() {
            write_config(&paths.config(), &config);
        }
        if !config.wanted() {
            Inner::stop(&self.inner);
            return Ok(self.status());
        }
        // The person turning a feature on is an explicit start; the app sending the same
        // switches again (its launch) is not, so it never brings back a host the person quit.
        let turned_on = (config.computer_use && !previous.computer_use)
            || (config.screen_sharing && !previous.screen_sharing);
        if turned_on {
            Inner::explicit_start(&self.inner)?;
        } else if Inner::quit_standing(&self.inner, 0) {
            *lock(&self.inner.unavailable) = Some(QUIT_REASON.into());
            return Ok(self.status());
        }
        let connection = Inner::ensure_locked(&self.inner, None)?;
        connection.call(
            "config",
            json!({
                "computer_use": config.computer_use,
                "screen_sharing": config.screen_sharing,
                "headless": config.headless,
            }),
        )?;
        Ok(self.status())
    }

    /// The verified app's own Screen Recording and Accessibility, for `status()`'s
    /// `app.permissions`. Never saved, never starts or stops the host, never touches the switches.
    pub(crate) fn set_app_permissions(&self, permissions: super::AppPermissions) -> Value {
        *lock(&self.inner.app_permissions) = Some(permissions);
        self.status()
    }

    /// One request to the host, starting it first when it is wanted and none runs.
    pub(crate) fn call(&self, method: &str, params: Value) -> Result<Value, String> {
        // Held only for admission and start: the request itself never serializes other calls.
        // A capture that begins later is fenced by the host's own child admission.
        let connection = {
            let _starting = lock(&self.inner.starting);
            capture::require_open(&self.inner)?;
            // Nothing turned on (Computer Use off or Legacy, and signed out of Screen Sharing):
            // no host starts for a request, so an off switch never runs cmux Remote.
            if !lock(&self.inner.config).wanted() {
                return Err(OFF.into());
            }
            // `cmux remote-host restart` is the person's explicit start. Any other request
            // (an agent's, the app's hourly anchor) never starts a host the person quit.
            if method == "restart" {
                Inner::explicit_start(&self.inner)?;
            }
            Inner::ensure_locked(&self.inner, None)?
        };
        connection.call(method, params)
    }

    /// Calls `observer` with whether a viewer is connected, on each host status (set once).
    pub(crate) fn observe_viewer(&self, observer: Box<dyn Fn(bool) + Send + Sync>) {
        let _ = self.inner.viewer_observer.set(observer);
    }

    /// The host's state for `remote-host-status` (never starts one).
    pub(crate) fn status(&self) -> Value {
        let config = lock(&self.inner.config).clone();
        let mut status = json!({
            "config": {
                "computer_use": config.computer_use,
                "screen_sharing": config.screen_sharing,
                "headless": config.headless,
            },
            "upgrade": if *lock(&self.inner.upgrade_pending) { "pending" } else { "none" },
            // false in a cmux build without cmux Remote (Release and NIGHTLY embed none): the
            // cmux app shares the screen itself there, and `cmux remote-host` says so.
            "bundled": bundled(),
        });
        let Some(fields) = status.as_object_mut() else { return status };
        // The app's own grants: the ones that matter where no cmux Remote is bundled.
        if let Some(permissions) = *lock(&self.inner.app_permissions) {
            fields.insert("app".into(), json!({"permissions": permissions.status()}));
        }
        match &*lock(&self.inner.state) {
            State::Running(connection) => {
                fields.insert("state".into(), json!("running"));
                fields.insert("adopted".into(), json!(connection.adopted));
                fields.insert("host".into(), lock(&connection.status).clone());
            }
            State::Idle => {
                let reason = lock(&self.inner.unavailable).clone();
                let state = match (&reason, config.wanted()) {
                    (Some(_), true) => "unavailable",
                    (_, true) => "starting",
                    _ => "off",
                };
                fields.insert("state".into(), json!(state));
                if let Some(reason) = reason {
                    fields.insert("reason".into(), json!(reason));
                }
            }
        }
        status
    }

    /// Latest authenticated worker screen identity, if one is serving.
    pub(crate) fn screen_device_id(&self) -> Option<String> {
        lock(&self.inner.screen_device_id).clone()
    }
}

impl Inner {
    /// The running host's connection: adopted from the record, else started.
    fn ensure(this: &Arc<Self>) -> Result<Arc<Connection>, String> {
        let _starting = lock(&this.starting);
        capture::require_open(this)?;
        if !lock(&this.config).wanted() {
            return Err("cmux Remote is off".into());
        }
        Self::ensure_locked(this, None)
    }

    // Caller owns starting, including capture transactions and config changes.
    fn ensure_locked(
        this: &Arc<Self>,
        config: Option<&RemoteConfig>,
    ) -> Result<Arc<Connection>, String> {
        if let State::Running(connection) = &*lock(&this.state) {
            return Ok(Arc::clone(connection));
        }
        // A standing stop intent (F17) covers every start but an explicit one, which clears
        // it first: the restart after the host exits, the next daemon start, any request.
        if Self::quit_standing(this, 0) {
            *lock(&this.unavailable) = Some(QUIT_REASON.into());
            return Err(QUIT_REASON.into());
        }
        let paths = lock(&this.paths).clone().ok_or("this daemon has no cmux Remote")?;
        let result = Self::adopt_or_start(this, &paths, config);
        match result {
            Ok(connection) => Self::install_running(this, connection),
            Err(reason) => {
                *lock(&this.unavailable) = Some(reason.clone());
                Err(reason)
            }
        }
    }

    /// Whether a stop the person meant stands for the host of `epoch` (0: any host). An intent
    /// file that cannot be read counts as one (cmux-supervise-core fails closed).
    fn quit_standing(this: &Arc<Self>, epoch: u64) -> bool {
        lock(&this.paths).as_ref().is_some_and(|paths| paths.stop_intent().meant(epoch).is_some())
    }

    /// The person quit the host of `connection`: written down before it stops (its `quit`
    /// event comes before it ends its workers and exits), so whatever would start it again
    /// reads "meant", not "crashed".
    fn record_quit(this: &Arc<Self>, connection: &Connection) {
        let Some(paths) = lock(&this.paths).clone() else { return };
        let written = paths.stop_intent().record_with(
            QUIT_INTENT,
            connection.record.epoch(),
            &|path, bytes| write_private_checked(path, bytes),
        );
        if let Err(error) = written {
            // The connection's own flag still keeps this daemon from restarting it.
            eprintln!("cmux-tui: cmux Remote: cannot record the quit: {error}");
        }
    }

    /// An explicit start (the person's `restart`, a feature turned on): the quit no longer stands.
    fn explicit_start(this: &Arc<Self>) -> Result<(), String> {
        let Some(paths) = lock(&this.paths).clone() else { return Ok(()) };
        paths
            .stop_intent()
            .clear()
            .map_err(|error| format!("cannot clear cmux Remote's stop intent: {error}"))?;
        {
            let mut unavailable = lock(&this.unavailable);
            if unavailable.as_deref() == Some(QUIT_REASON) {
                *unavailable = None;
            }
        }
        // The host the person quit may still be ending its workers. It no longer counts as quit
        // (so its exit restarts it if this start gives up), and this start waits for it to exit
        // instead of answering from the host that is leaving.
        let leaving = match &*lock(&this.state) {
            State::Running(connection)
                if connection.quit.load(std::sync::atomic::Ordering::Relaxed) =>
            {
                Some(Arc::clone(connection))
            }
            _ => None,
        };
        if let Some(connection) = leaving {
            connection.quit.store(false, std::sync::atomic::Ordering::Relaxed);
            if !connection.wait_closed(READY_TIMEOUT) {
                return Err("cmux Remote is still quitting; it starts again once it exits".into());
            }
            Self::retire(this, &connection);
        }
        Ok(())
    }

    /// Install a connected host and publish the identity from its latest
    /// authenticated status. The state lock covers the closed check, status
    /// snapshot, and pointer install so a ready reader cannot race a stale
    /// connection replacement.
    fn install_running(
        this: &Arc<Self>,
        connection: Arc<Connection>,
    ) -> Result<Arc<Connection>, String> {
        let changed = {
            let mut state = lock(&this.state);
            if *lock(&connection.closed.0) {
                let reason = "cmux Remote closed before becoming current".to_string();
                *lock(&this.unavailable) = Some(reason.clone());
                return Err(reason);
            }
            let status = lock(&connection.status).clone();
            *state = State::Running(Arc::clone(&connection));
            Self::set_screen_device_id(this, screen_device_id_from_status(&status))
        };
        *lock(&this.unavailable) = None;
        if changed {
            Self::emit_screen_device_id(this);
        }
        Ok(connection)
    }

    fn adopt_or_start(
        this: &Arc<Self>,
        paths: &Paths,
        override_config: Option<&RemoteConfig>,
    ) -> Result<Arc<Connection>, String> {
        #[cfg(not(target_os = "macos"))]
        {
            let _ = (this, paths, override_config);
            Err("cmux Remote runs on macOS only".into())
        }
        #[cfg(target_os = "macos")]
        {
            let staged = platform::stage(&paths.state)?;
            if !matches!(*lock(&this.capture), capture_lease::Admission::Open)
                && let Some(record) = read_record(&paths.record())
                && capture_platform::record_exited(&record)
            {
                capture_platform::exited_group_absent(&record)?;
            }
            if let Some(record) = read_record(&paths.record()) {
                match Self::adopt(this, &record) {
                    // Capture operates on this recorded host, never an upgrade replacement.
                    Ok(connection)
                        if !matches!(*lock(&this.capture), capture_lease::Admission::Open) =>
                    {
                        return Ok(connection);
                    }
                    Ok(connection) if record.bundle_digest == staged.digest => {
                        return Ok(connection);
                    }
                    Ok(connection) if connection.busy() => {
                        // Another build serving a session: keep it until it reports idle, then replace it.
                        *lock(&this.upgrade_pending) = true;
                        return Ok(connection);
                    }
                    Ok(connection) => {
                        // Another build, idle: drain it now and start this build's copy in this call.
                        connection.notify("drain");
                        if !connection.wait_closed(Duration::from_secs(10)) {
                            return Err(
                                "the previous cmux Remote did not stop for the upgrade".into()
                            );
                        }
                        let _ = std::fs::remove_file(paths.record());
                    }
                    Err(_)
                        if !matches!(*lock(&this.capture), capture_lease::Admission::Open)
                            && (!capture_platform::record_exited(&record)
                                || capture_platform::exited_group_absent(&record).is_err()) =>
                    {
                        return Err("remote_host_identity_unverified".into());
                    }
                    // A live recorded host that did not answer is never replaced by a second one
                    // (both would hold the same sockets and device); the next call tries again.
                    Err(reason)
                        if platform::process_start(record.pid)
                            == Some((record.start_sec, record.start_usec)) =>
                    {
                        return Err(format!(
                            "cmux Remote pid {} is running but did not answer: {reason}",
                            record.pid
                        ));
                    }
                    Err(reason) => eprintln!(
                        "cmux-tui: cmux Remote: not adopting pid {}: {reason}",
                        record.pid
                    ),
                }
            }
            // No host runs from the staged copy now: a new build moves into
            // the one stable path here.
            platform::promote(&staged)?;
            let config = override_config.cloned().unwrap_or_else(|| lock(&this.config).clone());
            let secret = mint_secret()?;
            let pid = platform::spawn_host(
                &staged,
                paths,
                &json!({
                    "supervisor_secret": secret,
                    "daemon_build": env!("CARGO_PKG_VERSION"),
                    "computer_use": config.computer_use,
                    "screen_sharing": config.screen_sharing,
                    "headless": config.headless,
                    "daemon_socket": paths.daemon_socket.display().to_string(),
                }),
                READY_TIMEOUT,
            )?;
            let (start_sec, start_usec) =
                platform::process_start(pid).ok_or("the new host exited at once")?;
            let record = HostRecord {
                pid,
                start_sec,
                start_usec,
                secret,
                bundle_digest: staged.digest,
                socket: paths.supervisor_socket(),
            };
            write_record(&paths.record(), &record);
            let connection = Self::connect(this, record, false)?;
            Ok(connection)
        }
    }

    /// Adopts a recorded host: the same process (pid and start time) and the record's secret.
    fn adopt(this: &Arc<Self>, record: &HostRecord) -> Result<Arc<Connection>, String> {
        #[cfg(target_os = "macos")]
        if platform::process_start(record.pid) != Some((record.start_sec, record.start_usec)) {
            return Err("the recorded host is not running".into());
        }
        Self::connect(this, record.clone(), true)
    }

    /// Connects, says hello, and starts reading the host's answers and events.
    fn connect(
        this: &Arc<Self>,
        record: HostRecord,
        adopted: bool,
    ) -> Result<Arc<Connection>, String> {
        let stream = std::os::unix::net::UnixStream::connect(&record.socket)
            .map_err(|error| format!("cannot connect to {}: {error}", record.socket.display()))?;
        #[cfg(target_os = "macos")]
        if platform::peer_pid(&stream) != Some(record.pid) {
            return Err("the supervisor socket's peer is not the recorded host".into());
        }
        let mut writer = stream.try_clone().map_err(|error| format!("{error}"))?;
        let hello = json!({
            "type": "hello", "secret": record.secret,
            "min": PROTOCOL_MIN, "max": PROTOCOL_MAX, "caps": SUPERVISOR_CAPS,
        });
        writeln!(writer, "{hello}").map_err(|error| format!("hello: {error}"))?;
        let mut reader = BufReader::new(stream);
        let mut line = String::new();
        stream_timeout(reader.get_ref(), Some(READY_TIMEOUT));
        reader.read_line(&mut line).map_err(|error| format!("no hello from the host: {error}"))?;
        stream_timeout(reader.get_ref(), None);
        let answer: Value =
            serde_json::from_str(&line).map_err(|_| "the host's hello is not JSON".to_string())?;
        hello_answer(&answer)?;
        let weak = Arc::downgrade(this);
        let pid = record.pid;
        let connection = Arc::new(Connection {
            pid,
            record,
            adopted,
            started: Instant::now(),
            writer: Mutex::new(writer),
            pending: Mutex::new(HashMap::new()),
            next_id: std::sync::atomic::AtomicU64::new(1),
            status: Mutex::new(answer),
            closed: (Mutex::new(false), std::sync::Condvar::new()),
            quit: std::sync::atomic::AtomicBool::new(false),
        });
        let reading = Arc::clone(&connection);
        std::thread::Builder::new()
            .name("remote-host-read".into())
            .spawn(move || Self::read(&weak, &reading, reader))
            .map_err(|error| format!("cannot read the host: {error}"))?;
        eprintln!(
            "cmux-tui: cmux Remote pid {pid} {}",
            if adopted { "adopted" } else { "started" }
        );
        Ok(connection)
    }

    fn read(
        this: &Weak<Self>,
        connection: &Arc<Connection>,
        mut reader: BufReader<std::os::unix::net::UnixStream>,
    ) {
        let mut line = String::new();
        loop {
            line.clear();
            match reader.read_line(&mut line) {
                Ok(0) | Err(_) => break,
                Ok(_) => {}
            }
            let Ok(message) = serde_json::from_str::<Value>(&line) else { continue };
            if let Some(id) = message.get("id").and_then(Value::as_u64) {
                if let Some(waiting) = lock(&connection.pending).remove(&id) {
                    let _ = waiting.send(message);
                }
                continue;
            }
            if message.get("event").and_then(Value::as_str) == Some("quit") {
                connection.quit.store(true, std::sync::atomic::Ordering::Relaxed);
                if let Some(inner) = this.upgrade() {
                    Self::record_quit(&inner, connection);
                }
                continue;
            }
            if message.get("event").and_then(Value::as_str) == Some("status") {
                let status = message.get("status").cloned().unwrap_or(Value::Null);
                let idle = !status.get("busy").and_then(Value::as_bool).unwrap_or(false);
                if let Some(inner) = this.upgrade() {
                    Self::note_activity(&inner, &status);
                }
                *lock(&connection.status) = status.clone();
                Self::update_screen_device_id(this, connection, &status);
                if let Some(inner) = this.upgrade()
                    && let Some(observer) = inner.viewer_observer.get()
                {
                    // The timer only records the change; it never calls the host from here.
                    observer(!idle);
                }
                if idle
                    && this.upgrade().is_some_and(|inner| {
                        *lock(&inner.upgrade_pending) && capture::require_open(&inner).is_ok()
                    })
                {
                    // Never a call here: only this thread reads the answer.
                    connection.notify("drain");
                }
            }
        }
        lock(&connection.pending).clear();
        *lock(&connection.closed.0) = true;
        connection.closed.1.notify_all();
        let Some(inner) = this.upgrade() else { return };
        if let Some(observer) = inner.viewer_observer.get() {
            observer(false);
        }
        Self::host_gone(&inner, connection);
    }

    /// Sends the worker's activity on when it changed since the last status
    /// (a status event comes for any change of the host, most of them not
    /// Computer Use's).
    fn note_activity(this: &Arc<Self>, status: &Value) {
        let activity =
            status.pointer("/workers/computer-use/activity").cloned().unwrap_or_else(|| json!([]));
        {
            let mut last = lock(&this.activity);
            if *last == activity || (last.is_null() && activity == json!([])) {
                return;
            }
            *last = activity.clone();
        }
        let sink = lock(&this.on_activity).clone();
        if let Some(sink) = sink {
            sink(json!({"event": "computer-use-activity", "sessions": activity}));
        }
    }

    /// Read only the authenticated host status. The supervisor socket is
    /// secret-bearing and peer-checked, so this value is safe to project to
    /// the trusted local app; it never comes from a remote command.
    fn update_screen_device_id(
        this: &Weak<Self>,
        expected_connection: &Arc<Connection>,
        status: &Value,
    ) {
        let Some(inner) = this.upgrade() else { return };
        let next = screen_device_id_from_status(status);
        let changed = {
            // A reader from a drained connection must not overwrite a newer
            // host's UUID. The state lock also fences this against host_gone.
            let state = lock(&inner.state);
            // Only the installed connection may update the cache. A reader
            // that outlives a replacement is rejected.
            if !matches!(&*state, State::Running(running) if Arc::ptr_eq(running, expected_connection))
            {
                return;
            }
            Self::set_screen_device_id(&inner, next)
        };
        if changed {
            Self::emit_screen_device_id(&inner);
        }
    }

    fn set_screen_device_id(this: &Arc<Self>, next: Option<String>) -> bool {
        let mut current = lock(&this.screen_device_id);
        if *current == next {
            false
        } else {
            *current = next;
            true
        }
    }

    fn emit_screen_device_id(this: &Arc<Self>) {
        if let Some(mux) = lock(&this.owner).upgrade() {
            mux.emit(crate::MuxEvent::ScreenDeviceChanged(lock(&this.screen_device_id).clone()));
        }
    }

    /// Forgets the ended `connection` if it is still the installed one (its reader's `host_gone`,
    /// or an explicit start that waited for it to exit); whether this call did.
    fn retire(this: &Arc<Self>, connection: &Arc<Connection>) -> bool {
        // Fence the identity clear with the exact connection pointer. The
        // state and UUID transition are linearized together, so a replacement
        // host cannot be cleared by an old reader finishing late.
        {
            let mut state = lock(&this.state);
            if !matches!(&*state, State::Running(running) if Arc::ptr_eq(running, connection)) {
                return false;
            }
            *state = State::Idle;
            let mut current = lock(&this.screen_device_id);
            let changed = current.take().is_some();
            drop(current);
            if changed {
                // Keep the state lock through the notification so a new
                // connection cannot publish a UUID before this clear.
                if let Some(mux) = lock(&this.owner).upgrade() {
                    mux.emit(crate::MuxEvent::ScreenDeviceChanged(None));
                }
            }
        }
        // No host, no agent acting through it.
        Self::note_activity(this, &json!({}));
        if let Some(paths) = lock(&this.paths).clone()
            && read_record(&paths.record()).is_some_and(|record| record == connection.record)
            && capture::may_remove_record(this, &connection.record)
        {
            let _ = std::fs::remove_file(paths.record());
        }
        true
    }

    /// The host's connection ended (it exited, crashed or drained): forget it,
    /// and start a new one after the backoff delay while one is wanted. A host
    /// the person quit stays stopped until the next request or daemon start.
    fn host_gone(this: &Arc<Self>, connection: &Arc<Connection>) {
        if !Self::retire(this, connection) {
            return;
        }
        let upgraded = std::mem::take(&mut *lock(&this.upgrade_pending));
        if connection.quit.load(std::sync::atomic::Ordering::Relaxed)
            || Self::quit_standing(this, connection.record.epoch())
        {
            eprintln!(
                "cmux-tui: cmux Remote pid {} was quit; not starting it again",
                connection.pid
            );
            *lock(&this.unavailable) = Some(QUIT_REASON.into());
            return;
        }
        if !lock(&this.config).wanted() || capture::require_open(this).is_err() {
            return;
        }
        let ran = connection.started.elapsed();
        let delay = if upgraded {
            Duration::ZERO
        } else {
            let mut backoff = lock(&this.backoff);
            let backoff = backoff.get_or_insert_with(|| {
                Backoff::new(Duration::from_millis(200), Duration::from_secs(30))
            });
            if ran >= HEALTHY_RUN {
                backoff.reset();
            }
            backoff.next_delay()
        };
        eprintln!(
            "cmux-tui: cmux Remote pid {} stopped after {} ms; starting again in {} ms",
            connection.pid,
            ran.as_millis(),
            delay.as_millis()
        );
        let inner = Arc::downgrade(this);
        let _ = std::thread::Builder::new().name("remote-host-restart".into()).spawn(move || {
            // A bounded restart delay on this thread, not a synchronization.
            std::thread::sleep(delay);
            let Some(inner) = inner.upgrade() else { return };
            if lock(&inner.config).wanted()
                && let Err(error) = Self::ensure(&inner)
            {
                eprintln!("cmux-tui: cmux Remote restart failed: {error}");
            }
        });
    }

    /// Nothing wants the host: end its supervisor connection; the host exits
    /// after its grace with no daemon (it ends a running session first).
    fn stop(this: &Arc<Self>) {
        // `host_gone` normally clears the worker identity when the reader sees
        // EOF. A deliberate drain first takes the state to Idle, though, so
        // the reader's connection fence intentionally returns early. Clear the
        // cached identity at this transition instead of leaving a stale View
        // screen action behind until a later host starts.
        let state = {
            let mut state = lock(&this.state);
            let state = std::mem::take(&mut *state);
            let changed = lock(&this.screen_device_id).take().is_some();
            if changed && let Some(mux) = lock(&this.owner).upgrade() {
                mux.emit(crate::MuxEvent::ScreenDeviceChanged(None));
            }
            state
        };
        if let State::Running(connection) = state {
            connection.notify("drain");
        }
    }
}

/// Extract and validate the worker UUID from the supervisor's authenticated
/// status. Production host startup is macOS-only; keeping parsing platform
/// independent makes the authenticated cache contract testable on Linux.
fn screen_device_id_from_status(status: &Value) -> Option<String> {
    status
        .pointer("/screen/device_id")
        .or_else(|| status.pointer("/host/screen/device_id"))
        .and_then(Value::as_str)
        .and_then(validated_screen_device_id)
}

fn validated_screen_device_id(value: &str) -> Option<String> {
    uuid::Uuid::parse_str(value).ok().map(|value| value.hyphenated().to_string())
}

impl Connection {
    /// Whether the host reports a running Screen Sharing session.
    fn busy(&self) -> bool {
        lock(&self.status).get("busy").and_then(Value::as_bool).unwrap_or(false)
    }

    /// One request whose answer nobody waits for.
    fn notify(&self, method: &str) {
        let id = self.next_id.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let _ =
            writeln!(lock(&self.writer), "{}", json!({"id": id, "method": method, "params": {}}));
    }

    /// Waits until the host's connection ended, at most `limit`; whether it did.
    fn wait_closed(&self, limit: Duration) -> bool {
        let guard = lock(&self.closed.0);
        let (guard, _) = self
            .closed
            .1
            .wait_timeout_while(guard, limit, |closed| !*closed)
            .unwrap_or_else(PoisonError::into_inner);
        *guard
    }

    fn call(&self, method: &str, params: Value) -> Result<Value, String> {
        self.call_with_timeout(method, params, CALL_TIMEOUT)
    }

    fn call_with_timeout(
        &self,
        method: &str,
        params: Value,
        timeout: Duration,
    ) -> Result<Value, String> {
        let id = self.next_id.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let (sender, receiver): (SyncSender<Value>, Receiver<Value>) =
            std::sync::mpsc::sync_channel(1);
        lock(&self.pending).insert(id, sender);
        let request = json!({"id": id, "method": method, "params": params});
        if writeln!(lock(&self.writer), "{request}").is_err() {
            lock(&self.pending).remove(&id);
            return Err("cmux Remote stopped".into());
        }
        let answer = receiver.recv_timeout(timeout).map_err(|_| {
            lock(&self.pending).remove(&id);
            format!("cmux Remote did not answer {method}")
        })?;
        if answer.get("ok").and_then(Value::as_bool) == Some(true) {
            return Ok(answer.get("result").cloned().unwrap_or(Value::Null));
        }
        let code = answer.pointer("/error/code").and_then(Value::as_str).unwrap_or("failed");
        let message = answer
            .pointer("/error/message")
            .and_then(Value::as_str)
            .unwrap_or("cmux Remote refused");
        Err(format!("{code}: {message}"))
    }
}

fn stream_timeout(stream: &std::os::unix::net::UnixStream, timeout: Option<Duration>) {
    let _ = stream.set_read_timeout(timeout);
}

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

fn mint_secret() -> Result<String, String> {
    let mut bytes = [0_u8; 32];
    getrandom::fill(&mut bytes).map_err(|error| format!("cannot mint a secret: {error}"))?;
    Ok(bytes.iter().map(|byte| format!("{byte:02x}")).collect())
}

/// The saved switches. No file is the defaults (nothing on until the app sends its
/// switches); a file that cannot be read or parsed is said in the log, never
/// turned into everything off with nothing shown.
fn read_config(path: &Path) -> RemoteConfig {
    match std::fs::read(path) {
        Ok(bytes) => serde_json::from_slice(&bytes).unwrap_or_else(|error| {
            eprintln!(
                "cmux-tui: cmux Remote: {} is not valid ({error}); nothing on until the app sends its switches",
                path.display()
            );
            RemoteConfig::default()
        }),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => RemoteConfig::default(),
        Err(error) => {
            eprintln!(
                "cmux-tui: cmux Remote: cannot read {} ({error}); nothing on until the app sends its switches",
                path.display()
            );
            RemoteConfig::default()
        }
    }
}

fn write_config(path: &Path, config: &RemoteConfig) {
    if let Ok(bytes) = serde_json::to_vec_pretty(config) {
        write_private(path, &bytes);
    }
}

fn read_record(path: &Path) -> Option<HostRecord> {
    std::fs::read(path).ok().and_then(|bytes| serde_json::from_slice(&bytes).ok())
}

fn write_record(path: &Path, record: &HostRecord) {
    if let Ok(bytes) = serde_json::to_vec(record) {
        write_private(path, &bytes);
    }
}

/// Writes `bytes` to `path` atomically, mode 0600, in a 0700 directory.
fn write_private(path: &Path, bytes: &[u8]) {
    let _ = write_private_checked(path, bytes);
}

/// [`write_private`], saying whether the file is in place.
fn write_private_checked(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
    let dir = path.parent().ok_or_else(|| std::io::Error::other("no folder"))?;
    std::fs::create_dir_all(dir)?;
    let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
    let temporary = path.with_extension("tmp");
    let _ = std::fs::remove_file(&temporary);
    std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&temporary)
        .and_then(|mut file| file.write_all(bytes))?;
    std::fs::rename(&temporary, path)
}

/// Why a request found nothing turned on (Computer Use off, and signed out of Screen Sharing).
/// Callers read "is off" in it as the off state.
const OFF: &str = "Computer Use is off. Turn it on in Settings > Computer Use.";

/// Whether this cmux build embeds cmux Remote (`CMUX_REMOTE_APP`, or the app
/// bundle that holds this daemon). Never starts or stages it.
fn bundled() -> bool {
    #[cfg(target_os = "macos")]
    {
        platform::embedded().is_ok()
    }
    #[cfg(not(target_os = "macos"))]
    {
        false
    }
}

/// A live process's start time (macOS), for the app grant.
#[cfg(target_os = "macos")]
pub(crate) fn process_stamp(pid: u32) -> Option<(u64, u64)> {
    platform::process_start(pid)
}

impl crate::mux::Mux {
    /// Lets this daemon run cmux Remote (macOS): the host for the daemon on
    /// `daemon_socket`, with durable state beside the daemon's own.
    pub fn configure_remote_host(self: &Arc<Self>, daemon_socket: &Path) {
        // Linux runs Computer Use in the daemon's own worker, not cmux Remote. So does a Mac
        // whose cmux build embeds no cmux Remote (Release and NIGHTLY): its worker runs in the
        // Screen Sharing helper (computer_use_host/macos.rs). cmux Remote stays configured for
        // its status and app permissions either way.
        #[cfg(target_os = "linux")]
        self.configure_computer_use(daemon_socket);
        #[cfg(target_os = "macos")]
        if !bundled() {
            self.configure_computer_use(daemon_socket);
        }
        let Some(state_root) = crate::platform::workspace_state_dir()
            .and_then(|sessions| sessions.parent().map(Path::to_path_buf))
        else {
            return;
        };
        let mux = Arc::downgrade(self);
        self.control_clients.remote_host.on_activity(Arc::new(move |payload| {
            if let Some(mux) = mux.upgrade() {
                // An agent acts: its live preview reaches the app from the worker.
                let acting = payload
                    .get("sessions")
                    .and_then(Value::as_array)
                    .is_some_and(|s| !s.is_empty());
                mux.emit(crate::MuxEvent::ComputerUseActivity(Arc::new(payload)));
                if acting {
                    mux.ensure_computer_use_preview();
                }
            }
        }));
        self.control_clients
            .remote_host
            .configure(paths_for(daemon_socket, &state_root), Arc::downgrade(self));
        // No cmux Remote on Linux: the machine's screen is its cmux-rd host's device.
        #[cfg(target_os = "linux")]
        linux_screen::watch(&self.control_clients.remote_host.inner);
        // An agent's share turns itself off with no viewer: the host's status says who views,
        // and the host's own session may turn sharing off (the hub allows it that much).
        let agents = Arc::clone(&self.control_clients.remote_agents);
        self.control_clients
            .remote_host
            .observe_viewer(Box::new(move |viewer| agents.viewer(viewer)));
        let mux = Arc::downgrade(self);
        self.control_clients.remote_agents.set_turn_off(Box::new(move || {
            let mux = mux.upgrade().ok_or("the daemon is stopping")?;
            mux.control_clients.remote_host.call("screen.share", json!({"on": false})).map(|_| ())
        }));
    }
}

#[cfg(test)]
#[path = "unix_tests.rs"]
mod tests;
