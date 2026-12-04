//! Chief brain supervisor (Multi-Chief S6, bead cx-ebm.60.6; hq
//! .cmux-scratch/hq6d-multi-chief/DESIGN.md §10): each non-default Chief gets a
//! brain host (`optchat-chief host`) run by the daemon owning its conversations.
//!
//! Enabled by `CMUX_TUI_CHIEF_BRAINS` JSON: `executable`, `home` (Chief home
//! root), `app` (bundle `bin`, person's name, Chief title, MCP command, bundled
//! CLI, acpmux). `take_from_env` removes it so terminals don't inherit it.
//!
//! Each brain runs in `<home>/c/<last 8 of id>` as participant `<id>` with an
//! in-process token (`agent-token`, 0600). Short because optchat/tools.sock
//! must fit 103 bytes; `<home>/chiefs/<id>` was 120+ (2026-10-14, cmux-lawrence-2).
//!
//! One acpmux per Chief home (hq-6d 2026-10-14): `<home>/acpmux`, with
//! `OPTCHAT_ACPMUX_SHARED=1` (brain starts it if absent, never stops it); a
//! Chief reaches only its own sessions (optchat-chief agents.rs); delete ends
//! only its own (`end-sessions`). Start removes old `<home>/c/<id>/a` homes
//! (never in `~/.cmux/chief/default`). The default Chief (`agent_mux`) stays
//! the app's Home.
//!
//! - Start: `chief.profile.create`, or a committed message by a person/Chief
//!   in its conversation, not its own (`OPTCHAT_GROUP_WAKE=every` default).
//! - Restart: failure backoff 1 s doubling to 60 s; exit 0 waits for a message.
//!   A rendered-field record change restarts between turns.
//! - Stop (SIGTERM to group): delete, 30 min idle, shutdown. After delete and
//!   `end-sessions`, `<home>/c/<id tail>` is removed if its `chief-id` matches
//!   and no brain holds its lock.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock, PoisonError, Weak, mpsc};
use std::time::{Duration, Instant};

use cmux_agent_pane_policy::build_identity::{BuildIdentity, NIGHTLY_BUNDLE_ID};
use serde::Deserialize;

use crate::chief_registry::{ChiefRecord, ChiefStore, DEFAULT_CHIEF};
use crate::conversation_store::ConversationEvent;
use crate::mux::Mux;

/// The launch variable (see the module doc).
pub const ENV: &str = "CMUX_TUI_CHIEF_BRAINS";
/// No message and no turn this long: the brain stops.
const IDLE: Duration = Duration::from_secs(30 * 60);
const BACKOFF_MIN: Duration = Duration::from_secs(1);
const BACKOFF_MAX: Duration = Duration::from_secs(60);
/// A run this long before failing resets the backoff.
const HEALTHY_RUN: Duration = Duration::from_secs(60);
/// How long daemon shutdown waits for the brains to end after SIGTERM.
const SHUTDOWN_GRACE: Duration = Duration::from_secs(5);
/// Larger `host.log` at launch moves to `host.log.1`, capping logs at twice this.
const HOST_LOG_ROTATE_BYTES: u64 = 8 << 20;

/// `CMUX_TUI_CHIEF_BRAINS`.
#[derive(Debug, Clone, Deserialize)]
pub struct BrainsConfig {
    pub executable: PathBuf,
    pub home: PathBuf,
    #[serde(default)]
    pub app: AppValues,
}

/// The values only the app knows; each is optional.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct AppValues {
    /// The bundle's `bin` (first on `PATH`).
    pub bin_dir: Option<PathBuf>,
    /// The person's login-shell `PATH`, after `bin_dir`, before fixed dirs, so
    /// harnesses (Homebrew, nvm) are found.
    pub path: Option<String>,
    /// The person's name (`MUX_USER_NAME`).
    pub user_name: Option<String>,
    /// Localized title (`MUX_CHIEF_TITLE` without display_name; `brain_environment`).
    pub chief_title: Option<String>,
    pub bundled_cli: Option<PathBuf>,
    pub acpmux_bin: Option<PathBuf>,
    /// `MUX_HARNESS`.
    pub harness: Option<String>,
}

static TAKEN: OnceLock<Option<String>> = OnceLock::new();

/// Reads and removes `CMUX_TUI_CHIEF_BRAINS`.
///
/// # Safety
///
/// Call before any thread starts (env removal is racy).
pub unsafe fn take_from_env() {
    let value = std::env::var(ENV).ok().filter(|v| !v.trim().is_empty());
    // SAFETY: forwarded from this function's contract (no other thread yet).
    unsafe { std::env::remove_var(ENV) };
    let _ = TAKEN.set(value);
}

/// The start value, for `server ensure` to pass on.
pub fn taken() -> Option<String> {
    match TAKEN.get() {
        Some(taken) => taken.clone(),
        None => std::env::var(ENV).ok().filter(|v| !v.trim().is_empty()),
    }
}

fn config() -> Option<BrainsConfig> {
    let raw = taken()?;
    match serde_json::from_str::<BrainsConfig>(&raw) {
        Ok(config) if config.executable.is_absolute() && config.home.is_absolute() => Some(config),
        Ok(_) => {
            eprintln!("cmux-tui: {ENV}: executable and home must be absolute; no Chief brains");
            None
        }
        Err(error) => {
            eprintln!("cmux-tui: {ENV}: {error}; no Chief brains");
            None
        }
    }
}

/// Configured Chief `home`: default Chief's brain home, others' root.
pub(crate) fn configured_home() -> Option<PathBuf> {
    config().map(|config| config.home)
}

/// Brain dir: id's last 8 chars (40 ULID random bits), lowercased.
pub fn brain_home(home: &Path, chief: &str) -> PathBuf {
    let tail = chief.get(chief.len().saturating_sub(8)..).unwrap_or(chief);
    home.join("c").join(tail.to_ascii_lowercase())
}

/// Brain's `optchat/tools.sock` for `chief.engine.*`/`chief.stop` (chief-brains-v1).
/// Errors: `not_configured`, or `unavailable` (dir not this Chief's). A stopped
/// brain's socket won't answer (`chief_control::ask`: `unavailable`).
pub fn tools_socket(chief: &str) -> Result<PathBuf, (&'static str, String)> {
    let config =
        config().ok_or(("not_configured", "this daemon runs no Chief brains".to_owned()))?;
    let mux_home = brain_home(&config.home, chief);
    let owner = std::fs::read_to_string(mux_home.join("chief-id")).unwrap_or_default();
    if owner.trim() != chief {
        return Err(("unavailable", format!("Chief {chief}'s brain is not running")));
    }
    Ok(mux_home.join(LONGEST_SOCKET))
}

/// Longest socket under a brain dir; if it doesn't fit, no brain.
const LONGEST_SOCKET: &str = "optchat/tools.sock";

fn sockets_fit(mux_home: &Path) -> bool {
    mux_home.join(LONGEST_SOCKET).as_os_str().len() <= cmux_unix_socket::PORTABLE_MAX_PATH_BYTES
}

/// The brain's whole environment (it starts empty). `title` (record's
/// display_name) becomes `MUX_CHIEF_TITLE` so each DM shows its name (hq-6d
/// 2026-10-14); `None`/empty keeps the app's.
pub fn brain_environment(
    config: &BrainsConfig,
    chief: &str,
    title: Option<&str>,
    inherited: &dyn Fn(&str) -> Option<String>,
) -> BTreeMap<String, String> {
    let mux_home = brain_home(&config.home, chief);
    let app = &config.app;
    // Account home, not inherited HOME: a job-runner launch (nx-remote on mac26)
    // gave HOME=job root, hiding Claude settings env (hq-6d P1 2026-10-14).
    let user_home = account_home().or_else(|| inherited("HOME")).unwrap_or_else(|| "/".into());
    let mut env = BTreeMap::new();
    let mut put = |key: &str, value: String| {
        env.insert(key.to_owned(), value);
    };
    let mut path: Vec<String> = app.bin_dir.iter().map(|d| d.display().to_string()).collect();
    path.extend(
        // Absolute only: relative entries could run planted project files.
        app.path
            .iter()
            .flat_map(|p| p.split(':'))
            .filter(|d| d.starts_with('/'))
            .map(str::to_owned),
    );
    path.extend(
        ["bin", ".local/bin", ".bun/bin", ".cargo/bin"].map(|d| format!("{user_home}/{d}")),
    );
    path.extend(
        ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
            .map(str::to_owned),
    );
    let mut seen = BTreeSet::new();
    path.retain(|d| seen.insert(d.clone()));
    put("PATH", path.join(":"));
    put("HOME", user_home);
    put("MUX_HOME", mux_home.display().to_string());
    put("MUX_AGENT_TOKEN_FILE", mux_home.join("agent-token").display().to_string());
    put("MUX_HOST_LOG", mux_home.join("host.log").display().to_string());
    // `cmux chief` in the brain's turns opens this build's Chief home.
    put("CMUX_CHIEF_HOME", config.home.display().to_string());
    // The constant links to the app that last opened Home (ChiefAppLinks).
    put("CMUX_SOCKET_PATH", config.home.join("state/app.sock").display().to_string());
    put("CMUX_APP_DAEMON_SOCKET", config.home.join("state/app-daemon.sock").display().to_string());
    // Shared Chief-home acpmux; brain never shuts it down.
    put("ACPMUX_HOME", config.home.join("acpmux").display().to_string());
    put("OPTCHAT_ACPMUX_SHARED", "1".into());
    put("ACPMUX_SECRET_TOOLS", "1".into());
    put("OPTCHAT_CHIEF_PARTICIPANT", chief.to_owned());
    // Lawrence 2026-10-13: Chiefs act on their own; the loop guard stops loops.
    put("OPTCHAT_GROUP_WAKE", "every".into());
    let optional = [
        ("MUX_USER_NAME", app.user_name.clone()),
        (
            "MUX_CHIEF_TITLE",
            title
                .filter(|t| !t.trim().is_empty())
                .map(str::to_owned)
                .or_else(|| app.chief_title.clone()),
        ),
        ("CMUX_BUNDLED_CLI_PATH", app.bundled_cli.as_ref().map(|p| p.display().to_string())),
        ("ACPMUX_BIN", app.acpmux_bin.as_ref().map(|p| p.display().to_string())),
        ("MUX_HARNESS", app.harness.clone()),
    ];
    for (key, value) in optional {
        if let Some(value) = value.filter(|v| !v.is_empty()) {
            put(key, value);
        }
    }
    // CMUX_BUILD_SPACE (cmux-build-space, `unusable` too): keep cmux Cloud calls
    // in this build's space, never nightly's.
    for key in ["USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "LC_ALL", "CMUX_BUILD_SPACE"] {
        if let Some(value) = inherited(key) {
            put(key, value);
        }
    }
    env
}

/// Account home via getpwuid_r (None off Unix); brain's HOME whoever starts it.
pub fn account_home() -> Option<String> {
    #[cfg(unix)]
    {
        let mut buffer = vec![0 as libc::c_char; 4096];
        let mut record = std::mem::MaybeUninit::<libc::passwd>::uninit();
        let mut found: *mut libc::passwd = std::ptr::null_mut();
        // SAFETY: every pointer is valid for the call and the buffer length
        // is the buffer's length.
        let rc = unsafe {
            libc::getpwuid_r(
                libc::getuid(),
                record.as_mut_ptr(),
                buffer.as_mut_ptr(),
                buffer.len(),
                &mut found,
            )
        };
        if rc != 0 || found.is_null() {
            return None;
        }
        // SAFETY: getpwuid_r succeeded, so pw_dir points into `buffer`.
        let dir = unsafe { std::ffi::CStr::from_ptr((*found).pw_dir) };
        dir.to_str().ok().filter(|d| d.starts_with('/')).map(str::to_owned)
    }
    #[cfg(not(unix))]
    {
        None
    }
}

/// What the supervisor hears.
enum Signal {
    /// A committed message: its conversation and author.
    Message {
        conversation: String,
        author: String,
    },
    Typing {
        conversation: String,
        participant: String,
        on: bool,
    },
    /// A new Chief; `reply` hears what happened to its brain.
    Created(Box<ChiefRecord>, Option<mpsc::Sender<BrainStart>>),
    Updated(Box<ChiefRecord>),
    Deleted(String),
    /// `chief.engine.set`: start the brain if not running; `reply` says if one runs
    /// (or restarts).
    Control(String, Option<mpsc::Sender<bool>>),
    #[cfg_attr(not(unix), allow(dead_code))]
    Exited {
        chief: String,
        pid: u32,
        success: bool,
    },
    Shutdown(mpsc::Sender<()>),
}

/// Supervisor inbox; empty until [`start`].
#[derive(Default)]
pub(crate) struct Slot {
    sender: Mutex<Option<mpsc::Sender<Signal>>>,
    /// Signals before [`start`] (socket accepts first), so early creates get brains.
    /// Only if configured, max [`EARLY_MAX`]; lock `sender` before `early`.
    early: Mutex<Vec<Signal>>,
    /// Supervisor stopped ([`ChiefBrains::stop`]): new brains answered at once.
    stopped: std::sync::atomic::AtomicBool,
    /// Unhandled signals (not `Exited`/`Shutdown`) that may start a brain.
    queued: std::sync::atomic::AtomicUsize,
    /// Brains running or in backoff, last count.
    live: std::sync::atomic::AtomicUsize,
}

/// New Chief's brain result (`brain` in create/adopt answers): `no_supervisor`,
/// `launch_disabled`, `error` (see log), `unconfirmed` (may still start). Creates
/// during supervisor start wait for the real answer.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum BrainStart {
    Started,
    NotStarted(&'static str),
}

impl BrainStart {
    pub(crate) fn wire(&self) -> serde_json::Value {
        match self {
            Self::Started => serde_json::json!({"state": "started"}),
            Self::NotStarted(reason) => {
                serde_json::json!({"state": "not_started", "reason": reason})
            }
        }
    }
}

/// A new Chief's brain outcome, known or to wait for.
pub(crate) enum BrainPending {
    Ready(BrainStart),
    Wait(mpsc::Receiver<BrainStart>),
}

impl BrainPending {
    /// The outcome; a supervisor that does not answer in 5 s is an error.
    pub(crate) fn resolve(self) -> BrainStart {
        match self {
            Self::Ready(start) => start,
            Self::Wait(answer) => answer
                .recv_timeout(Duration::from_secs(5))
                .unwrap_or(BrainStart::NotStarted("unconfirmed")),
        }
    }
}

/// The most signals [`Slot`] keeps before the supervisor starts.
const EARLY_MAX: usize = 256;

impl Slot {
    /// Owner keepers (server/owner_keepers.rs): running/backoff brains plus queued
    /// signals. Owner stop kills brains mid-turn, so link gaps, starts, backoffs keep
    /// it. 0 once stopped.
    pub(crate) fn kept(&self) -> usize {
        use std::sync::atomic::Ordering;
        if self.stopped.load(Ordering::Acquire) {
            return 0;
        }
        self.queued.load(Ordering::Acquire).saturating_add(self.live.load(Ordering::Acquire))
    }

    /// Sends, counted in [`Self::kept`] until handled; false if supervisor gone.
    fn queue(&self, sender: &mpsc::Sender<Signal>, signal: Signal) -> bool {
        use std::sync::atomic::Ordering;
        self.queued.fetch_add(1, Ordering::AcqRel);
        if sender.send(signal).is_ok() {
            return true;
        }
        self.handled();
        false
    }

    /// Keeps `signal` until the supervisor starts, counted as [`Self::queue`] does.
    fn keep_early(&self, early: &mut Vec<Signal>, signal: Signal) {
        self.queued.fetch_add(1, std::sync::atomic::Ordering::AcqRel);
        early.push(signal);
    }

    /// One counted signal was handled (or never reached the supervisor).
    fn handled(&self) {
        use std::sync::atomic::Ordering;
        let _ = self.queued.fetch_update(Ordering::AcqRel, Ordering::Acquire, |n| n.checked_sub(1));
    }

    fn send(&self, signal: Signal) {
        if self.stopped.load(std::sync::atomic::Ordering::Acquire) {
            return;
        }
        let sender = self.sender.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(sender) = sender.as_ref() {
            self.queue(sender, signal);
        } else if taken().is_some() {
            let mut early = self.early.lock().unwrap_or_else(PoisonError::into_inner);
            if early.len() < EARLY_MAX {
                self.keep_early(&mut early, signal);
            }
        }
    }

    /// A mux event: committed messages and typing go to the supervisor.
    pub(crate) fn observe(&self, event: &ConversationEvent) {
        let signal = match event {
            ConversationEvent::Changed { conversation, change, .. }
                if change.get("kind").and_then(|k| k.as_str()) == Some("message") =>
            {
                let Some(author) = change.pointer("/message/author").and_then(|a| a.as_str())
                else {
                    return;
                };
                Signal::Message { conversation: conversation.clone(), author: author.to_owned() }
            }
            ConversationEvent::Typing { conversation, participant, on } => Signal::Typing {
                conversation: conversation.clone(),
                participant: participant.clone(),
                on: *on,
            },
            _ => return,
        };
        self.send(signal);
    }

    /// `chief.engine.set` (chief_control.rs): start if not running. Answer: runs now;
    /// `None` before supervisor start.
    #[cfg_attr(not(unix), allow(dead_code))]
    pub(crate) fn start_for_control(&self, chief: &str) -> Option<mpsc::Receiver<bool>> {
        let sender = self.sender.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(sender) = sender.as_ref() {
            let (reply, answer) = mpsc::channel();
            let sent = self.queue(sender, Signal::Control(chief.to_owned(), Some(reply)));
            return sent.then_some(answer);
        }
        drop(sender);
        self.send(Signal::Control(chief.to_owned(), None));
        None
    }

    /// Committed write (not replay). New Chief: brain result now or to await
    /// (never under the registry lock; supervisor reads it).
    pub(crate) fn chief_written(
        &self,
        record: &ChiefRecord,
        created: bool,
        deleted: bool,
    ) -> Option<BrainPending> {
        if deleted {
            self.send(Signal::Deleted(record.id.clone()));
            return None;
        }
        if !created {
            self.send(Signal::Updated(Box::new(record.clone())));
            return None;
        }
        let sender = self.sender.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(sender) = sender.as_ref() {
            let (reply, answer) = mpsc::channel();
            if self.queue(sender, Signal::Created(Box::new(record.clone()), Some(reply))) {
                return Some(BrainPending::Wait(answer));
            }
            return Some(BrainPending::Ready(BrainStart::NotStarted("error")));
        }
        if config().is_none() || self.stopped.load(std::sync::atomic::Ordering::Acquire) {
            return Some(BrainPending::Ready(BrainStart::NotStarted("no_supervisor")));
        }
        // Supervisor starting: signal and reply wait in `early` for `start`, under the
        // `sender` lock so `start` can't drain between. Creates always wait (bounded by
        // MAX_CHIEFS; others capped at EARLY_MAX).
        let mut early = self.early.lock().unwrap_or_else(PoisonError::into_inner);
        let (reply, answer) = mpsc::channel();
        self.keep_early(&mut early, Signal::Created(Box::new(record.clone()), Some(reply)));
        drop(early);
        drop(sender);
        Some(BrainPending::Wait(answer))
    }
}

/// The running supervisor; [`ChiefBrains::stop`] ends every brain.
pub struct ChiefBrains {
    sender: mpsc::Sender<Signal>,
    thread: Option<std::thread::JoinHandle<()>>,
    mux: Weak<Mux>,
}

impl ChiefBrains {
    /// Stops brains (SIGTERM, 5 s, SIGKILL) and the supervisor.
    pub fn stop(mut self) {
        if let Some(mux) = self.mux.upgrade() {
            let slot = &mux.chiefs().brains;
            slot.stopped.store(true, std::sync::atomic::Ordering::Release);
            slot.sender.lock().unwrap_or_else(PoisonError::into_inner).take();
            slot.early.lock().unwrap_or_else(PoisonError::into_inner).clear();
        }
        let (done, ended) = mpsc::channel();
        if self.sender.send(Signal::Shutdown(done)).is_ok() {
            let _ = ended.recv_timeout(SHUTDOWN_GRACE + Duration::from_secs(1));
        }
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

/// Starts the supervisor if `CMUX_TUI_CHIEF_BRAINS` is set.
pub fn start(mux: &Arc<Mux>, socket: &Path) -> Option<ChiefBrains> {
    let Some(config) = config() else {
        // No supervisor will run: what waited for one keeps no owner.
        let slot = &mux.chiefs().brains;
        let dropped =
            std::mem::take(&mut *slot.early.lock().unwrap_or_else(PoisonError::into_inner));
        for _ in dropped {
            slot.handled();
        }
        return None;
    };
    // Debug tests: block until the test opens this FIFO, proving an early create
    // waits (tests/cli/chief_brains.rs). No sleep, no polling.
    #[cfg(debug_assertions)]
    if let Some(gate) = std::env::var_os("CMUX_TUI_TEST_CHIEF_BRAINS_GATE") {
        let _ = std::fs::File::open(gate);
    }
    let (sender, inbox) = mpsc::channel();
    {
        let slot = &mux.chiefs().brains;
        let mut installed = slot.sender.lock().unwrap_or_else(PoisonError::into_inner);
        for early in slot.early.lock().unwrap_or_else(PoisonError::into_inner).drain(..) {
            // Counted when it was kept (`keep_early`).
            if sender.send(early).is_err() {
                slot.handled();
            }
        }
        *installed = Some(sender.clone());
    }
    let mut supervisor = Supervisor {
        mux: Arc::downgrade(mux),
        socket: socket.to_owned(),
        config,
        brains: BTreeMap::new(),
        sender: sender.clone(),
    };
    let thread = std::thread::Builder::new()
        .name("chief-brains".into())
        .spawn(move || {
            // Before any brain starts: its lock probe cannot race a start.
            remove_old_acpmux_homes(
                &supervisor.config.home,
                supervisor.config.app.acpmux_bin.as_deref(),
            );
            supervisor.run(&inbox);
        })
        .ok()?;
    Some(ChiefBrains { sender, thread: Some(thread), mux: Arc::downgrade(mux) })
}

/// Record's engine (`cmux chief new --harness unii`, `chiefs` `harness`) as
/// `OPTCHAT_CHIEF_*` (before `MUX_HARNESS`). Brain's `engine.json` (`cmux chief
/// engine`) still wins.
pub(crate) fn record_engine_env(engine: &crate::chief_registry::Engine) -> Vec<(String, String)> {
    [
        ("OPTCHAT_CHIEF_HARNESS", &engine.harness),
        ("OPTCHAT_CHIEF_MODEL", &engine.model),
        ("OPTCHAT_CHIEF_EFFORT", &engine.effort),
    ]
    .into_iter()
    .filter_map(|(key, value)| {
        let value = value.as_deref()?.trim();
        (!value.is_empty() && value != "default").then(|| (key.to_owned(), value.to_owned()))
    })
    .collect()
}

/// The record fields the brain renders into its prompt or grant at start.
fn prompt_key(record: &ChiefRecord) -> String {
    serde_json::json!([
        record.display_name,
        record.role,
        record.personality,
        record.instructions,
        record.tools,
        record.harnesses,
        record.self_edit,
    ])
    .to_string()
}

#[cfg(unix)]
const SIGTERM: i32 = libc::SIGTERM;
#[cfg(not(unix))]
const SIGTERM: i32 = 15;
#[cfg(unix)]
const SIGKILL: i32 = libc::SIGKILL;
#[cfg(not(unix))]
const SIGKILL: i32 = 9;

/// A started brain, its group leader. `reaped` is set under lock before the reap,
/// so no signal hits a reused group id.
struct Process {
    pid: u32,
    reaped: Arc<Mutex<bool>>,
}

impl Process {
    #[cfg(not(unix))]
    fn signal(&self, _: i32) {}

    #[cfg(unix)]
    fn signal(&self, signal: i32) {
        let reaped = self.reaped.lock().unwrap_or_else(PoisonError::into_inner);
        if !*reaped && let Ok(group) = i32::try_from(self.pid) {
            // SAFETY: kill has no memory preconditions; the group's leader is
            // not reaped (checked under the lock), so its id is still ours.
            unsafe { libc::kill(-group, signal) };
        }
    }
}

struct Brain {
    process: Option<Process>,
    started_at: Instant,
    /// The prompt fields the running process started with.
    prompt: String,
    last_activity: Instant,
    failures: u32,
    retry_at: Option<Instant>,
    /// SIGTERM sent by the supervisor: the exit is expected.
    stopping: bool,
    /// Start again once the process ended (a prompt change).
    restart: bool,
    /// Message arrived while running: restart if it ends (exit 0, idle stop).
    pending_wake: bool,
    /// The held-lock note was logged.
    lock_noted: bool,
    /// The Chief was deleted: when the process ends, its sessions end too.
    deleted: bool,
    typing: BTreeSet<String>,
}

impl Brain {
    fn new() -> Self {
        let now = Instant::now();
        Self {
            process: None,
            started_at: now,
            prompt: String::new(),
            last_activity: now,
            failures: 0,
            retry_at: None,
            stopping: false,
            restart: false,
            pending_wake: false,
            lock_noted: false,
            deleted: false,
            typing: BTreeSet::new(),
        }
    }

    fn terminate(&mut self) {
        if let Some(process) = &self.process {
            self.stopping = true;
            process.signal(SIGTERM);
        }
    }

    fn back_off(&mut self) {
        let backoff = BACKOFF_MIN.saturating_mul(1 << self.failures.min(6)).min(BACKOFF_MAX);
        self.failures += 1;
        self.retry_at = Some(Instant::now() + backoff);
    }
}

struct Supervisor {
    mux: Weak<Mux>,
    #[cfg_attr(not(unix), allow(dead_code))]
    socket: PathBuf,
    config: BrainsConfig,
    brains: BTreeMap<String, Brain>,
    #[cfg_attr(not(unix), allow(dead_code))]
    sender: mpsc::Sender<Signal>,
}

impl Supervisor {
    fn run(&mut self, inbox: &mpsc::Receiver<Signal>) {
        loop {
            let signal = match self.next_deadline() {
                Some(at) => {
                    match inbox.recv_timeout(at.saturating_duration_since(Instant::now())) {
                        Ok(signal) => Some(signal),
                        Err(mpsc::RecvTimeoutError::Timeout) => None,
                        Err(mpsc::RecvTimeoutError::Disconnected) => return,
                    }
                }
                None => match inbox.recv() {
                    Ok(signal) => Some(signal),
                    Err(_) => return,
                },
            };
            match signal {
                Some(Signal::Shutdown(done)) => {
                    self.shutdown(inbox);
                    let _ = done.send(());
                    return;
                }
                Some(signal) => {
                    let counted = !matches!(signal, Signal::Exited { .. });
                    self.handle(signal);
                    self.on_time();
                    self.publish_kept(counted);
                }
                None => {
                    self.on_time();
                    self.publish_kept(false);
                }
            }
        }
    }

    /// Publishes [`Slot::kept`]; `counted` drops one queued signal. Keepers re-read on
    /// change (client presence wake).
    fn publish_kept(&self, counted: bool) {
        use std::sync::atomic::Ordering;
        let Some(mux) = self.mux.upgrade() else { return };
        let slot = &mux.chiefs().brains;
        let live =
            self.brains.values().filter(|b| b.process.is_some() || b.retry_at.is_some()).count();
        let before = slot.kept();
        slot.live.store(live, Ordering::Release);
        if counted {
            slot.handled();
        }
        if slot.kept() != before {
            mux.clients.notify_client_presence();
        }
    }

    fn next_deadline(&self) -> Option<Instant> {
        self.brains
            .values()
            .flat_map(|b| {
                // As `on_time`: typing brains aren't idle-stopped, else a past deadline spins
                // zero waits; typing's end sets `last_activity`.
                let idle = (b.process.is_some() && !b.stopping && b.typing.is_empty())
                    .then_some(b.last_activity + IDLE);
                [b.retry_at, idle]
            })
            .flatten()
            .min()
    }

    fn handle(&mut self, signal: Signal) {
        match signal {
            Signal::Message { conversation, author } => {
                for chief in self.woken_by(&conversation, &author) {
                    self.wake(&chief);
                }
            }
            Signal::Typing { conversation, participant, on } => {
                let Some(brain) = self.brains.get_mut(&participant) else { return };
                brain.last_activity = Instant::now();
                if on {
                    brain.typing.insert(conversation);
                } else {
                    brain.typing.remove(&conversation);
                    if brain.typing.is_empty() && brain.restart && !brain.stopping {
                        brain.terminate();
                    }
                }
            }
            Signal::Created(record, reply) => {
                if !is_default(&record) {
                    self.wake(&record.id);
                }
                if let Some(reply) = reply {
                    let running = self.brains.get(&record.id).is_some_and(|b| b.process.is_some());
                    let held = lock_held(
                        &brain_home(&self.config.home, &record.id).join("state/host.lock"),
                    );
                    let _ = reply.send(if running || held {
                        BrainStart::Started
                    } else if crate::agent_launch::disabled() {
                        BrainStart::NotStarted("launch_disabled")
                    } else {
                        BrainStart::NotStarted("error")
                    });
                }
            }
            Signal::Updated(record) => {
                let Some(brain) = self.brains.get_mut(&record.id) else { return };
                // Not running, unchanged, or already stopping for good.
                if brain.process.is_none()
                    || brain.prompt == prompt_key(&record)
                    || (brain.stopping && !brain.restart)
                {
                    return;
                }
                brain.restart = true;
                if brain.typing.is_empty() {
                    brain.terminate();
                }
            }
            Signal::Deleted(chief) => {
                if let Some(brain) = self.brains.get_mut(&chief) {
                    brain.restart = false;
                    brain.pending_wake = false;
                    brain.retry_at = None;
                    brain.deleted = true;
                    brain.terminate();
                    if brain.process.is_some() {
                        return;
                    }
                }
                let mux_home = brain_home(&self.config.home, &chief);
                stop_lock_holder(&mux_home.join("state/host.lock"));
                self.end_sessions(&chief);
                self.brains.remove(&chief);
            }
            Signal::Control(chief, reply) => {
                // Like a message: an ending brain restarts after exit (`pending_wake`).
                self.wake(&chief);
                if let Some(reply) = reply {
                    let running = self.brains.get(&chief).is_some_and(|b| b.process.is_some());
                    let _ = reply.send(running);
                }
            }
            Signal::Exited { chief, pid, success } => self.exited(&chief, pid, success),
            Signal::Shutdown(_) => {}
        }
    }

    /// Chief participants (not default/author) woken by a person's or Chief's message.
    fn woken_by(&self, conversation: &str, author: &str) -> Vec<String> {
        let Some(mux) = self.mux.upgrade() else { return Vec::new() };
        let head = match mux.with_conversations(|store| store.head(conversation)) {
            Ok(Some(head)) => head,
            _ => return Vec::new(),
        };
        let chiefs: BTreeSet<String> = list_chiefs(&mux).into_iter().map(|r| r.id).collect();
        let by_person = head
            .participants
            .iter()
            .any(|p| p.id == author && p.kind == cmux_conversation::ParticipantKind::Human);
        if !by_person && !chiefs.contains(author) {
            return Vec::new();
        }
        head.participants
            .iter()
            .map(|p| p.id.clone())
            .filter(|id| id != author && id != DEFAULT_CHIEF && chiefs.contains(id))
            .collect()
    }

    fn wake(&mut self, chief: &str) {
        let brain = self.brains.entry(chief.to_owned()).or_insert_with(Brain::new);
        brain.last_activity = Instant::now();
        if brain.process.is_some() {
            brain.pending_wake = true;
            return;
        }
        // A brain that failed starts again at its retry time, not per message.
        if brain.retry_at.is_some_and(|at| at > Instant::now()) {
            return;
        }
        brain.retry_at = None;
        self.spawn(chief);
    }

    fn exited(&mut self, chief: &str, pid: u32, success: bool) {
        let Some(brain) = self.brains.get_mut(chief) else { return };
        if brain.process.as_ref().map(|p| p.pid) != Some(pid) {
            return;
        }
        brain.process = None;
        brain.typing.clear();
        if brain.deleted {
            self.brains.remove(chief);
            self.end_sessions(chief);
            return;
        }
        let expected = std::mem::take(&mut brain.stopping);
        let woken = std::mem::take(&mut brain.pending_wake);
        if std::mem::take(&mut brain.restart) || (woken && (expected || success)) {
            brain.failures = 0;
            self.spawn(chief);
            return;
        }
        if expected || success {
            brain.failures = 0;
            return;
        }
        if brain.started_at.elapsed() >= HEALTHY_RUN {
            brain.failures = 0;
        }
        brain.back_off();
    }

    fn on_time(&mut self) {
        let now = Instant::now();
        let mut retry = Vec::new();
        for (chief, brain) in &mut self.brains {
            if brain.retry_at.is_some_and(|at| at <= now) {
                brain.retry_at = None;
                if brain.last_activity.elapsed() < IDLE {
                    retry.push(chief.clone());
                }
            }
            if brain.process.is_some()
                && !brain.stopping
                && brain.typing.is_empty()
                && brain.last_activity + IDLE <= now
            {
                brain.restart = false;
                brain.pending_wake = false;
                brain.terminate();
            }
        }
        for chief in retry {
            self.spawn(&chief);
        }
    }

    fn spawn(&mut self, chief: &str) {
        let Some(mux) = self.mux.upgrade() else { return };
        let Some(record) = list_chiefs(&mux).into_iter().find(|r| r.id == chief) else {
            self.brains.remove(chief);
            return;
        };
        if is_default(&record) {
            return;
        }
        // cx-tgf4h: agents off this build session: no brain (it'd only hold the message).
        if crate::agent_launch::disabled() {
            let brain = self.brains.entry(chief.to_owned()).or_insert_with(Brain::new);
            if !std::mem::replace(&mut brain.lock_noted, true) {
                eprintln!(
                    "cmux-tui: Chief brain {chief} does not start: {}",
                    crate::agent_launch::MESSAGE
                );
            }
            return;
        }
        let mux_home = brain_home(&self.config.home, chief);
        if !sockets_fit(&mux_home) {
            let brain = self.brains.entry(chief.to_owned()).or_insert_with(Brain::new);
            if !std::mem::replace(&mut brain.lock_noted, true) {
                eprintln!(
                    "cmux-tui: Chief brain {chief} cannot start: {} is too long for its sockets",
                    mux_home.display()
                );
            }
            return;
        }
        // Two ids with the same tail would share a directory: the first keeps it.
        let owner = std::fs::read_to_string(mux_home.join("chief-id")).unwrap_or_default();
        if !owner.trim().is_empty() && owner.trim() != chief {
            let brain = self.brains.entry(chief.to_owned()).or_insert_with(Brain::new);
            if !std::mem::replace(&mut brain.lock_noted, true) {
                eprintln!(
                    "cmux-tui: Chief brain {chief} cannot start: {} is Chief {}'s",
                    mux_home.display(),
                    owner.trim()
                );
            }
            return;
        }
        // An earlier owner's brain holds the lock: keep it (new token breaks binding).
        if lock_held(&brain_home(&self.config.home, chief).join("state/host.lock")) {
            let brain = self.brains.entry(chief.to_owned()).or_insert_with(Brain::new);
            if !std::mem::replace(&mut brain.lock_noted, true) {
                eprintln!("cmux-tui: Chief brain {chief} already runs (its lock is held)");
            }
            return;
        }
        match self.launch(&mux, &record) {
            Ok(process) => {
                let brain = self.brains.entry(chief.to_owned()).or_insert_with(Brain::new);
                brain.process = Some(process);
                brain.lock_noted = false;
                brain.started_at = Instant::now();
                brain.prompt = prompt_key(&record);
            }
            Err(error) => {
                eprintln!("cmux-tui: Chief brain {chief} did not start: {error:#}");
                self.brains.entry(chief.to_owned()).or_insert_with(Brain::new).back_off();
            }
        }
    }

    #[cfg(not(unix))]
    fn launch(&self, _: &Mux, _: &ChiefRecord) -> anyhow::Result<Process> {
        anyhow::bail!("Chief brains run on unix only")
    }

    #[cfg(unix)]
    fn launch(&self, mux: &Mux, record: &ChiefRecord) -> anyhow::Result<Process> {
        use std::io::Write as _;
        use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
        use std::os::unix::process::CommandExt;

        let mux_home = brain_home(&self.config.home, &record.id);
        std::fs::DirBuilder::new().recursive(true).mode(0o700).create(&mux_home)?;
        std::fs::write(mux_home.join("chief-id"), &record.id)?;
        let token = mux.with_conversations(|store| store.mint_agent_token(&record.id))?;
        let token_file = mux_home.join("agent-token");
        let _ = std::fs::remove_file(&token_file);
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&token_file)?;
        file.write_all(token.as_bytes())?;
        drop(file);
        let log = open_host_log(&mux_home.join("host.log"))?;
        let inherited = |key: &str| std::env::var(key).ok().filter(|v| !v.is_empty());
        let mut command = std::process::Command::new(&self.config.executable);
        command
            .arg("host")
            .arg("--daemon-socket")
            .arg(&self.socket)
            .arg("--mux-home")
            .arg(&mux_home)
            .env_clear()
            .envs(brain_environment(
                &self.config,
                &record.id,
                Some(&record.display_name),
                &inherited,
            ))
            .envs(record_engine_env(&record.engine))
            .current_dir(&mux_home)
            .stdin(std::process::Stdio::null())
            .stdout(log.try_clone()?)
            .stderr(log)
            .process_group(0);
        let mut child = command.spawn()?;
        let pid = child.id();
        let reaped = Arc::new(Mutex::new(false));
        let (sender, chief, flag) = (self.sender.clone(), record.id.clone(), reaped.clone());
        std::thread::Builder::new().name("chief-brain-wait".into()).spawn(move || {
            let zombie = wait_exited(pid);
            {
                // Leader is a zombie (id held): kill its group remains (turn processes; acpmux
                // has its own group), mark reaped before reap frees the id.
                let mut reaped = flag.lock().unwrap_or_else(PoisonError::into_inner);
                if zombie && let Ok(group) = i32::try_from(pid) {
                    // SAFETY: as Process::signal; the leader is not reaped yet.
                    unsafe { libc::kill(-group, libc::SIGTERM) };
                }
                *reaped = true;
            }
            let success = child.wait().is_ok_and(|status| status.success());
            let _ = sender.send(Signal::Exited { chief, pid, success });
        })?;
        Ok(Process { pid, reaped })
    }

    /// Runs `end-sessions` as `chief` on the shared acpmux (only its turns, compactor,
    /// subagents), for crashed/stopped brains. Reaped on its own thread.
    fn end_sessions(&self, chief: &str) {
        let mux_home = brain_home(&self.config.home, chief);
        if !mux_home.is_dir() {
            return;
        }
        let inherited = |key: &str| std::env::var(key).ok().filter(|v| !v.is_empty());
        let spawned = std::process::Command::new(&self.config.executable)
            .arg("end-sessions")
            .env_clear()
            .envs(brain_environment(&self.config, chief, None, &inherited))
            .current_dir(&mux_home)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn();
        // Deleted Chief: folder goes after, unless a live Chief shares the id tail.
        let shared = self.mux.upgrade().is_some_and(|mux| {
            list_chiefs(&mux).iter().any(|r| brain_home(&self.config.home, &r.id) == mux_home)
        });
        let owner = chief.to_owned();
        let remove = move || {
            if !shared {
                remove_brain_home(&mux_home, &owner);
            }
        };
        match spawned {
            Ok(mut child) => {
                let _ = std::thread::Builder::new().name("chief-sessions-end".into()).spawn(
                    move || {
                        let _ = child.wait();
                        remove();
                    },
                );
            }
            Err(error) => {
                eprintln!("cmux-tui: ending the sessions of Chief {chief} did not start: {error}");
                remove();
            }
        }
    }

    /// SIGTERM, bounded wait, SIGKILL: no brain outlives its owner unseen.
    fn shutdown(&mut self, inbox: &mpsc::Receiver<Signal>) {
        for brain in self.brains.values_mut() {
            brain.restart = false;
            brain.pending_wake = false;
            brain.retry_at = None;
            brain.terminate();
        }
        let deadline = Instant::now() + SHUTDOWN_GRACE;
        while self.brains.values().any(|b| b.process.is_some()) {
            match inbox.recv_timeout(deadline.saturating_duration_since(Instant::now())) {
                Ok(Signal::Exited { chief, pid, .. }) => {
                    if let Some(brain) = self.brains.get_mut(&chief)
                        && brain.process.as_ref().map(|p| p.pid) == Some(pid)
                    {
                        brain.process = None;
                    }
                }
                Ok(_) => {}
                Err(_) => break,
            }
        }
        for brain in self.brains.values() {
            if let Some(process) = &brain.process {
                process.signal(SIGKILL);
            }
        }
    }
}

/// `WNOWAIT` wait: true once `pid` is a zombie.
#[cfg(unix)]
fn wait_exited(pid: u32) -> bool {
    let id = libc::id_t::from(pid);
    loop {
        // SAFETY: a zeroed siginfo_t is a valid out buffer for waitid.
        let mut info: libc::siginfo_t = unsafe { std::mem::zeroed() };
        // SAFETY: waitid writes only into `info`; WNOWAIT leaves the child
        // waitable for Child::wait.
        let done =
            unsafe { libc::waitid(libc::P_PID, id, &mut info, libc::WEXITED | libc::WNOWAIT) };
        if done == 0 {
            return true;
        }
        if std::io::Error::last_os_error().raw_os_error() != Some(libc::EINTR) {
            return false;
        }
    }
}

/// Held by `flock` (optchat-chief lock.rs)? Missing: no.
fn lock_held(lock: &Path) -> bool {
    #[cfg(unix)]
    {
        let Ok(file) = std::fs::OpenOptions::new().read(true).open(lock) else { return false };
        lock_held_on(file)
    }
    #[cfg(not(unix))]
    {
        let _ = lock;
        false
    }
}

/// [`lock_held`] on open `file`. Never leaves the lock taken, even while a
/// forked child holds this descriptor. A failed look reads as held.
#[cfg(unix)]
fn lock_held_on(file: std::fs::File) -> bool {
    use cmux_file_lock::{FileLock, Kind};
    FileLock::held_elsewhere(&file, Kind::Exclusive).unwrap_or(true)
}

/// Removes `chief`'s brain folder: a real dir (no symlink), `chief-id` exactly `chief`,
/// and lock unheld (even by a stale brain).
fn remove_brain_home(dir: &Path, chief: &str) {
    let owner = std::fs::read_to_string(dir.join("chief-id")).unwrap_or_default();
    if !std::fs::symlink_metadata(dir).is_ok_and(|m| m.is_dir())
        || owner.trim() != chief
        || lock_held(&dir.join("state/host.lock"))
    {
        return;
    }
    if let Err(error) = std::fs::remove_dir_all(dir) {
        eprintln!("cmux-tui: removing {}: {error}", dir.display());
    }
}

/// SIGTERMs `lock`'s holder (pid optchat-chief writes).
fn stop_lock_holder(lock: &Path) {
    #[cfg(unix)]
    if lock_held(lock)
        && let Some(pid) = std::fs::read_to_string(lock)
            .ok()
            .and_then(|text| text.split_whitespace().next()?.parse::<i32>().ok())
            .filter(|pid| *pid > 1)
    {
        // SAFETY: kill and getpgid have no memory preconditions; the lock
        // is held, so its recorded holder is alive. A group leader (as this
        // supervisor starts brains) gets the signal for its whole group.
        let target = if unsafe { libc::getpgid(pid) } == pid { -pid } else { pid };
        // SAFETY: as above.
        unsafe { libc::kill(target, libc::SIGTERM) };
    }
    #[cfg(not(unix))]
    let _ = lock;
}

/// Removes old acpmux homes `<home>/c/<tail>/a`: `acpmux daemon shutdown
/// --end-agents` there, then the folder. Never NIGHTLY's `~/.cmux/chief/default`, nor
/// while a leftover brain holds that Chief's lock. Supervisor thread, before any brain.
fn remove_old_acpmux_homes(home: &Path, acpmux_bin: Option<&Path>) {
    // Without HOME the person's default home cannot be ruled out: keep all.
    let Some(user) = std::env::var_os("HOME").filter(|h| !h.is_empty()) else { return };
    // NIGHTLY's Chief home, named by the build identity resolver.
    let nightly = BuildIdentity::new(Some(NIGHTLY_BUNDLE_ID), None);
    let Ok(canonical) = std::fs::canonicalize(home) else { return };
    // Under HOME or account home (job runners differ).
    let defaults = [Some(PathBuf::from(user)), account_home().map(PathBuf::from)];
    if defaults.into_iter().flatten().any(|user| {
        std::fs::canonicalize(nightly.chief_home(&user, "default")).ok().as_deref()
            == Some(canonical.as_path())
    }) {
        return;
    }
    let Ok(entries) = std::fs::read_dir(home.join("c")) else { return };
    for entry in entries.flatten() {
        let chief_dir = home.join("c").join(entry.file_name());
        let old = chief_dir.join("a");
        // A real folder only: never follow a link out of the Chief home.
        let is_dir = std::fs::symlink_metadata(&chief_dir).is_ok_and(|m| m.is_dir())
            && std::fs::symlink_metadata(&old).is_ok_and(|m| m.is_dir());
        if !is_dir || lock_held(&chief_dir.join("state/host.lock")) {
            continue;
        }
        let acpmux = acpmux_bin.map(Path::to_path_buf).unwrap_or_else(|| "acpmux".into());
        let user = |key: &str| std::env::var(key).ok().filter(|v| !v.is_empty());
        let stop = |end_flag: bool| {
            let mut command = std::process::Command::new(&acpmux);
            command.args(["daemon", "shutdown"]);
            if end_flag {
                command.arg("--end-agents");
            }
            command
                .env_clear()
                .env("ACPMUX_HOME", &old)
                .stdin(std::process::Stdio::null())
                .stdout(std::process::Stdio::null())
                .stderr(std::process::Stdio::null());
            for key in ["PATH", "HOME", "USER", "TMPDIR"] {
                if let Some(value) = user(key) {
                    command.env(key, value);
                }
            }
            command.status().ok()
        };
        // `--end-agents` ends agents first; a pre-flag acpmux exits 2, so plain shutdown.
        // A failed stop (no acpmux, or exit 1) removes the folder only if no daemon holds its lock.
        let stopped = match stop(true) {
            Some(status) if status.code() == Some(2) => stop(false),
            other => other,
        };
        if !stopped.is_some_and(|status| status.success()) && lock_held(&old.join("daemon.lock")) {
            continue;
        }
        if let Err(error) = std::fs::remove_dir_all(&old) {
            eprintln!("cmux-tui: removing {}: {error}", old.display());
        }
    }
}

fn is_default(record: &ChiefRecord) -> bool {
    record.is_default || record.id == DEFAULT_CHIEF
}

/// The live Chiefs of `mux`'s registry (opened on first use).
fn list_chiefs(mux: &Mux) -> Vec<ChiefRecord> {
    let mut store = mux.chiefs().store.lock().unwrap_or_else(PoisonError::into_inner);
    if store.is_none() {
        match ChiefStore::open(mux.session_state_directory().as_deref()) {
            Ok(opened) => *store = Some(opened),
            Err(_) => return Vec::new(),
        }
    }
    store.as_ref().and_then(|s| s.list().ok()).unwrap_or_default()
}

#[cfg(test)]
mod record_engine_tests {
    use super::record_engine_env;
    use crate::chief_registry::Engine;

    #[test]
    fn a_record_harness_becomes_the_brains_starting_harness() {
        let engine =
            Engine { harness: Some("unii".into()), model: None, effort: Some("default".into()) };
        assert_eq!(
            record_engine_env(&engine),
            vec![("OPTCHAT_CHIEF_HARNESS".to_owned(), "unii".to_owned())]
        );
        assert!(record_engine_env(&Engine::default()).is_empty());
        let full = Engine {
            harness: Some("codex".into()),
            model: Some("gpt-5.5".into()),
            effort: Some("high".into()),
        };
        assert_eq!(record_engine_env(&full).len(), 3);
    }
}

#[cfg(test)]
mod supervisor_idle_tests {
    use super::*;

    fn supervisor() -> Supervisor {
        let (sender, _) = mpsc::channel();
        Supervisor {
            mux: Weak::new(),
            socket: PathBuf::new(),
            config: BrainsConfig {
                executable: PathBuf::new(),
                home: PathBuf::new(),
                app: AppValues::default(),
            },
            brains: BTreeMap::new(),
            sender,
        }
    }

    /// A brain typing past idle stop waits (`on_time`); a past deadline made the supervisor
    /// thread spin a core at 100% for the whole turn.
    #[test]
    fn a_brain_typing_past_the_idle_stop_leaves_no_past_deadline() {
        let now = Instant::now();
        let Some(long_ago) = now.checked_sub(IDLE + Duration::from_secs(60)) else { return };
        let mut supervisor = supervisor();
        let mut brain = Brain::new();
        // Reaped: the test's terminate (if any) signals nothing.
        brain.process = Some(Process { pid: 0, reaped: Arc::new(Mutex::new(true)) });
        brain.last_activity = long_ago;
        brain.typing.insert("conversation".into());
        supervisor.brains.insert("chief".into(), brain);

        supervisor.on_time();
        let brain = &supervisor.brains["chief"];
        assert!(!brain.stopping, "a typing brain is not stopped for idleness");
        assert!(
            supervisor.next_deadline().is_none_or(|at| at > now),
            "the supervisor's next wait is zero: it would spin"
        );

        // The turn ends: the idle stop counts from then.
        supervisor.handle(Signal::Typing {
            conversation: "conversation".into(),
            participant: "chief".into(),
            on: false,
        });
        let deadline = supervisor.next_deadline().expect("an idle brain has its stop due");
        assert!(deadline >= now + IDLE - Duration::from_secs(1));
    }
}

/// Over [`HOST_LOG_ROTATE_BYTES`]: moved to `<log>.1`.
#[cfg(unix)]
fn open_host_log(path: &Path) -> std::io::Result<std::fs::File> {
    use std::os::unix::fs::OpenOptionsExt as _;
    if std::fs::metadata(path).is_ok_and(|meta| meta.len() > HOST_LOG_ROTATE_BYTES) {
        let mut kept = path.as_os_str().to_owned();
        kept.push(".1");
        // A failed move keeps appending to the old log: the launch matters more.
        let _ = std::fs::rename(path, PathBuf::from(kept));
    }
    std::fs::OpenOptions::new().create(true).append(true).mode(0o600).open(path)
}

#[cfg(all(test, unix))]
mod host_log_tests {
    use super::*;

    /// A launch rotates an oversized log, keeping one older.
    #[test]
    fn a_launch_rotates_a_host_log_over_the_limit() {
        let dir = std::env::temp_dir().join(format!("cmux-chief-log-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let log = dir.join("host.log");
        let limit = usize::try_from(HOST_LOG_ROTATE_BYTES).unwrap();
        std::fs::write(&log, vec![b'x'; limit + 1]).unwrap();
        drop(open_host_log(&log).unwrap());
        assert_eq!(std::fs::metadata(&log).unwrap().len(), 0, "a new log starts");
        let kept = dir.join("host.log.1");
        assert_eq!(std::fs::metadata(&kept).unwrap().len(), HOST_LOG_ROTATE_BYTES + 1);

        // A log under the limit is appended to.
        std::fs::write(&log, b"small").unwrap();
        use std::io::Write as _;
        open_host_log(&log).unwrap().write_all(b" more").unwrap();
        assert_eq!(std::fs::read(&log).unwrap(), b"small more");
        let _ = std::fs::remove_dir_all(&dir);
    }
}

#[cfg(all(test, unix))]
mod lock_probe_tests {
    use super::*;

    /// A look keeps a free lock free though a forked child holds its fd (else new brains quit).
    #[test]
    fn a_look_at_a_free_brain_lock_leaves_it_free_while_a_forked_child_keeps_its_descriptor() {
        let dir = crate::fork_tests::Scratch::new("chief_brains");
        let lock = dir.path().join("host.lock");
        std::fs::write(&lock, b"").unwrap();
        let look = std::fs::File::open(&lock).unwrap();
        let keeper = crate::fork_tests::Keeper::fork();
        let held = lock_held_on(look);
        let free = crate::fork_tests::free(&lock);
        drop(keeper);
        assert!(!held, "a free brain lock read as held");
        assert!(free, "the look left the brain lock held");
    }
}

#[cfg(test)]
#[path = "chief_brains_brain_environment_tests.rs"]
mod brain_environment_tests;
