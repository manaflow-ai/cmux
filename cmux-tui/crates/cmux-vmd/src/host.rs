//! VM lifecycle on one host: images, machines, snapshots, forks, and their files on disk.
//!
//! Layout under the root (default `/var/lib/cmux-vmd`):
//!
//! ```text
//! images/<name>/{vmlinux, rootfs.ext4, boot_args?}
//! machines/<id>/{api.sock, v.sock, rootfs.ext4, console.log, meta.json}
//! snapshots/<id>/{vmstate, mem, rootfs.ext4, meta.json}
//! ```
//!
//! Firecracker runs in each machine's directory (inside its network namespace), so the drive and
//! vsock paths baked into a snapshot are relative and every fork opens its own copies. Disks are
//! copied with `cp --reflink=auto`: instant on XFS or btrfs, a full copy elsewhere. Each
//! Firecracker is its own process group and its pid sits in `meta.json`, so a restarted daemon
//! reattaches to running VMs.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use anyhow::{Context, anyhow};
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as B64;
use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::health::{self, ExecFacts, Lost, LostReason, Symptom};
use crate::net::{self, Egress, Slot};
mod capacity;
use crate::proto::{GuestHealth, GuestRequest, GuestResponse};
use crate::{cmd, console, fc, vsock};
use capacity::contract_capacity;

#[derive(Debug)]
pub enum VmdError {
    MachineNotFound,
    SnapshotNotFound,
    InvalidState {
        operation: &'static str,
        state: &'static str,
    },
    InvalidInput(String),
    /// No room for this machine: network slots or the memory budget are spent.
    HostFull(String),
    /// The work machine ran out of memory, filled its disk, stopped answering or crashed. The
    /// message says which and how to get a new one; the caller (the agent) is unaffected.
    WorkMachineLost(Box<Lost>),
    Backend(anyhow::Error),
}

impl std::fmt::Display for VmdError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::MachineNotFound => write!(f, "machine not found"),
            Self::SnapshotNotFound => write!(f, "snapshot not found"),
            Self::InvalidState { operation, state } => {
                write!(f, "cannot {operation} a {state} machine")
            }
            Self::InvalidInput(m) => write!(f, "invalid input: {m}"),
            Self::HostFull(m) => write!(f, "host full: {m}"),
            Self::WorkMachineLost(l) => write!(f, "{}", l.message),
            Self::Backend(e) => write!(f, "{e:#}"),
        }
    }
}

impl From<anyhow::Error> for VmdError {
    fn from(e: anyhow::Error) -> Self {
        Self::Backend(e)
    }
}

impl From<std::io::Error> for VmdError {
    fn from(e: std::io::Error) -> Self {
        Self::Backend(e.into())
    }
}

pub type Result<T, E = VmdError> = std::result::Result<T, E>;

#[derive(Debug, Clone)]
pub struct Config {
    pub root: PathBuf,
    pub firecracker: PathBuf,
    pub default_image: String,
    pub default_vcpus: u8,
    pub default_mem_mib: u32,
    pub boot_timeout: Duration,
    pub dns: String,
    pub ipv6: bool,
    /// Network slots kept built (egress none) ahead of demand, so a create, restore or fork
    /// only points its egress chain: building one costs a few hundred ms of `ip` and `nft`.
    pub warm_slots: usize,
    /// Guest memory the host may hand out, summed over machines (0: total RAM less 2 GiB).
    /// Forks share their snapshot's pages until they write, so this budget is conservative.
    pub max_mem_mib: u64,
    /// Every pause writes the machine's memory to disk and ends its Firecracker, so a paused
    /// machine holds no RAM (resume then restores from disk). Off: a pause keeps the VM in RAM
    /// and only a full host writes paused machines out (`evict_paused`).
    pub pause_to_disk: bool,
    /// When a create or fork finds the memory budget spent, write the longest-paused in-memory
    /// machines to disk until it fits, instead of refusing with host_full.
    pub evict_paused: bool,
    /// Pause a running machine after this many seconds with no guest call in flight or finished
    /// (exec, file read or write) and no create, fork or resume; 0 is off. A machine's own
    /// `cmux.vmd/idle-pause-seconds` label overrides it. The next guest call resumes it
    /// ([`Host::guest`]), so an agent's machine sleeps between its tool calls and wakes on the next.
    /// Only a caller that drives the guest through this API should opt in: work the guest starts
    /// on its own (a background build, a model stream it holds) does not count as activity.
    pub idle_pause_seconds: u64,
    /// While a guest call is in flight, how often the host checks the machine's Firecracker is
    /// alive and pings its guest agent; a dead Firecracker or `watchdog_strikes` unanswered pings
    /// in a row end the call with `work_machine_lost` instead of letting it hang to its timeout.
    pub watchdog_interval: Duration,
    pub watchdog_ping_timeout: Duration,
    pub watchdog_strikes: u32,
    /// File contents and exec output cross the vsock as raw bytes after the frame instead of
    /// base64 inside JSON ([`crate::proto`], "Raw bodies"). A guest from before raw bodies still
    /// answers: it ignores the ask and replies in base64, and a raw write it refuses is resent
    /// as base64. Off by default (`--raw-guest-io` turns it on).
    pub raw_guest_io: bool,
}

impl Default for Config {
    fn default() -> Self {
        Self {
            root: PathBuf::from("/var/lib/cmux-vmd"),
            firecracker: PathBuf::from("/usr/local/bin/firecracker"),
            default_image: "default".into(),
            default_vcpus: 2,
            default_mem_mib: 1024,
            boot_timeout: Duration::from_secs(30),
            dns: "1.1.1.1".into(),
            ipv6: true,
            warm_slots: 8,
            max_mem_mib: 0,
            pause_to_disk: false,
            evict_paused: true,
            idle_pause_seconds: 0,
            watchdog_interval: health::WATCHDOG_INTERVAL,
            watchdog_ping_timeout: health::WATCHDOG_PING_TIMEOUT,
            watchdog_strikes: health::WATCHDOG_STRIKES,
            raw_guest_io: false,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RunState {
    Running,
    Paused,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MachineMeta {
    pub id: String,
    pub name: String,
    pub image: String,
    pub vcpus: u8,
    pub mem_mib: u32,
    #[serde(default)]
    pub labels: BTreeMap<String, String>,
    #[serde(default)]
    pub egress: Egress,
    pub slot: u16,
    pub pid: u32,
    pub state: RunState,
    #[serde(default)]
    pub from_snapshot: Option<String>,
    pub created_unix_ms: u64,
    /// Paused with its memory and device state written to `pause/` in its directory and its
    /// Firecracker gone (`pid` 0): it holds disk, no RAM, and no share of the memory budget. A
    /// resume restores it from there. Only ever true while `state` is paused.
    #[serde(default)]
    pub on_disk: bool,
    /// When `state` last changed (create, pause, resume), ms since the Unix epoch; 0 in a
    /// `meta.json` from before the field. The longest-paused machines are written out first.
    #[serde(default)]
    pub state_since_ms: u64,
    /// Set once the machine is lost (out of memory, disk full, wedged, crashed): every later guest
    /// call fails at once with this, and `POST /v1/machines/{id}/replace` gives a new machine.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lost: Option<Lost>,
}

/// Memory the budget counts for `machines`: every machine but those paused on disk.
fn resident_mib<'a>(machines: impl IntoIterator<Item = &'a MachineMeta>) -> u64 {
    machines.into_iter().filter(|m| !m.on_disk).map(|m| u64::from(m.mem_mib)).sum()
}

/// The machine a full host writes out first: paused in memory, paused longest (ties: oldest).
fn eviction_candidate<'a>(machines: impl IntoIterator<Item = &'a MachineMeta>) -> Option<String> {
    machines
        .into_iter()
        .filter(|m| m.state == RunState::Paused && !m.on_disk)
        .min_by_key(|m| (m.state_since_ms, m.created_unix_ms))
        .map(|m| m.id.clone())
}

/// Where a machine's on-disk pause lives, and the directory the next one is written to first.
const PAUSE_DIR: &str = "pause";
const PAUSE_NEXT_DIR: &str = "pause.next";

mod drain;

/// How long a machine restored from disk has for its guest agent to answer.
const DISK_RESUME_READY: Duration = Duration::from_secs(10);
/// How long a guest call whose connection broke waits for its VM to finish dying (see
/// `Host::broken_call`).
const BROKEN_CALL_GRACE: Duration = Duration::from_secs(3);

/// What a daemon that starts finds in one machine directory.
#[derive(Debug, PartialEq, Eq)]
enum Found {
    /// Its Firecracker still serves it: keep it.
    Running,
    /// Paused on disk with its state intact: keep it; it needs no process.
    OnDisk,
    /// Neither: its Firecracker died while the daemon was away.
    Dead,
}

fn classify(meta: &MachineMeta, live_pid: Option<u32>, pause_dir: &Path) -> Found {
    if meta.on_disk {
        if pause_dir.join("vmstate").is_file() && pause_dir.join("mem").is_file() {
            return Found::OnDisk;
        }
        return Found::Dead;
    }
    if live_pid == Some(meta.pid) { Found::Running } else { Found::Dead }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SnapshotMeta {
    pub id: String,
    pub source_machine: String,
    pub image: String,
    pub vcpus: u8,
    pub mem_mib: u32,
    #[serde(default)]
    pub egress: Egress,
    pub created_unix_ms: u64,
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct CreateRequest {
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub image: Option<String>,
    #[serde(default)]
    pub vcpus: Option<u8>,
    #[serde(default)]
    pub mem_mib: Option<u32>,
    #[serde(default)]
    pub labels: BTreeMap<String, String>,
    #[serde(default)]
    pub egress: Option<Egress>,
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct ExecRequest {
    pub program: String,
    #[serde(default)]
    pub args: Vec<String>,
    #[serde(default)]
    pub env: BTreeMap<String, String>,
    #[serde(default)]
    pub cwd: Option<String>,
    /// base64
    #[serde(default)]
    pub stdin: String,
    #[serde(default)]
    pub timeout_ms: u64,
}

#[derive(Default)]
struct State {
    machines: HashMap<String, MachineMeta>,
    snapshots: HashMap<String, SnapshotMeta>,
    slots: BTreeSet<u16>,
    locks: HashMap<String, Arc<tokio::sync::Mutex<()>>>,
    /// Firecracker pids this daemon started and has not reaped.
    children: BTreeSet<u32>,
    /// Built slots no machine holds yet (each also in `slots`).
    warm: Vec<u16>,
    /// Memory held by creates and forks still on their way up.
    reserved_mib: u64,
    /// Creates and forks still on their way up (each holds a [`Reservation`]): the starts in flight that
    /// placement counts (`machines.starting`, place.rs `starts_in_flight`).
    starting: u32,
    /// When each machine last ran a guest call, was made or was resumed (idle pause reads it).
    last_active: HashMap<String, Instant>,
    /// Guest calls in flight per machine; idle pause never pauses a machine with one.
    inflight: HashMap<String, u32>,
}

/// The label that sets one machine's idle-pause window in seconds (0 or unparseable: the host's).
pub const IDLE_PAUSE_LABEL: &str = "cmux.vmd/idle-pause-seconds";

/// How often the idle-pause sweep looks.
const IDLE_SWEEP: Duration = Duration::from_secs(1);
/// How often each console.log is cut back under [`console::MAX`]; a serial console writes far
/// less than that cap in this time.
const CONSOLE_SWEEP: Duration = Duration::from_millis(500);

/// One guest call counted in flight until it drops, then the machine's activity time.
struct InFlight<'a> {
    host: &'a Host,
    id: String,
}

impl Drop for InFlight<'_> {
    fn drop(&mut self) {
        self.host.end_call(&self.id);
    }
}

/// A machine kept awake (counted busy, so no idle pause) until this drops, then its activity
/// time: a forwarded connection holds one while it is open.
pub struct Awake {
    host: Arc<Host>,
    id: String,
}

impl Drop for Awake {
    fn drop(&mut self) {
        self.host.end_call(&self.id);
    }
}

/// Memory a create or fork holds against the budget until it returns.
struct Reservation<'a> {
    host: &'a Host,
    mib: u64,
}

impl Drop for Reservation<'_> {
    fn drop(&mut self) {
        let mut st = self.host.lock_state();
        st.reserved_mib = st.reserved_mib.saturating_sub(self.mib);
        st.starting = st.starting.saturating_sub(1);
    }
}

/// Bytes free to an unprivileged writer on the filesystem holding `path`, or None.
fn disk_free_bytes(path: &Path) -> Option<u64> {
    use std::os::unix::ffi::OsStrExt as _;
    let c = std::ffi::CString::new(path.as_os_str().as_bytes()).ok()?;
    // SAFETY: an all-zero statvfs is a valid out value for statvfs(3) to fill.
    let mut s: libc::statvfs = unsafe { std::mem::zeroed() };
    // SAFETY: `c` is a NUL-terminated path and `s` a valid out pointer for the call's length.
    if unsafe { libc::statvfs(c.as_ptr(), &raw mut s) } != 0 {
        return None;
    }
    #[allow(clippy::useless_conversion, reason = "the field types differ by target")]
    Some(u64::from(s.f_bavail).saturating_mul(u64::from(s.f_frsize)))
}

/// Total RAM in MiB from `/proc/meminfo`, or None when unreadable.
fn mem_total_mib() -> Option<u64> {
    let info = std::fs::read_to_string("/proc/meminfo").ok()?;
    let kb: u64 = info
        .lines()
        .find_map(|l| l.strip_prefix("MemTotal:"))?
        .trim()
        .trim_end_matches("kB")
        .trim()
        .parse()
        .ok()?;
    Some(kb / 1024)
}

pub struct Host {
    cfg: Config,
    state: Mutex<State>,
    /// Owns the reaper task.
    scope: cmux_scope::Scope,
    /// Wakes the warm-slot filler after a slot is taken.
    warm_wanted: Arc<tokio::sync::Notify>,
}

fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0)
}

/// How long [`sync_clock`] waits for the guest agent.
const CLOCK_SYNC_TIMEOUT: Duration = Duration::from_secs(2);

/// Steps a just-resumed guest's clock to the host's over its agent ([`vsock::set_clock`]).
/// kvmclock stops while a VM is paused or saved, so without this a restored guest reads the
/// time it was snapshotted at until something sets it, and cmux-host (which re-reads its
/// identity on the clock-set wake that step fires) waits that long to bind. Best effort: an
/// older agent without the op, or one that does not answer in time, leaves the machine running
/// and is reported in the timings as `{"error": ..}`; `{"stepped_ms": ..}` otherwise.
async fn sync_clock(vsock_uds: &Path) -> serde_json::Value {
    let t = Instant::now();
    match vsock::set_clock(vsock_uds, CLOCK_SYNC_TIMEOUT).await {
        Ok(stepped_ns) => json!({"stepped_ms": stepped_ns / 1_000_000, "sync_ms": ms(t)}),
        Err(e) => {
            eprintln!("cmux-vmd: guest clock not set after resume: {e:#}");
            json!({"error": format!("{e:#}")})
        }
    }
}

fn ms(since: Instant) -> f64 {
    (since.elapsed().as_secs_f64() * 10_000.0).round() / 10.0
}

fn valid_name(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 64
        && s.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_' || c == '.')
        && !s.starts_with('.')
}

fn new_id(prefix: &str) -> String {
    let hex: String = uuid::Uuid::new_v4().simple().to_string().chars().take(12).collect();
    format!("{prefix}-{hex}")
}

/// Firecracker's metadata service on eth0 at 169.254.169.254, token
/// sessions (V2) with the EC2 header names, which is what cmux-host's
/// metadata read sends (`PUT latest/api/token`, then
/// `GET latest/meta-data/instance-id`). Without it a guest has no
/// instance id and cmux-host never starts its Cloud role, so it never binds.
fn mmds_config() -> serde_json::Value {
    json!({"version": "V2", "network_interfaces": ["eth0"], "imds_compat": true})
}

/// The metadata one machine sees: its own id as the instance id.
fn mmds_data(id: &str) -> serde_json::Value {
    json!({"latest": {"meta-data": {"instance-id": id}}})
}

async fn write_json<T: Serialize>(path: &Path, value: &T) -> Result<()> {
    let tmp = path.with_extension("json.tmp");
    tokio::fs::write(&tmp, serde_json::to_vec_pretty(value).map_err(anyhow::Error::from)?).await?;
    tokio::fs::rename(&tmp, path).await?;
    Ok(())
}

async fn copy_disk(src: &Path, dst: &Path) -> Result<()> {
    let mut c = cmux_process::Command::new("cp");
    c.args(["--reflink=auto", "--sparse=always"]).arg(src).arg(dst);
    let out = cmd::output(c, None).await?;
    if !out.status.success() {
        return Err(anyhow!(
            "copy {} -> {}: {}",
            src.display(),
            dst.display(),
            String::from_utf8_lossy(&out.stderr).trim()
        )
        .into());
    }
    Ok(())
}

impl Host {
    /// Open the root, set up host networking, and reattach to VMs a previous daemon left running.
    pub async fn open(mut cfg: Config) -> anyhow::Result<Arc<Self>> {
        if cfg.max_mem_mib == 0 {
            cfg.max_mem_mib = mem_total_mib().unwrap_or(4096).saturating_sub(2048).max(512);
        }
        for d in ["images", "machines", "snapshots"] {
            tokio::fs::create_dir_all(cfg.root.join(d)).await?;
        }
        net::init_host(cfg.ipv6).await?;
        let host = Arc::new(Self {
            cfg,
            state: Mutex::new(State::default()),
            scope: cmux_scope::Scope::new("cmux-vmd host"),
            warm_wanted: Arc::new(tokio::sync::Notify::new()),
        });
        host.reattach().await?;
        let mut sigchld = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::child())?;
        let weak = Arc::downgrade(&host);
        host.scope.spawn_until_cancelled("reap-firecracker", async move {
            while sigchld.recv().await.is_some() {
                let Some(host) = weak.upgrade() else { return };
                host.reap_children();
            }
        });
        let weak = Arc::downgrade(&host);
        let wanted = Arc::clone(&host.warm_wanted);
        host.scope.spawn_until_cancelled("warm-slots", async move {
            loop {
                let Some(host) = weak.upgrade() else { return };
                host.fill_warm().await;
                drop(host);
                wanted.notified().await;
            }
        });
        let weak = Arc::downgrade(&host);
        host.scope.spawn_until_cancelled("idle-pause", async move {
            let mut tick = tokio::time::interval(IDLE_SWEEP);
            tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
            loop {
                tick.tick().await;
                let Some(host) = weak.upgrade() else { return };
                host.pause_idle(Instant::now()).await;
            }
        });
        let weak = Arc::downgrade(&host);
        host.scope.spawn_until_cancelled("console-cap", async move {
            let mut tick = tokio::time::interval(CONSOLE_SWEEP);
            tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
            loop {
                tick.tick().await;
                let Some(host) = weak.upgrade() else { return };
                let logs: Vec<PathBuf> = {
                    let ids: Vec<String> = host.lock_state().machines.keys().cloned().collect();
                    ids.iter().map(|id| host.machine_dir(id).join("console.log")).collect()
                };
                drop(host);
                let _ = tokio::task::spawn_blocking(move || {
                    for log in logs {
                        if let Err(e) = console::trim(&log, console::MAX, console::KEEP) {
                            eprintln!("cmux-vmd: capping {} failed: {e}", log.display());
                        }
                    }
                })
                .await;
            }
        });
        Ok(host)
    }

    /// Build slots until `warm_slots` wait ready. A failure stops this round; the next take
    /// retries.
    async fn fill_warm(&self) {
        while self.lock_state().warm.len() < self.cfg.warm_slots {
            let Ok(n) = self.alloc_slot() else { return };
            let slot = Slot { n };
            if let Err(e) = net::setup(&slot, &Egress::None).await {
                eprintln!("cmux-vmd: building warm slot {n} failed: {e:#}");
                self.free_slot(n);
                return;
            }
            self.lock_state().warm.push(n);
        }
    }

    pub fn config(&self) -> &Config {
        &self.cfg
    }

    async fn reattach(&self) -> anyhow::Result<()> {
        let mut dirs = tokio::fs::read_dir(self.cfg.root.join("snapshots")).await?;
        while let Some(e) = dirs.next_entry().await? {
            if let Ok(b) = tokio::fs::read(e.path().join("meta.json")).await
                && let Ok(meta) = serde_json::from_slice::<SnapshotMeta>(&b)
            {
                self.lock_state().snapshots.insert(meta.id.clone(), meta);
            }
        }
        let mut dirs = tokio::fs::read_dir(self.cfg.root.join("machines")).await?;
        while let Some(e) = dirs.next_entry().await? {
            let meta = match tokio::fs::read(e.path().join("meta.json")).await {
                Ok(b) => serde_json::from_slice::<MachineMeta>(&b).ok(),
                Err(_) => None,
            };
            let found = match &meta {
                Some(m) => Some(classify(
                    m,
                    cmd::firecracker_pid(&e.path()).await,
                    &e.path().join(PAUSE_DIR),
                )),
                None => None,
            };
            match (meta, found) {
                (Some(meta), Some(Found::Running)) => {
                    net::apply_egress(&Slot { n: meta.slot }, &meta.egress).await?;
                    let mut st = self.lock_state();
                    st.slots.insert(meta.slot);
                    st.machines.insert(meta.id.clone(), meta);
                }
                (Some(meta), Some(Found::OnDisk)) => {
                    // Its namespace is gone after a host reboot; `setup` clears and rebuilds
                    // a slot, so only a missing one pays for it.
                    let slot = Slot { n: meta.slot };
                    if Path::new("/run/netns").join(slot.netns()).exists() {
                        net::apply_egress(&slot, &meta.egress).await?;
                    } else {
                        net::setup(&slot, &meta.egress).await?;
                    }
                    let mut st = self.lock_state();
                    st.slots.insert(meta.slot);
                    st.machines.insert(meta.id.clone(), meta);
                }
                (Some(meta), _) => {
                    eprintln!(
                        "cmux-vmd: machine {} died while the daemon was away; removing it",
                        meta.id
                    );
                    let _ = net::teardown(&Slot { n: meta.slot }).await;
                    let _ = tokio::fs::remove_dir_all(e.path()).await;
                }
                (None, _) => {}
            }
        }
        Ok(())
    }

    /// Reap Firecrackers that exited on their own (a guest that powered off or crashed).
    fn reap_children(&self) {
        let mut st = self.lock_state();
        let exited: Vec<u32> = st.children.iter().copied().filter(|p| cmd::reap(*p)).collect();
        for pid in exited {
            st.children.remove(&pid);
            let root = self.cfg.root.clone();
            let Some(m) = st.machines.values_mut().find(|m| m.pid == pid) else { continue };
            eprintln!("cmux-vmd: firecracker {pid} of machine {} exited", m.id);
            // A running machine whose VM ended on its own is lost: say why from its console.
            if m.state == RunState::Running && m.lost.is_none() {
                let dir = root.join("machines").join(&m.id);
                let console = tail(&dir.join("console.log"), 16 * 1024);
                let lost = Lost::new(&m.id, Symptom::ProcessGone, &console, None, now_ms());
                eprintln!(
                    "cmux-vmd: machine {} lost ({}): {}",
                    m.id,
                    lost.reason.as_str(),
                    lost.message
                );
                m.lost = Some(lost);
                if let Ok(b) = serde_json::to_vec_pretty(&*m) {
                    let tmp = dir.join("meta.json.tmp");
                    let _ = std::fs::write(&tmp, b)
                        .and_then(|()| std::fs::rename(&tmp, dir.join("meta.json")));
                }
            }
        }
    }

    fn lock_state(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|p| p.into_inner())
    }

    fn machine_lock(&self, id: &str) -> Arc<tokio::sync::Mutex<()>> {
        self.lock_state().locks.entry(id.to_owned()).or_default().clone()
    }

    fn machine(&self, id: &str) -> Result<MachineMeta> {
        self.lock_state().machines.get(id).cloned().ok_or(VmdError::MachineNotFound)
    }

    fn machine_dir(&self, id: &str) -> PathBuf {
        self.cfg.root.join("machines").join(id)
    }

    fn snapshot_dir(&self, id: &str) -> PathBuf {
        self.cfg.root.join("snapshots").join(id)
    }

    fn alloc_slot(&self) -> Result<u16> {
        let mut st = self.lock_state();
        let n = (0..=net::MAX_SLOT)
            .find(|n| !st.slots.contains(n))
            .ok_or_else(|| VmdError::HostFull("no free network slots".into()))?;
        st.slots.insert(n);
        Ok(n)
    }

    fn free_slot(&self, n: u16) {
        self.lock_state().slots.remove(&n);
    }

    pub fn list(&self) -> Vec<MachineMeta> {
        let mut v: Vec<_> = self.lock_state().machines.values().cloned().collect();
        v.sort_by_key(|m| m.created_unix_ms);
        v
    }

    pub fn get(&self, id: &str) -> Result<MachineMeta> {
        self.machine(id)
    }

    pub fn snapshot_meta(&self, sid: &str) -> Option<SnapshotMeta> {
        self.lock_state().snapshots.get(sid).cloned()
    }

    /// Size of a machine's disk file in bytes.
    pub fn disk_bytes(&self, id: &str) -> u64 {
        std::fs::metadata(self.machine_dir(id).join("rootfs.ext4")).map(|m| m.len()).unwrap_or(0)
    }

    /// Hold `mem_mib` against the budget, or refuse with HostFull.
    fn reserve(&self, mem_mib: u32) -> Result<Reservation<'_>> {
        let mib = u64::from(mem_mib);
        let mut st = self.lock_state();
        let used: u64 = resident_mib(st.machines.values()) + st.reserved_mib;
        if used + mib > self.cfg.max_mem_mib {
            return Err(VmdError::HostFull(format!(
                "{mib} MiB asked, {used} of {} MiB in use",
                self.cfg.max_mem_mib
            )));
        }
        st.reserved_mib += mib;
        st.starting += 1;
        Ok(Reservation { host: self, mib })
    }

    /// [`Self::reserve`], but a full host first writes its longest-paused in-memory machines to
    /// disk (`evict_paused`), one at a time, until the request fits or none is left.
    async fn reserve_evicting(&self, mem_mib: u32) -> Result<Reservation<'_>> {
        self.refuse_if_draining()?;
        loop {
            let full = match self.reserve(mem_mib) {
                Err(VmdError::HostFull(msg)) if self.cfg.evict_paused => msg,
                other => return other,
            };
            let Some(victim) = eviction_candidate(self.lock_state().machines.values()) else {
                return Err(VmdError::HostFull(full));
            };
            let lock = self.machine_lock(&victim);
            let _g = lock.lock().await;
            // It may have been resumed, written out or deleted while we waited for its lock.
            let Ok(m) = self.machine(&victim) else { continue };
            if m.state != RunState::Paused || m.on_disk {
                continue;
            }
            if let Err(e) = self.write_out(&victim, &m).await {
                return Err(VmdError::HostFull(format!(
                    "{full}; writing paused machine {victim} to disk failed: {e}"
                )));
            }
        }
    }

    /// What this host has left, for placement: memory budget, machines by state, slots, disk.
    pub fn capacity(&self) -> serde_json::Value {
        let st = self.lock_state();
        let resident = resident_mib(st.machines.values());
        let count = |f: fn(&MachineMeta) -> bool| st.machines.values().filter(|m| f(m)).count();
        let slots_total = usize::from(net::MAX_SLOT) + 1;
        json!({
            "mem_mib": {
                "budget": self.cfg.max_mem_mib,
                "resident": resident,
                "reserved": st.reserved_mib,
                "free": self.cfg.max_mem_mib.saturating_sub(resident + st.reserved_mib),
            },
            "machines": {
                "running": count(|m| m.state == RunState::Running),
                "paused_in_memory": count(|m| m.state == RunState::Paused && !m.on_disk),
                "paused_on_disk": count(|m| m.on_disk),
                "starting": st.starting,
            },
            "slots": {"total": slots_total, "used": st.slots.len(), "warm": st.warm.len()},
            "disk_free_bytes": disk_free_bytes(&self.cfg.root),
            "pause_to_disk": self.cfg.pause_to_disk,
            "evict_paused": self.cfg.evict_paused,
            "raw_guest_io": self.cfg.raw_guest_io,
            "draining": self.draining(),
        })
    }

    /// The own-host contract's capacity view ([`contract_capacity`]).
    pub fn contract_capacity(&self) -> serde_json::Value {
        let st = self.lock_state();
        let threads = std::thread::available_parallelism().map_or(1, |n| n.get() as u64);
        self.drained_if_draining(contract_capacity(
            st.machines.values(),
            self.cfg.max_mem_mib,
            st.reserved_mib,
            self.cfg.evict_paused,
            threads,
            self.cfg.default_mem_mib,
            u64::from(net::MAX_SLOT) + 1,
        ))
    }

    pub fn snapshots(&self) -> Vec<SnapshotMeta> {
        let mut v: Vec<_> = self.lock_state().snapshots.values().cloned().collect();
        v.sort_by_key(|s| s.created_unix_ms);
        v
    }

    /// Start Firecracker for machine `id` inside `slot`'s namespace; returns its pid once the API
    /// socket is up.
    async fn spawn_firecracker(&self, dir: &Path, slot: &Slot) -> Result<u32> {
        let log = console::open(&dir.join("console.log"))?;
        let mut c = cmux_process::Command::new("ip");
        c.args(["netns", "exec", &slot.netns()])
            .arg(&self.cfg.firecracker)
            .args(["--api-sock", "api.sock", "--level", "Warning"])
            .current_dir(dir)
            .stdin(cmux_process::Stdio::null())
            .stdout(log.try_clone()?)
            .stderr(log)
            .process_group(0);
        // Until its API socket is up the handle owns it: an early return drops (ends) it.
        let mut child = c.spawn().context("spawn firecracker")?;
        let pid = child.id();
        let sock = dir.join("api.sock");
        let start = Instant::now();
        while !sock.exists() {
            if start.elapsed() > Duration::from_secs(5) {
                return Err(anyhow!("firecracker made no API socket in 5 s").into());
            }
            tokio::time::sleep(Duration::from_millis(1)).await;
        }
        child.detach(
            "a microVM outlives a daemon restart; its API socket's peer pid finds it again",
        );
        self.lock_state().children.insert(pid);
        Ok(pid)
    }

    /// Prepare a machine directory and network slot; on error, undo both.
    async fn prepare(&self, id: &str, egress: &Egress) -> Result<(PathBuf, Slot)> {
        let dir = self.machine_dir(id);
        tokio::fs::create_dir_all(&dir).await?;
        let warm = self.lock_state().warm.pop();
        self.warm_wanted.notify_one();
        let (slot, built) = match warm {
            // A warm slot already drops everything; only another policy needs its chain set.
            Some(n) if matches!(egress, Egress::None) => (Slot { n }, Ok(())),
            Some(n) => {
                let slot = Slot { n };
                let built = net::apply_egress(&slot, egress).await;
                (slot, built)
            }
            None => match self.alloc_slot() {
                Ok(n) => {
                    let slot = Slot { n };
                    let built = net::setup(&slot, egress).await;
                    (slot, built)
                }
                Err(e) => {
                    let _ = tokio::fs::remove_dir_all(&dir).await;
                    return Err(e);
                }
            },
        };
        match built {
            Ok(()) => Ok((dir, slot)),
            Err(e) => {
                let _ = net::teardown(&slot).await;
                self.free_slot(slot.n);
                let _ = tokio::fs::remove_dir_all(&dir).await;
                Err(e.into())
            }
        }
    }

    async fn abandon(&self, dir: &Path, slot: &Slot, pid: Option<u32>) {
        if let Some(pid) = pid {
            cmd::kill_firecracker(dir, pid).await;
            self.lock_state().children.remove(&pid);
        }
        let _ = net::teardown(slot).await;
        self.free_slot(slot.n);
        let _ = tokio::fs::remove_dir_all(dir).await;
    }

    /// Cold-boot a machine from an image. Timing: `boot_ms` runs from the first API call to the
    /// guest agent's first answer.
    pub async fn create(&self, req: CreateRequest) -> Result<(MachineMeta, serde_json::Value)> {
        let image = req.image.clone().unwrap_or_else(|| self.cfg.default_image.clone());
        if !valid_name(&image) {
            return Err(VmdError::InvalidInput(format!("bad image name {image:?}")));
        }
        let egress = req.egress.clone().unwrap_or_default();
        egress.validate().map_err(|e| VmdError::InvalidInput(format!("{e:#}")))?;
        let image_dir = self.cfg.root.join("images").join(&image);
        if !image_dir.join("vmlinux").exists() || !image_dir.join("rootfs.ext4").exists() {
            return Err(VmdError::InvalidInput(format!("image {image:?} is not installed")));
        }
        let vcpus = req.vcpus.unwrap_or(self.cfg.default_vcpus).clamp(1, 32);
        let mem_mib = req.mem_mib.unwrap_or(self.cfg.default_mem_mib).clamp(128, 256 * 1024);
        let _held = self.reserve_evicting(mem_mib).await?;
        let id = new_id("vm");
        let t_all = Instant::now();
        let (dir, slot) = self.prepare(&id, &egress).await?;
        let net_ms = ms(t_all);
        let t = Instant::now();
        if let Err(e) = copy_disk(&image_dir.join("rootfs.ext4"), &dir.join("rootfs.ext4")).await {
            self.abandon(&dir, &slot, None).await;
            return Err(e);
        }
        let disk_ms = ms(t);
        let pid = match self.spawn_firecracker(&dir, &slot).await {
            Ok(p) => p,
            Err(e) => {
                self.abandon(&dir, &slot, None).await;
                return Err(e);
            }
        };
        let extra =
            tokio::fs::read_to_string(image_dir.join("boot_args")).await.unwrap_or_default();
        let boot_args = format!(
            "console=ttyS0 reboot=k panic=1 pci=off quiet {} {}",
            net::guest_boot_args(&self.cfg.dns),
            extra.trim()
        );
        let t = Instant::now();
        let api = dir.join("api.sock");
        let booted = async {
            fc::call(&api, "PUT", "/boot-source", Some(&json!({
                "kernel_image_path": image_dir.join("vmlinux"), "boot_args": boot_args.trim(),
            }))).await?;
            fc::call(&api, "PUT", "/drives/rootfs", Some(&json!({
                "drive_id": "rootfs", "path_on_host": "rootfs.ext4", "is_root_device": true, "is_read_only": false,
            }))).await?;
            fc::call(&api, "PUT", "/machine-config", Some(&json!({"vcpu_count": vcpus, "mem_size_mib": mem_mib}))).await?;
            fc::call(&api, "PUT", "/network-interfaces/eth0", Some(&json!({"iface_id": "eth0", "host_dev_name": "tap0"}))).await?;
            fc::call(&api, "PUT", "/vsock", Some(&json!({"guest_cid": 3, "uds_path": "v.sock"}))).await?;
            fc::call(&api, "PUT", "/mmds/config", Some(&mmds_config())).await?;
            fc::call(&api, "PUT", "/mmds", Some(&mmds_data(&id))).await?;
            fc::call(&api, "PUT", "/actions", Some(&json!({"action_type": "InstanceStart"}))).await?;
            vsock::wait_ready(&dir.join("v.sock"), self.cfg.boot_timeout).await
        }
        .await;
        let uptime_ms = match booted {
            Ok(u) => u,
            Err(e) => {
                let console = tail(&dir.join("console.log"), 2000);
                self.abandon(&dir, &slot, Some(pid)).await;
                return Err(e.context(format!("boot failed; console tail:\n{console}")).into());
            }
        };
        let boot_ms = ms(t);
        let name = if req.name.is_empty() { id.clone() } else { req.name.clone() };
        let meta = MachineMeta {
            id: id.clone(),
            name,
            image,
            vcpus,
            mem_mib,
            labels: req.labels,
            egress,
            slot: slot.n,
            pid,
            state: RunState::Running,
            from_snapshot: None,
            created_unix_ms: now_ms(),
            on_disk: false,
            state_since_ms: now_ms(),
            lost: None,
        };
        write_json(&dir.join("meta.json"), &meta).await?;
        self.lock_state().machines.insert(id, meta.clone());
        let timing = json!({"net_ms": net_ms, "disk_ms": disk_ms, "boot_ms": boot_ms, "guest_uptime_ms": uptime_ms, "total_ms": ms(t_all)});
        Ok((meta, timing))
    }

    async fn set_state(&self, id: &str, state: RunState) -> Result<()> {
        let meta = {
            let mut st = self.lock_state();
            let m = st.machines.get_mut(id).ok_or(VmdError::MachineNotFound)?;
            m.state = state;
            m.state_since_ms = now_ms();
            m.clone()
        };
        write_json(&self.machine_dir(id).join("meta.json"), &meta).await
    }

    /// Pause with the host's default: in memory, or to disk when `pause_to_disk` is set.
    pub async fn pause(&self, id: &str) -> Result<serde_json::Value> {
        self.pause_to(id, self.cfg.pause_to_disk).await
    }

    /// Pause a machine. `to_disk` also writes it out (full snapshot into its own directory, then
    /// Firecracker exits), so it holds no RAM and survives a host reboot; a machine already paused
    /// in memory can be written out this way too.
    pub async fn pause_to(&self, id: &str, to_disk: bool) -> Result<serde_json::Value> {
        let lock = self.machine_lock(id);
        let _g = lock.lock().await;
        let m = self.machine(id)?;
        if m.state == RunState::Paused && (m.on_disk || !to_disk) {
            return Err(VmdError::InvalidState { operation: "pause", state: "paused" });
        }
        if to_disk {
            return self.write_out(id, &m).await;
        }
        self.pause_locked(id).await
    }

    /// Pause a running machine; the caller holds its machine lock.
    async fn pause_locked(&self, id: &str) -> Result<serde_json::Value> {
        let t = Instant::now();
        fc::call(
            &self.machine_dir(id).join("api.sock"),
            "PATCH",
            "/vm",
            Some(&json!({"state": "Paused"})),
        )
        .await?;
        let pause_ms = ms(t);
        self.set_state(id, RunState::Paused).await?;
        Ok(json!({"pause_ms": pause_ms, "on_disk": false}))
    }

    /// Write machine `id` to `<dir>/pause` and stop its Firecracker. The caller holds its lock.
    /// The new snapshot lands in `pause.next` first and replaces `pause` only once complete, and
    /// Firecracker is stopped only after that, so a failure leaves the machine as it was.
    async fn write_out(&self, id: &str, m: &MachineMeta) -> Result<serde_json::Value> {
        let dir = self.machine_dir(id);
        let api = dir.join("api.sock");
        let next = dir.join(PAUSE_NEXT_DIR);
        let t = Instant::now();
        let was_running = m.state == RunState::Running;
        if was_running {
            fc::call(&api, "PATCH", "/vm", Some(&json!({"state": "Paused"}))).await?;
        }
        let pause_ms = ms(t);
        let t = Instant::now();
        let written = async {
            let _ = tokio::fs::remove_dir_all(&next).await;
            tokio::fs::create_dir_all(&next).await?;
            fc::call(&api, "PUT", "/snapshot/create", Some(&json!({
                "snapshot_type": "Full", "snapshot_path": next.join("vmstate"), "mem_file_path": next.join("mem"),
            }))).await?;
            Ok::<_, VmdError>(())
        }
        .await;
        if let Err(e) = written {
            let _ = tokio::fs::remove_dir_all(&next).await;
            if was_running {
                let _ = fc::call(&api, "PATCH", "/vm", Some(&json!({"state": "Resumed"}))).await;
            }
            return Err(e);
        }
        let write_ms = ms(t);
        cmd::kill_firecracker(&dir, m.pid).await;
        if cmd::firecracker_pid(&dir).await.is_some() {
            let _ = tokio::fs::remove_dir_all(&next).await;
            if was_running {
                let _ = fc::call(&api, "PATCH", "/vm", Some(&json!({"state": "Resumed"}))).await;
            }
            return Err(anyhow!("firecracker for {id} would not stop; left it in memory").into());
        }
        self.lock_state().children.remove(&m.pid);
        let pause = dir.join(PAUSE_DIR);
        let _ = tokio::fs::remove_dir_all(&pause).await;
        tokio::fs::rename(&next, &pause).await?;
        for s in ["api.sock", "v.sock"] {
            let _ = tokio::fs::remove_file(dir.join(s)).await;
        }
        let mem_bytes = std::fs::metadata(pause.join("mem")).map(|f| f.len()).unwrap_or(0);
        let meta = {
            let mut st = self.lock_state();
            let mm = st.machines.get_mut(id).ok_or(VmdError::MachineNotFound)?;
            mm.state = RunState::Paused;
            mm.on_disk = true;
            mm.pid = 0;
            mm.state_since_ms = now_ms();
            mm.clone()
        };
        write_json(&dir.join("meta.json"), &meta).await?;
        Ok(
            json!({"pause_ms": pause_ms, "write_ms": write_ms, "mem_bytes": mem_bytes, "on_disk": true}),
        )
    }

    pub async fn resume(&self, id: &str) -> Result<serde_json::Value> {
        let lock = self.machine_lock(id);
        let _g = lock.lock().await;
        let m = self.machine(id)?;
        if m.state == RunState::Running {
            return Err(VmdError::InvalidState { operation: "resume", state: "running" });
        }
        self.refuse_if_draining()?; // even in memory: a draining host is about to reboot
        if m.on_disk {
            return self.resume_from_disk(id, &m).await;
        }
        self.resume_locked(id).await
    }

    /// Resume a paused machine and step its clock; the caller holds its machine lock.
    async fn resume_locked(&self, id: &str) -> Result<serde_json::Value> {
        let t = Instant::now();
        fc::call(
            &self.machine_dir(id).join("api.sock"),
            "PATCH",
            "/vm",
            Some(&json!({"state": "Resumed"})),
        )
        .await?;
        let resume_ms = ms(t);
        self.set_state(id, RunState::Running).await?;
        self.lock_state().last_active.insert(id.to_owned(), Instant::now());
        let clock = sync_clock(&self.machine_dir(id).join("v.sock")).await;
        Ok(json!({"resume_ms": resume_ms, "clock": clock}))
    }

    /// Start a new Firecracker in the machine's own directory and slot and load `pause/`. On
    /// failure the machine stays paused on disk. The caller holds its lock.
    async fn resume_from_disk(&self, id: &str, m: &MachineMeta) -> Result<serde_json::Value> {
        let _held = self.reserve_evicting(m.mem_mib).await?;
        let dir = self.machine_dir(id);
        let pause = dir.join(PAUSE_DIR);
        let slot = Slot { n: m.slot };
        for s in ["api.sock", "v.sock"] {
            let _ = tokio::fs::remove_file(dir.join(s)).await;
        }
        let t = Instant::now();
        let pid = self.spawn_firecracker(&dir, &slot).await?;
        let api = dir.join("api.sock");
        let restored = async {
            fc::call(
                &api,
                "PUT",
                "/snapshot/load",
                Some(&json!({
                    "snapshot_path": pause.join("vmstate"),
                    "mem_backend": {"backend_type": "File", "backend_path": pause.join("mem")},
                    "resume_vm": false,
                })),
            )
            .await?;
            fc::call(&api, "PUT", "/mmds", Some(&mmds_data(id))).await?;
            fc::call(&api, "PATCH", "/vm", Some(&json!({"state": "Resumed"}))).await?;
            let restore_ms = ms(t);
            vsock::wait_ready(&dir.join("v.sock"), DISK_RESUME_READY)
                .await
                .context("guest agent never answered after resume from disk")?;
            Ok::<_, anyhow::Error>(restore_ms)
        }
        .await;
        let restore_ms = match restored {
            Ok(r) => r,
            Err(e) => {
                let console = tail(&dir.join("console.log"), 2000);
                cmd::kill_firecracker(&dir, pid).await;
                self.lock_state().children.remove(&pid);
                return Err(e
                    .context(format!("resume from disk failed; console tail:\n{console}"))
                    .into());
            }
        };
        let ready_ms = ms(t);
        let clock = sync_clock(&dir.join("v.sock")).await;
        let meta = {
            let mut st = self.lock_state();
            let mm = st.machines.get_mut(id).ok_or(VmdError::MachineNotFound)?;
            mm.state = RunState::Running;
            mm.on_disk = false;
            mm.pid = pid;
            mm.state_since_ms = now_ms();
            mm.clone()
        };
        write_json(&dir.join("meta.json"), &meta).await?;
        // The memory file is MAP_PRIVATE-mapped by the new Firecracker; `pause/` stays until the
        // next write-out replaces it or the machine is deleted.
        Ok(
            json!({"resume_ms": restore_ms, "ready_ms": ready_ms, "from_disk": true, "clock": clock}),
        )
    }

    /// Full snapshot: pause, write vmstate and memory, copy the disk while still paused (so it
    /// matches memory), then resume if it was running.
    pub async fn snapshot(&self, id: &str) -> Result<(SnapshotMeta, serde_json::Value)> {
        let lock = self.machine_lock(id);
        let _g = lock.lock().await;
        let m = self.machine(id)?;
        let mdir = self.machine_dir(id);
        let api = mdir.join("api.sock");
        let sid = new_id("snap");
        let sdir = self.snapshot_dir(&sid);
        tokio::fs::create_dir_all(&sdir).await?;
        let t = Instant::now();
        if m.state == RunState::Running {
            fc::call(&api, "PATCH", "/vm", Some(&json!({"state": "Paused"}))).await?;
        }
        let pause_ms = ms(t);
        let result = async {
            let t = Instant::now();
            if m.on_disk {
                // No Firecracker to ask: the pause snapshot already is one.
                let pause = mdir.join(PAUSE_DIR);
                for f in ["vmstate", "mem"] {
                    copy_disk(&pause.join(f), &sdir.join(f)).await?;
                }
            } else {
                fc::call(&api, "PUT", "/snapshot/create", Some(&json!({
                    "snapshot_type": "Full", "snapshot_path": sdir.join("vmstate"), "mem_file_path": sdir.join("mem"),
                }))).await?;
            }
            let snapshot_ms = ms(t);
            let t = Instant::now();
            copy_disk(&mdir.join("rootfs.ext4"), &sdir.join("rootfs.ext4")).await?;
            Ok::<_, VmdError>((snapshot_ms, ms(t)))
        }
        .await;
        let clock = if m.state == RunState::Running {
            fc::call(&api, "PATCH", "/vm", Some(&json!({"state": "Resumed"}))).await?;
            // The pause spanned the memory write and the disk copy.
            sync_clock(&mdir.join("v.sock")).await
        } else {
            serde_json::Value::Null
        };
        let (snapshot_ms, disk_ms) = match result {
            Ok(r) => r,
            Err(e) => {
                let _ = tokio::fs::remove_dir_all(&sdir).await;
                return Err(e);
            }
        };
        let meta = SnapshotMeta {
            id: sid.clone(),
            source_machine: id.to_owned(),
            image: m.image,
            vcpus: m.vcpus,
            mem_mib: m.mem_mib,
            egress: m.egress,
            created_unix_ms: now_ms(),
        };
        write_json(&sdir.join("meta.json"), &meta).await?;
        self.lock_state().snapshots.insert(sid, meta.clone());
        Ok((
            meta,
            json!({"pause_ms": pause_ms, "snapshot_ms": snapshot_ms, "disk_ms": disk_ms, "total_ms": ms(t), "clock": clock}),
        ))
    }

    /// A new running machine from a snapshot. Memory is mapped from the snapshot file (pages load
    /// on first touch and stay shared until written), so many forks of one snapshot are cheap.
    /// Timing: `restore_ms` is snapshot load plus resume; `ready_ms` adds the agent's first answer.
    pub async fn fork(
        &self,
        sid: &str,
        req: CreateRequest,
    ) -> Result<(MachineMeta, serde_json::Value)> {
        let snap =
            self.lock_state().snapshots.get(sid).cloned().ok_or(VmdError::SnapshotNotFound)?;
        let egress = req.egress.clone().unwrap_or_else(|| snap.egress.clone());
        egress.validate().map_err(|e| VmdError::InvalidInput(format!("{e:#}")))?;
        let _held = self.reserve_evicting(snap.mem_mib).await?;
        let sdir = self.snapshot_dir(sid);
        let id = new_id("vm");
        let t_all = Instant::now();
        let (dir, slot) = self.prepare(&id, &egress).await?;
        let net_ms = ms(t_all);
        let t = Instant::now();
        if let Err(e) = copy_disk(&sdir.join("rootfs.ext4"), &dir.join("rootfs.ext4")).await {
            self.abandon(&dir, &slot, None).await;
            return Err(e);
        }
        let disk_ms = ms(t);
        let pid = match self.spawn_firecracker(&dir, &slot).await {
            Ok(p) => p,
            Err(e) => {
                self.abandon(&dir, &slot, None).await;
                return Err(e);
            }
        };
        let api = dir.join("api.sock");
        let t = Instant::now();
        let restored = async {
            fc::call(
                &api,
                "PUT",
                "/snapshot/load",
                Some(&json!({
                    "snapshot_path": sdir.join("vmstate"),
                    "mem_backend": {"backend_type": "File", "backend_path": sdir.join("mem")},
                    "resume_vm": false,
                })),
            )
            .await?;
            // The snapshot keeps the MMDS config but not its data: each clone
            // gets its own instance id before it runs, so cmux-host sees a new
            // machine and makes fresh per-instance keys.
            fc::call(&api, "PUT", "/mmds", Some(&mmds_data(&id))).await?;
            fc::call(&api, "PATCH", "/vm", Some(&json!({"state": "Resumed"}))).await?;
            Ok::<_, anyhow::Error>(ms(t))
        }
        .await;
        let restore_ms = match restored {
            Ok(r) => r,
            Err(e) => {
                let console = tail(&dir.join("console.log"), 2000);
                self.abandon(&dir, &slot, Some(pid)).await;
                return Err(e.context(format!("restore failed; console tail:\n{console}")).into());
            }
        };
        let ready = vsock::wait_ready(&dir.join("v.sock"), Duration::from_secs(10)).await;
        let ready_ms = ms(t);
        if let Err(e) = ready {
            self.abandon(&dir, &slot, Some(pid)).await;
            return Err(e.context("forked guest agent never answered").into());
        }
        // The snapshot's clock is the bake's: step it to now before cmux-host looks again.
        let clock = sync_clock(&dir.join("v.sock")).await;
        let name = if req.name.is_empty() { id.clone() } else { req.name.clone() };
        let mut labels = req.labels;
        labels.entry("cmux.vmd/forked-from".into()).or_insert_with(|| sid.to_owned());
        let meta = MachineMeta {
            id: id.clone(),
            name,
            image: snap.image,
            vcpus: snap.vcpus,
            mem_mib: snap.mem_mib,
            labels,
            egress,
            slot: slot.n,
            pid,
            state: RunState::Running,
            from_snapshot: Some(sid.to_owned()),
            created_unix_ms: now_ms(),
            on_disk: false,
            state_since_ms: now_ms(),
            lost: None,
        };
        write_json(&dir.join("meta.json"), &meta).await?;
        self.lock_state().machines.insert(id, meta.clone());
        Ok((
            meta,
            json!({"net_ms": net_ms, "disk_ms": disk_ms, "restore_ms": restore_ms, "ready_ms": ready_ms, "total_ms": ms(t_all), "clock": clock}),
        ))
    }

    pub async fn delete(&self, id: &str) -> Result<()> {
        let lock = self.machine_lock(id);
        let _g = lock.lock().await;
        let m = self.machine(id)?;
        // Out of the reaper's set first: a Firecracker ended on purpose is not a lost machine.
        self.lock_state().children.remove(&m.pid);
        cmd::kill_firecracker(&self.machine_dir(id), m.pid).await;
        let slot = Slot { n: m.slot };
        let _ = net::teardown(&slot).await;
        tokio::fs::remove_dir_all(self.machine_dir(id))
            .await
            .or_else(|e| if e.kind() == std::io::ErrorKind::NotFound { Ok(()) } else { Err(e) })?;
        let mut st = self.lock_state();
        st.machines.remove(id);
        st.slots.remove(&m.slot);
        st.locks.remove(id);
        st.last_active.remove(id);
        st.inflight.remove(id);
        Ok(())
    }

    pub async fn delete_snapshot(&self, sid: &str) -> Result<()> {
        if self.lock_state().snapshots.remove(sid).is_none() {
            return Err(VmdError::SnapshotNotFound);
        }
        tokio::fs::remove_dir_all(self.snapshot_dir(sid)).await?;
        Ok(())
    }

    async fn guest(
        &self,
        id: &str,
        operation: &'static str,
        req: GuestRequest,
        timeout: Duration,
    ) -> Result<GuestResponse> {
        match self.guest_raw(id, operation, req, &[], timeout).await? {
            (GuestResponse::Error { message }, _) => {
                Err(VmdError::Backend(anyhow!("guest: {message}")))
            }
            (other, _) => Ok(other),
        }
    }

    /// Watch a machine while a guest call runs; returns only when it is lost: its Firecracker is
    /// gone, or its guest agent missed `watchdog_strikes` pings in a row. The guest agent answers
    /// pings on their own connection and is shielded from the OOM killer, so a guest busy with a
    /// heavy command still answers. A paused machine (an explicit pause mid-call) is not counted.
    async fn watch(&self, id: &str, dir: &Path) -> (Symptom, Option<GuestHealth>) {
        let (mut last, mut misses) = (None, 0u32);
        loop {
            tokio::time::sleep(self.cfg.watchdog_interval).await;
            if self.machine(id).map_or(true, |m| m.state != RunState::Running) {
                misses = 0;
                continue;
            }
            if cmd::firecracker_pid(dir).await.is_none() {
                return (Symptom::ProcessGone, last);
            }
            match vsock::ping(&dir.join("v.sock"), self.cfg.watchdog_ping_timeout).await {
                Ok(h) => {
                    misses = 0;
                    last = h.or(last);
                }
                Err(_) => {
                    misses += 1;
                    if misses >= self.cfg.watchdog_strikes {
                        return (Symptom::Unresponsive, last);
                    }
                }
            }
        }
    }

    /// A guest call whose connection broke (an early EOF, a reset): when the VM itself ended (an
    /// OOM, a crash), its connection usually breaks a moment before its Firecracker is gone. Give
    /// the VM `BROKEN_CALL_GRACE` to finish dying so the caller hears why (`work_machine_lost`
    /// with its reason) instead of a bare backend error; a VM still up after that is a real
    /// backend error.
    async fn broken_call(&self, id: &str, dir: &Path, err: anyhow::Error) -> VmdError {
        let start = Instant::now();
        loop {
            if let Some(lost) = self.machine(id).ok().and_then(|m| m.lost) {
                return VmdError::WorkMachineLost(Box::new(lost));
            }
            if cmd::firecracker_pid(dir).await.is_none() {
                return self.mark_lost(id, Symptom::ProcessGone, None).await;
            }
            if start.elapsed() >= BROKEN_CALL_GRACE {
                return VmdError::Backend(err);
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    }

    /// Record `id` as lost, write it through and return the error that tells the caller why.
    async fn mark_lost(&self, id: &str, symptom: Symptom, last: Option<GuestHealth>) -> VmdError {
        let dir = self.machine_dir(id);
        let console = tail(&dir.join("console.log"), 16 * 1024);
        let lost = Lost::new(id, symptom, &console, last, now_ms());
        eprintln!("cmux-vmd: machine {id} lost ({}): {}", lost.reason.as_str(), lost.message);
        let meta = {
            let mut st = self.lock_state();
            st.machines.get_mut(id).map(|m| {
                m.lost = Some(lost.clone());
                m.clone()
            })
        };
        if let Some(meta) = meta {
            let _ = write_json(&dir.join("meta.json"), &meta).await;
        }
        VmdError::WorkMachineLost(Box::new(lost))
    }

    /// A new machine in place of `id` (lost or not): the same image, size, labels and egress, or a
    /// fork of the same snapshot; twice the memory (up to the host budget) when it ran out. The
    /// old machine is deleted first so its memory counts toward the new one. Returns the new
    /// machine, why the old one was lost (if it was) and the create timing.
    pub async fn replace(
        &self,
        id: &str,
    ) -> Result<(MachineMeta, Option<Lost>, serde_json::Value)> {
        let old = self.machine(id)?;
        let oom = old.lost.as_ref().is_some_and(|l| l.reason == LostReason::Oom);
        let cap = u32::try_from(self.cfg.max_mem_mib).unwrap_or(u32::MAX).max(old.mem_mib);
        let mem_mib = if oom { old.mem_mib.saturating_mul(2).min(cap) } else { old.mem_mib };
        let req = CreateRequest {
            name: old.name.clone(),
            image: Some(old.image.clone()),
            vcpus: Some(old.vcpus),
            mem_mib: Some(mem_mib),
            labels: old.labels.clone(),
            egress: Some(old.egress.clone()),
        };
        let snapshot =
            old.from_snapshot.clone().filter(|s| !oom && self.snapshot_meta(s).is_some());
        self.delete(id).await?;
        let (meta, timing) = match snapshot {
            Some(sid) => self.fork(&sid, req).await?,
            None => self.create(req).await?,
        };
        Ok((meta, old.lost, timing))
    }

    /// [`Host::guest`] with raw bodies both ways ([`vsock::exchange`]); a guest's
    /// [`GuestResponse::Error`] comes back as a reply, for the caller to read.
    async fn guest_raw(
        &self,
        id: &str,
        operation: &'static str,
        req: GuestRequest,
        body: &[u8],
        timeout: Duration,
    ) -> Result<(GuestResponse, Vec<u8>)> {
        let _call = self.begin_guest_call(id, operation).await?;
        let dir = self.machine_dir(id);
        let uds = dir.join("v.sock");
        tokio::select! {
            r = vsock::exchange(&uds, &req, body, timeout) => match r {
                Ok(r) => Ok(r),
                Err(e) => Err(self.broken_call(id, &dir, e).await),
            },
            (symptom, last) = self.watch(id, &dir) => Err(self.mark_lost(id, symptom, last).await),
        }
    }

    /// Count a guest call in flight and resume the machine first if it is paused (resume on
    /// demand: a paused machine answers its next exec instead of refusing it). Taken under the
    /// machine lock, so an idle pause cannot land between the resume and the call.
    async fn begin_guest_call(&self, id: &str, operation: &'static str) -> Result<InFlight<'_>> {
        let lock = self.machine_lock(id);
        let _g = lock.lock().await;
        let m = self.machine(id)?;
        if let Some(lost) = m.lost {
            return Err(VmdError::WorkMachineLost(Box::new(lost)));
        }
        *self.lock_state().inflight.entry(id.to_owned()).or_default() += 1;
        let call = InFlight { host: self, id: id.to_owned() };
        if m.state == RunState::Paused {
            // A machine written to disk has no Firecracker left to resume: restore it instead.
            let resumed = if m.on_disk {
                self.resume_from_disk(id, &m).await
            } else {
                self.resume_locked(id).await
            };
            let t = resumed.map_err(|e| match e {
                VmdError::Backend(e) => {
                    VmdError::Backend(e.context(format!("resume to {operation} it")))
                }
                e => e,
            })?;
            eprintln!("cmux-vmd: resumed {id} on demand to {operation} it: {t}");
        }
        Ok(call)
    }

    /// Resume `id` if it is paused and keep it busy until the guard drops, as a guest call does.
    pub async fn hold_awake(self: &Arc<Self>, id: &str) -> Result<Awake> {
        let call = std::mem::ManuallyDrop::new(
            self.begin_guest_call(id, "forward a connection to").await?,
        );
        // The count `call` took moves to the owned guard, which ends it.
        Ok(Awake { host: self.clone(), id: call.id.clone() })
    }

    /// End one counted call of `id`: drop it from in flight and mark the machine active now.
    fn end_call(&self, id: &str) {
        let mut st = self.lock_state();
        if let Some(n) = st.inflight.get_mut(id) {
            *n = n.saturating_sub(1);
            if *n == 0 {
                st.inflight.remove(id);
            }
        }
        st.last_active.insert(id.to_owned(), Instant::now());
    }

    /// The idle-pause window of `m`, or None when it has none: its label, else the host's.
    fn idle_window(&self, m: &MachineMeta) -> Option<Duration> {
        let own = m.labels.get(IDLE_PAUSE_LABEL).and_then(|v| v.trim().parse::<u64>().ok());
        let secs = own.filter(|s| *s > 0).unwrap_or(self.cfg.idle_pause_seconds);
        (secs > 0).then(|| Duration::from_secs(secs))
    }

    /// Pause every running machine idle past its window at `now`: none of its guest calls in
    /// flight and none finished, nor a create, fork or resume, within the window. A machine
    /// first seen here starts its window now (one a previous daemon left running). Returns the
    /// ids it paused.
    pub async fn pause_idle(&self, now: Instant) -> Vec<String> {
        let due: Vec<String> = {
            let mut st = self.lock_state();
            let running: Vec<(String, Duration)> = st
                .machines
                .values()
                .filter(|m| m.state == RunState::Running)
                .filter_map(|m| self.idle_window(m).map(|w| (m.id.clone(), w)))
                .collect();
            running
                .into_iter()
                .filter(|(id, w)| {
                    let last = *st.last_active.entry(id.clone()).or_insert(now);
                    !st.inflight.contains_key(id) && now.saturating_duration_since(last) >= *w
                })
                .map(|(id, _)| id)
                .collect()
        };
        let mut paused = Vec::new();
        for id in due {
            let lock = self.machine_lock(&id);
            let _g = lock.lock().await;
            // A guest call may have started, or a person resumed or paused it, while we waited.
            let still = {
                let st = self.lock_state();
                let m = st.machines.get(&id);
                let last = st.last_active.get(&id).copied().unwrap_or(now);
                let w = m.and_then(|m| self.idle_window(m));
                m.is_some_and(|m| m.state == RunState::Running)
                    && !st.inflight.contains_key(&id)
                    && w.is_some_and(|w| now.saturating_duration_since(last) >= w)
            };
            if !still {
                continue;
            }
            // The host's pause default applies: with pause_to_disk an idle machine frees its RAM too.
            let paused_now = if self.cfg.pause_to_disk {
                match self.machine(&id) {
                    Ok(m) => self.write_out(&id, &m).await,
                    Err(e) => Err(e),
                }
            } else {
                self.pause_locked(&id).await
            };
            match paused_now {
                Ok(t) => {
                    eprintln!("cmux-vmd: paused idle {id}: {t}");
                    paused.push(id);
                }
                Err(e) => eprintln!("cmux-vmd: idle pause of {id} failed: {e}"),
            }
        }
        paused
    }

    pub async fn read_file(&self, id: &str, path: &str) -> Result<Vec<u8>> {
        let raw = self.cfg.raw_guest_io;
        let req = GuestRequest::ReadFile { path: path.to_owned(), raw };
        match self.guest_raw(id, "read a file on", req, &[], Duration::from_secs(60)).await? {
            (GuestResponse::FileRaw { .. }, data) => Ok(data),
            // A guest from before raw bodies answers a raw ask in base64.
            (GuestResponse::File { data }, _) => {
                Ok(B64.decode(data).map_err(anyhow::Error::from)?)
            }
            (GuestResponse::Error { message }, _) => Err(anyhow!("guest: {message}").into()),
            (other, _) => Err(anyhow!("unexpected guest reply {other:?}").into()),
        }
    }

    pub async fn write_file(
        &self,
        id: &str,
        path: &str,
        data: &[u8],
        mode: Option<u32>,
    ) -> Result<()> {
        let wait = Duration::from_secs(60);
        if self.cfg.raw_guest_io {
            let req =
                GuestRequest::WriteFileRaw { path: path.to_owned(), len: data.len() as u64, mode };
            match self.guest_raw(id, "write a file on", req, data, wait).await? {
                (GuestResponse::Ok, _) => return Ok(()),
                // A guest from before raw bodies: it read the frame only, so send it as base64.
                (GuestResponse::Error { message }, _) if older_guest_refusal(&message) => {}
                (GuestResponse::Error { message }, _) => {
                    return Err(anyhow!("guest: {message}").into());
                }
                (other, _) => return Err(anyhow!("unexpected guest reply {other:?}").into()),
            }
        }
        let req = GuestRequest::WriteFile { path: path.to_owned(), data: B64.encode(data), mode };
        match self.guest(id, "write a file on", req, wait).await? {
            GuestResponse::Ok => Ok(()),
            other => Err(anyhow!("unexpected guest reply {other:?}").into()),
        }
    }

    /// Run a program in the guest; returns (exit code, stdout, stderr, what else happened: the
    /// signal that ended it, an OOM kill, a full disk).
    pub async fn exec(
        &self,
        id: &str,
        req: ExecRequest,
    ) -> Result<(i32, Vec<u8>, Vec<u8>, ExecFacts)> {
        let wait = if req.timeout_ms == 0 {
            Duration::from_secs(3600)
        } else {
            Duration::from_millis(req.timeout_ms) + Duration::from_secs(10)
        };
        let greq = GuestRequest::Exec {
            program: req.program,
            args: req.args,
            env: req.env.into_iter().collect(),
            cwd: req.cwd,
            stdin: req.stdin,
            timeout_ms: req.timeout_ms,
            raw_output: self.cfg.raw_guest_io,
        };
        match self.guest_raw(id, "exec on", greq, &[], wait).await? {
            (
                GuestResponse::ExecRaw {
                    exit_code, stdout_len, signal, oom_killed, disk_full, ..
                },
                mut out,
            ) => {
                let at = usize::try_from(stdout_len).unwrap_or(usize::MAX).min(out.len());
                let stderr = out.split_off(at);
                let facts = ExecFacts::new(signal, oom_killed, disk_full, &stderr);
                Ok((exit_code, out, stderr, facts))
            }
            (
                GuestResponse::Exec { exit_code, stdout, stderr, signal, oom_killed, disk_full },
                _,
            ) => {
                let stdout = B64.decode(stdout).map_err(anyhow::Error::from)?;
                let stderr = B64.decode(stderr).map_err(anyhow::Error::from)?;
                let facts = ExecFacts::new(signal, oom_killed, disk_full, &stderr);
                Ok((exit_code, stdout, stderr, facts))
            }
            (GuestResponse::Error { message }, _) => Err(anyhow!("guest: {message}").into()),
            (other, _) => Err(anyhow!("unexpected guest reply {other:?}").into()),
        }
    }
}

/// A guest from before raw bodies refuses [`GuestRequest::WriteFileRaw`] by name: serde's
/// "unknown variant `write_file_raw`" inside its "bad request" reply.
fn older_guest_refusal(message: &str) -> bool {
    message.starts_with("bad request") && message.contains("unknown variant")
}

fn tail(path: &Path, max: usize) -> String {
    console::tail(path, max)
}

#[cfg(test)]
mod tests {
    use super::*;

    pub(super) fn machine(
        id: &str,
        state: RunState,
        on_disk: bool,
        since: u64,
        created: u64,
    ) -> MachineMeta {
        MachineMeta {
            id: id.into(),
            name: id.into(),
            image: "default".into(),
            vcpus: 2,
            mem_mib: 4096,
            labels: BTreeMap::new(),
            egress: Egress::None,
            slot: 1,
            pid: if on_disk { 0 } else { 42 },
            state,
            from_snapshot: None,
            created_unix_ms: created,
            on_disk,
            state_since_ms: since,
            lost: None,
        }
    }

    #[test]
    fn the_budget_skips_machines_paused_on_disk() {
        let ms = [
            machine("a", RunState::Running, false, 1, 1),
            machine("b", RunState::Paused, false, 1, 1),
            machine("c", RunState::Paused, true, 1, 1),
        ];
        assert_eq!(resident_mib(&ms), 2 * 4096);
        assert_eq!(resident_mib(&[]), 0);
    }

    #[test]
    fn a_full_host_writes_out_the_longest_paused_in_memory_machine_first() {
        let ms = [
            machine("running", RunState::Running, false, 1, 1),
            machine("on-disk", RunState::Paused, true, 2, 1),
            machine("newer", RunState::Paused, false, 50, 1),
            machine("older", RunState::Paused, false, 10, 9),
            machine("older-tie-first", RunState::Paused, false, 10, 3),
        ];
        assert_eq!(eviction_candidate(&ms).as_deref(), Some("older-tie-first"));
        assert_eq!(
            eviction_candidate(&ms[..2]),
            None,
            "running and on-disk machines never qualify"
        );
    }

    #[test]
    fn a_restarted_daemon_keeps_live_and_on_disk_machines_only() {
        let dir = std::env::temp_dir().join(format!("cmux-vmd-classify-{}", std::process::id()));
        let pause = dir.join(PAUSE_DIR);
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&pause).unwrap();
        let live = machine("m", RunState::Running, false, 1, 1);
        assert_eq!(classify(&live, Some(42), &pause), Found::Running);
        assert_eq!(classify(&live, Some(7), &pause), Found::Dead, "a reused pid is not ours");
        assert_eq!(classify(&live, None, &pause), Found::Dead);
        let disk = machine("m", RunState::Paused, true, 1, 1);
        assert_eq!(classify(&disk, None, &pause), Found::Dead, "no snapshot files: lost");
        std::fs::write(pause.join("vmstate"), b"x").unwrap();
        assert_eq!(classify(&disk, None, &pause), Found::Dead, "half a snapshot is lost too");
        std::fs::write(pause.join("mem"), b"x").unwrap();
        assert_eq!(classify(&disk, None, &pause), Found::OnDisk);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn meta_from_before_pause_to_disk_still_loads() {
        let old = json!({
            "id": "vm-1", "name": "vm-1", "image": "default", "vcpus": 2, "mem_mib": 4096,
            "slot": 3, "pid": 99, "state": "paused", "created_unix_ms": 5,
        });
        let m: MachineMeta = serde_json::from_value(old).unwrap();
        assert!(!m.on_disk);
        assert_eq!(m.state_since_ms, 0);
        assert_eq!(eviction_candidate([&m]).as_deref(), Some("vm-1"));
    }

    #[test]
    fn disk_free_reads_the_filesystem() {
        assert!(disk_free_bytes(&std::env::temp_dir()).is_some());
        assert_eq!(disk_free_bytes(Path::new("/no/such/dir/cmux-vmd")), None);
    }

    #[test]
    fn names_are_path_safe() {
        assert!(valid_name("ubuntu-24.04"));
        assert!(!valid_name("../etc"));
        assert!(!valid_name("a/b"));
        assert!(!valid_name(".hidden"));
        assert!(!valid_name(""));
    }

    #[test]
    fn mmds_serves_the_machine_id_where_cmux_host_reads_it() {
        let id = new_id("vm");
        let data = mmds_data(&id);
        assert_eq!(data["latest"]["meta-data"]["instance-id"], id.as_str());
        let cfg = mmds_config();
        assert_eq!(cfg["version"], "V2");
        assert_eq!(cfg["network_interfaces"], json!(["eth0"]));
        // cmux-host accepts only [A-Za-z0-9._-]{1,128} as an instance id.
        assert!(id.len() <= 128);
        assert!(id.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-')));
    }

    /// A stand-in for Firecracker's vsock bridge and one guest agent connection: answers the
    /// `CONNECT` line, reads one framed request, replies `reply(req)` and hands the request back.
    fn fake_agent(
        name: &str,
        reply: fn(&GuestRequest) -> GuestResponse,
    ) -> (PathBuf, tokio::sync::oneshot::Receiver<GuestRequest>) {
        use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
        let dir =
            std::env::temp_dir().join(format!("cmux-vmd-clock-test-{}-{name}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let sock = dir.join("v.sock");
        let _ = std::fs::remove_file(&sock);
        let listener = tokio::net::UnixListener::bind(&sock).unwrap();
        let (tx, rx) = tokio::sync::oneshot::channel();
        tokio::spawn(async move {
            let (s, _) = listener.accept().await.unwrap();
            let mut s = BufReader::new(s);
            let mut line = String::new();
            s.read_line(&mut line).await.unwrap();
            assert_eq!(line, format!("CONNECT {}\n", crate::proto::GUEST_AGENT_PORT));
            s.get_mut().write_all(b"OK 1073741824\n").await.unwrap();
            let mut len = [0u8; 4];
            s.read_exact(&mut len).await.unwrap();
            let mut body = vec![0u8; u32::from_be_bytes(len) as usize];
            s.read_exact(&mut body).await.unwrap();
            let req: GuestRequest = serde_json::from_slice(&body).unwrap();
            let out = serde_json::to_vec(&reply(&req)).unwrap();
            s.get_mut().write_all(&(out.len() as u32).to_be_bytes()).await.unwrap();
            s.get_mut().write_all(&out).await.unwrap();
            let _ = tx.send(req);
        });
        (dir, rx)
    }

    fn unix_ns_now() -> u64 {
        u64::try_from(SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()).unwrap()
    }

    /// A guest restored from a snapshot an hour old: the resume step sends it the host's time,
    /// and the guest's answer (how far its clock moved) reaches the timings.
    #[tokio::test]
    async fn a_resumed_guest_gets_the_hosts_clock() {
        let (dir, seen) = fake_agent("set", |req| match req {
            GuestRequest::SetClock { unix_ns } => GuestResponse::Clock {
                stepped_ns: crate::proto::clock_step_ns(unix_ns - 3_600_000_000_000, *unix_ns),
            },
            _ => GuestResponse::Error { message: "not set_clock".into() },
        });
        let before = unix_ns_now();
        let clock = sync_clock(&dir.join("v.sock")).await;
        let after = unix_ns_now();
        assert_eq!(clock["stepped_ms"], 3_600_000, "{clock}");
        let GuestRequest::SetClock { unix_ns } = seen.await.unwrap() else {
            panic!("the host sent something other than set_clock")
        };
        assert!((before..=after).contains(&unix_ns), "{before} <= {unix_ns} <= {after}");
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// An agent from before set_clock answers "bad request": the resume still succeeds, and the
    /// timings say why the clock was not set.
    #[tokio::test]
    async fn an_old_agent_without_set_clock_does_not_fail_the_resume() {
        let (dir, _seen) = fake_agent("old", |_| GuestResponse::Error {
            message: "bad request: unknown variant `set_clock`".into(),
        });
        let clock = sync_clock(&dir.join("v.sock")).await;
        assert!(clock["error"].as_str().unwrap().contains("unknown variant"), "{clock}");
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// A stand-in for one machine on a host, with no Firecracker or KVM: `api.sock` answers every
    /// Firecracker API call 204 and records "METHOD PATH BODY", `v.sock` answers every guest
    /// connection (set_clock with a 0 step, exec with exit 0 and "hi").
    pub(super) struct FakeMachine {
        pub(super) host: Arc<Host>,
        pub(super) id: String,
        fc_calls: Arc<Mutex<Vec<String>>>,
        pub(super) root: PathBuf,
    }

    pub(super) async fn fake_machine(
        name: &str,
        state: RunState,
        labels: &[(&str, &str)],
        idle_s: u64,
    ) -> FakeMachine {
        fake_machine_with(name, state, labels, idle_s, Config::default(), answer).await
    }

    /// The default fake guest: every request answers at once.
    fn answer(req: &GuestRequest) -> Option<GuestResponse> {
        Some(match req {
            GuestRequest::SetClock { .. } => GuestResponse::Clock { stepped_ns: 0 },
            GuestRequest::Ping => GuestResponse::Pong { uptime_ms: 1, health: None },
            GuestRequest::Exec { .. } => GuestResponse::Exec {
                exit_code: 0,
                stdout: B64.encode("hi"),
                stderr: String::new(),
                signal: None,
                oom_killed: false,
                disk_full: false,
            },
            _ => GuestResponse::Ok,
        })
    }

    /// [`fake_machine`] with the host's `cfg` (its root replaced) and a guest that answers each
    /// request with `guest`'s reply, or never when it returns None (a wedged guest).
    async fn fake_machine_with(
        name: &str,
        state: RunState,
        labels: &[(&str, &str)],
        idle_s: u64,
        cfg: Config,
        guest: fn(&GuestRequest) -> Option<GuestResponse>,
    ) -> FakeMachine {
        use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
        let root =
            std::env::temp_dir().join(format!("cmux-vmd-idle-test-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let id = format!("vm-{name}");
        let dir = root.join("machines").join(&id);
        std::fs::create_dir_all(&dir).unwrap();
        let fc_calls = Arc::new(Mutex::new(Vec::new()));
        let api = tokio::net::UnixListener::bind(dir.join("api.sock")).unwrap();
        let seen = Arc::clone(&fc_calls);
        tokio::spawn(async move {
            while let Ok((mut s, _)) = api.accept().await {
                let mut buf = Vec::new();
                let mut chunk = [0u8; 4096];
                let (head, mut body) = loop {
                    let n = s.read(&mut chunk).await.unwrap_or(0);
                    if n == 0 {
                        // A liveness probe (the watchdog's connect) closes without a request.
                        break (String::new(), Vec::new());
                    }
                    buf.extend_from_slice(&chunk[..n]);
                    if let Some(i) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                        break (
                            String::from_utf8_lossy(&buf[..i]).to_string(),
                            buf[i + 4..].to_vec(),
                        );
                    }
                };
                if head.is_empty() {
                    continue;
                }
                let len: usize = head
                    .lines()
                    .find_map(|l| {
                        l.strip_prefix("Content-Length: ").and_then(|v| v.trim().parse().ok())
                    })
                    .unwrap_or(0);
                while body.len() < len {
                    let n = s.read(&mut chunk).await.unwrap();
                    body.extend_from_slice(&chunk[..n]);
                }
                let line = head
                    .lines()
                    .next()
                    .unwrap_or_default()
                    .rsplit_once(' ')
                    .map(|x| x.0)
                    .unwrap_or_default();
                seen.lock().unwrap().push(format!("{line} {}", String::from_utf8_lossy(&body)));
                s.write_all(b"HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n").await.unwrap();
            }
        });
        let vs = tokio::net::UnixListener::bind(dir.join("v.sock")).unwrap();
        tokio::spawn(async move {
            while let Ok((s, _)) = vs.accept().await {
                tokio::spawn(async move {
                    let mut s = BufReader::new(s);
                    let mut line = String::new();
                    s.read_line(&mut line).await.unwrap();
                    s.get_mut().write_all(b"OK 1073741824\n").await.unwrap();
                    let mut len = [0u8; 4];
                    s.read_exact(&mut len).await.unwrap();
                    let mut body = vec![0u8; u32::from_be_bytes(len) as usize];
                    s.read_exact(&mut body).await.unwrap();
                    let req = serde_json::from_slice::<GuestRequest>(&body).unwrap();
                    let Some(reply) = guest(&req) else {
                        std::future::pending::<()>().await;
                        return;
                    };
                    let out = serde_json::to_vec(&reply).unwrap();
                    s.get_mut().write_all(&(out.len() as u32).to_be_bytes()).await.unwrap();
                    s.get_mut().write_all(&out).await.unwrap();
                });
            }
        });
        let host = Arc::new(Host {
            cfg: Config { root: root.clone(), idle_pause_seconds: idle_s, ..cfg },
            state: Mutex::new(State::default()),
            scope: cmux_scope::Scope::new("cmux-vmd idle test"),
            warm_wanted: Arc::new(tokio::sync::Notify::new()),
        });
        let meta = MachineMeta {
            id: id.clone(),
            name: id.clone(),
            image: "default".into(),
            vcpus: 2,
            mem_mib: 1024,
            labels: labels.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect(),
            egress: Egress::None,
            slot: 0,
            pid: 1,
            state,
            from_snapshot: None,
            created_unix_ms: now_ms(),
            on_disk: false,
            state_since_ms: now_ms(),
            lost: None,
        };
        host.lock_state().machines.insert(id.clone(), meta);
        FakeMachine { host, id, fc_calls, root }
    }

    fn exec_echo() -> ExecRequest {
        ExecRequest {
            program: "echo".into(),
            args: vec!["hi".into()],
            timeout_ms: 5000,
            ..Default::default()
        }
    }

    /// Resume on demand: an exec on a paused machine resumes it and answers, where it used to
    /// refuse with "cannot exec on a paused machine".
    #[tokio::test]
    async fn an_exec_on_a_paused_machine_resumes_it_and_runs() {
        let m = fake_machine("ondemand", RunState::Paused, &[], 0).await;
        let t = Instant::now();
        let (code, out, _, _) = m.host.exec(&m.id, exec_echo()).await.unwrap();
        let wake_ms = ms(t);
        assert_eq!((code, out.as_slice()), (0, b"hi".as_slice()));
        assert_eq!(m.host.get(&m.id).unwrap().state, RunState::Running);
        let calls = m.fc_calls.lock().unwrap().clone();
        assert_eq!(calls, vec![r#"PATCH /vm {"state":"Resumed"}"#.to_owned()], "{calls:?}");
        // The resume is written through, so a restarted daemon reads the machine as running.
        let meta: MachineMeta = serde_json::from_slice(
            &std::fs::read(m.root.join("machines").join(&m.id).join("meta.json")).unwrap(),
        )
        .unwrap();
        assert_eq!(meta.state, RunState::Running);
        eprintln!("resume-on-demand exec, fake vmm: {wake_ms} ms");
        std::fs::remove_dir_all(&m.root).unwrap();
    }

    /// Idle pause between tool calls: a machine that opted in pauses once its window passes with
    /// no guest call, not before, and the next exec wakes it.
    #[tokio::test]
    async fn an_opted_in_machine_pauses_when_idle_and_wakes_on_the_next_exec() {
        let m = fake_machine("idle", RunState::Running, &[(IDLE_PAUSE_LABEL, "5")], 0).await;
        let t0 = Instant::now();
        assert!(m.host.pause_idle(t0).await.is_empty(), "first sight starts the window");
        assert!(m.host.pause_idle(t0 + Duration::from_secs(4)).await.is_empty());
        assert_eq!(m.host.pause_idle(t0 + Duration::from_secs(5)).await, vec![m.id.clone()]);
        assert_eq!(m.host.get(&m.id).unwrap().state, RunState::Paused);
        m.host.exec(&m.id, exec_echo()).await.unwrap();
        assert_eq!(m.host.get(&m.id).unwrap().state, RunState::Running);
        // The exec restarted the window.
        let after = Instant::now();
        assert!(m.host.pause_idle(after + Duration::from_secs(4)).await.is_empty());
        assert_eq!(m.host.pause_idle(after + Duration::from_secs(6)).await, vec![m.id.clone()]);
        let calls = m.fc_calls.lock().unwrap().clone();
        assert_eq!(
            calls,
            vec![
                r#"PATCH /vm {"state":"Paused"}"#.to_owned(),
                r#"PATCH /vm {"state":"Resumed"}"#.to_owned(),
                r#"PATCH /vm {"state":"Paused"}"#.to_owned(),
            ]
        );
        std::fs::remove_dir_all(&m.root).unwrap();
    }

    /// Off by default: with no label and no host window nothing pauses, however long it idles.
    #[tokio::test]
    async fn idle_pause_is_off_unless_asked() {
        let m = fake_machine("off", RunState::Running, &[], 0).await;
        let t0 = Instant::now();
        m.host.pause_idle(t0).await;
        assert!(m.host.pause_idle(t0 + Duration::from_secs(86_400)).await.is_empty());
        assert!(m.fc_calls.lock().unwrap().is_empty());
        // The host's window applies to every machine without its own label.
        let h = fake_machine("hostwide", RunState::Running, &[], 30).await;
        h.host.pause_idle(t0).await;
        assert_eq!(h.host.pause_idle(t0 + Duration::from_secs(30)).await, vec![h.id.clone()]);
        std::fs::remove_dir_all(&m.root).unwrap();
        std::fs::remove_dir_all(&h.root).unwrap();
    }

    /// A guest call in flight holds the machine awake past its window.
    #[tokio::test]
    async fn a_call_in_flight_is_never_paused_under() {
        let m = fake_machine("busy", RunState::Running, &[(IDLE_PAUSE_LABEL, "1")], 0).await;
        let t0 = Instant::now();
        m.host.pause_idle(t0).await;
        let call = m.host.begin_guest_call(&m.id, "exec on").await.unwrap();
        assert!(m.host.pause_idle(t0 + Duration::from_secs(60)).await.is_empty());
        drop(call);
        let after = Instant::now();
        assert_eq!(m.host.pause_idle(after + Duration::from_secs(1)).await, vec![m.id.clone()]);
        std::fs::remove_dir_all(&m.root).unwrap();
    }

    fn fast_watchdog() -> Config {
        Config {
            watchdog_interval: Duration::from_millis(40),
            watchdog_ping_timeout: Duration::from_millis(40),
            watchdog_strikes: 3,
            ..Config::default()
        }
    }

    fn wedged(_: &GuestRequest) -> Option<GuestResponse> {
        None
    }

    /// A wedged guest (exec and pings never answer) ends the exec in strikes x interval with
    /// work_machine_lost "wedged", not after its timeout; the machine stays lost, later calls fail
    /// at once with the same reason, and a restarted daemon reads it from meta.json.
    #[tokio::test]
    async fn a_wedged_guest_ends_the_exec_with_why_instead_of_hanging() {
        let m =
            fake_machine_with("wedged", RunState::Running, &[], 0, fast_watchdog(), wedged).await;
        let t = Instant::now();
        let mut req = exec_echo();
        req.timeout_ms = 0; // would wait an hour before
        let err = m.host.exec(&m.id, req).await.unwrap_err();
        let VmdError::WorkMachineLost(lost) = &err else { panic!("{err}") };
        assert_eq!(lost.reason, LostReason::Wedged);
        assert!(err.to_string().contains("stopped answering"), "{err}");
        assert!(err.to_string().contains("/replace"), "{err}");
        assert!(t.elapsed() < Duration::from_secs(5), "{:?}", t.elapsed());
        let t = Instant::now();
        let again = m.host.exec(&m.id, exec_echo()).await.unwrap_err();
        assert!(matches!(again, VmdError::WorkMachineLost(_)), "{again}");
        assert!(t.elapsed() < Duration::from_millis(100));
        let meta: MachineMeta = serde_json::from_slice(
            &std::fs::read(m.root.join("machines").join(&m.id).join("meta.json")).unwrap(),
        )
        .unwrap();
        assert_eq!(meta.lost.map(|l| l.reason), Some(LostReason::Wedged));
        let api = crate::server::ApiError::from(again);
        assert_eq!((api.0.as_u16(), api.1), (502, "work_machine_lost"));
        std::fs::remove_dir_all(&m.root).unwrap();
    }

    /// The kernel's own words decide the reason: a wedged guest whose console shows the OOM killer
    /// is "oom", and its replacement would get twice the memory.
    #[tokio::test]
    async fn a_guest_wedged_by_the_oom_killer_says_out_of_memory() {
        let m = fake_machine_with("oom", RunState::Running, &[], 0, fast_watchdog(), wedged).await;
        std::fs::write(
            m.root.join("machines").join(&m.id).join("console.log"),
            "[  12.3] Out of memory: Killed process 412 (node) total-vm:9000000kB\n",
        )
        .unwrap();
        let err = m.host.exec(&m.id, exec_echo()).await.unwrap_err();
        let VmdError::WorkMachineLost(lost) = &err else { panic!("{err}") };
        assert_eq!(lost.reason, LostReason::Oom);
        assert!(lost.console_tail.contains("Killed process 412"));
        assert!(err.to_string().contains("twice the memory"), "{err}");
        std::fs::remove_dir_all(&m.root).unwrap();
    }

    /// A VM process that ends mid-call (api.sock gone) is "crashed" within one interval.
    #[tokio::test]
    async fn a_vm_that_dies_mid_exec_says_crashed() {
        let m =
            fake_machine_with("crash", RunState::Running, &[], 0, fast_watchdog(), wedged).await;
        std::fs::remove_file(m.root.join("machines").join(&m.id).join("api.sock")).unwrap();
        let t = Instant::now();
        let err = m.host.exec(&m.id, exec_echo()).await.unwrap_err();
        let VmdError::WorkMachineLost(lost) = &err else { panic!("{err}") };
        assert_eq!(lost.reason, LostReason::Crashed);
        assert!(t.elapsed() < Duration::from_secs(2), "{:?}", t.elapsed());
        std::fs::remove_dir_all(&m.root).unwrap();
    }

    /// The guest closes an exec's connection at once: the kernel took the VM down under it.
    fn drops_exec(req: &GuestRequest) -> Option<GuestResponse> {
        assert!(!matches!(req, GuestRequest::Exec { .. }), "the VM died under the exec");
        answer(req)
    }

    /// The real-VM drill's OOM: the exec's connection breaks (an early EOF) a moment before the
    /// VM process is gone. The caller hears work_machine_lost "oom" from the console, not a bare
    /// backend error.
    #[tokio::test]
    async fn an_exec_whose_vm_dies_just_after_its_connection_says_why() {
        let m =
            fake_machine_with("eof-oom", RunState::Running, &[], 0, Config::default(), drops_exec)
                .await;
        let dir = m.root.join("machines").join(&m.id);
        std::fs::write(dir.join("console.log"), "[ 3.1] Out of memory: Killed process 77 (sh)\n")
            .unwrap();
        let api = dir.join("api.sock");
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(300)).await;
            std::fs::remove_file(api).unwrap();
        });
        let t = Instant::now();
        let err = m.host.exec(&m.id, exec_echo()).await.unwrap_err();
        let VmdError::WorkMachineLost(lost) = &err else { panic!("{err}") };
        assert_eq!(lost.reason, LostReason::Oom);
        assert!(err.to_string().contains("twice the memory"), "{err}");
        assert!(t.elapsed() < BROKEN_CALL_GRACE, "{:?}", t.elapsed());
        std::fs::remove_dir_all(&m.root).unwrap();
    }

    /// A broken exec connection on a VM that stays up is a backend error after the grace, and the
    /// machine is not marked lost.
    #[tokio::test]
    async fn a_broken_exec_on_a_live_vm_stays_a_backend_error() {
        let m =
            fake_machine_with("eof-live", RunState::Running, &[], 0, Config::default(), drops_exec)
                .await;
        let err = m.host.exec(&m.id, exec_echo()).await.unwrap_err();
        assert!(matches!(err, VmdError::Backend(_)), "{err}");
        assert!(m.host.machine(&m.id).unwrap().lost.is_none());
        std::fs::remove_dir_all(&m.root).unwrap();
    }

    /// A slow command on a healthy guest is not lost: pings keep answering while exec runs.
    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn a_slow_exec_on_a_healthy_guest_is_not_lost() {
        fn slow(req: &GuestRequest) -> Option<GuestResponse> {
            if matches!(req, GuestRequest::Exec { .. }) {
                std::thread::sleep(Duration::from_millis(400));
            }
            answer(req)
        }
        let m = fake_machine_with("slow", RunState::Running, &[], 0, fast_watchdog(), slow).await;
        let (code, out, _, facts) = m.host.exec(&m.id, exec_echo()).await.unwrap();
        assert_eq!((code, out.as_slice()), (0, b"hi".as_slice()));
        assert!(facts.is_empty());
        assert!(m.host.get(&m.id).unwrap().lost.is_none());
        std::fs::remove_dir_all(&m.root).unwrap();
    }

    /// An exec the OOM killer ended says so beside its exit code.
    #[tokio::test]
    async fn an_oom_killed_command_says_so() {
        fn killed(req: &GuestRequest) -> Option<GuestResponse> {
            Some(match req {
                GuestRequest::Exec { .. } => GuestResponse::Exec {
                    exit_code: -1,
                    stdout: String::new(),
                    stderr: String::new(),
                    signal: Some(9),
                    oom_killed: true,
                    disk_full: false,
                },
                other => return answer(other),
            })
        }
        let k = fake_machine_with("oomkill2", RunState::Running, &[], 0, Config::default(), killed)
            .await;
        let (_, _, _, facts) = k.host.exec(&k.id, exec_echo()).await.unwrap();
        assert_eq!((facts.signal, facts.oom_killed), (Some(9), true));
        assert!(facts.note.as_deref().is_some_and(|n| n.contains("memory")), "{facts:?}");
        let mut out = json!({"exit_code": -1});
        crate::server::merge_facts(&mut out, &facts);
        assert_eq!(out["oom_killed"], true);
        assert!(k.host.get(&k.id).unwrap().lost.is_none(), "the machine itself is fine");
        std::fs::remove_dir_all(&k.root).unwrap();
    }

    /// The raw-output reply carries the same facts: an OOM kill is told on either path.
    #[tokio::test]
    async fn an_oom_killed_command_says_so_over_raw_output() {
        fn killed(req: &GuestRequest) -> Option<GuestResponse> {
            Some(match req {
                GuestRequest::Exec { raw_output: true, .. } => GuestResponse::ExecRaw {
                    exit_code: -1,
                    stdout_len: 0,
                    stderr_len: 0,
                    signal: Some(9),
                    oom_killed: true,
                    disk_full: true,
                },
                other => return answer(other),
            })
        }
        let cfg = Config { raw_guest_io: true, ..Config::default() };
        let k = fake_machine_with("oomkillraw", RunState::Running, &[], 0, cfg, killed).await;
        let (code, _, _, facts) = k.host.exec(&k.id, exec_echo()).await.unwrap();
        assert_eq!(
            (code, facts.signal, facts.oom_killed, facts.disk_full),
            (-1, Some(9), true, true)
        );
        std::fs::remove_dir_all(&k.root).unwrap();
    }

    #[test]
    fn ids_are_path_safe() {
        assert!(valid_name(&new_id("vm")));
    }
}

/// Raw guest I/O against a guest agent on a Unix socket: the real [`crate::proto::serve_one`]
/// for a current guest, and a hand-rolled older one that knows only base64.
#[cfg(test)]
mod raw_io_tests {
    use std::collections::HashMap as Map;
    use std::io::{Read, Write};
    use std::os::unix::net::UnixListener;

    use super::*;
    use crate::proto::{read_frame, serve_one, write_frame};

    type Files = Arc<Mutex<Map<String, Vec<u8>>>>;

    /// A guest as of this change: answers raw when asked, base64 when not.
    fn current_guest(req: GuestRequest, body: Vec<u8>, files: &Files) -> (GuestResponse, Vec<u8>) {
        let mut files = files.lock().unwrap();
        match req {
            GuestRequest::ReadFile { path, raw } => {
                let data = files.get(&path).cloned().unwrap_or_default();
                if raw {
                    (GuestResponse::FileRaw { len: data.len() as u64 }, data)
                } else {
                    (GuestResponse::File { data: B64.encode(data) }, Vec::new())
                }
            }
            GuestRequest::WriteFileRaw { path, .. } => {
                files.insert(path, body);
                (GuestResponse::Ok, Vec::new())
            }
            GuestRequest::WriteFile { path, data, .. } => {
                files.insert(path, B64.decode(data).unwrap());
                (GuestResponse::Ok, Vec::new())
            }
            GuestRequest::Exec { args, raw_output, .. } => {
                let out = args.join(" ").into_bytes();
                let err = b"warn".to_vec();
                if raw_output {
                    let head = GuestResponse::ExecRaw {
                        exit_code: 3,
                        stdout_len: out.len() as u64,
                        stderr_len: err.len() as u64,
                        signal: None,
                        oom_killed: false,
                        disk_full: false,
                    };
                    (head, [out, err].concat())
                } else {
                    let head = GuestResponse::Exec {
                        exit_code: 3,
                        stdout: B64.encode(out),
                        stderr: B64.encode(err),
                        signal: None,
                        oom_killed: false,
                        disk_full: false,
                    };
                    (head, Vec::new())
                }
            }
            _ => (GuestResponse::Ok, Vec::new()),
        }
    }

    /// The guest from before raw bodies, as its request type parses: no `raw` fields, no
    /// `write_file_raw`, every reply base64, an unparsed request refused unread.
    #[derive(Deserialize)]
    #[serde(tag = "op", rename_all = "snake_case")]
    enum OldRequest {
        ReadFile { path: String },
        WriteFile { path: String, data: String },
        Exec { args: Vec<String> },
    }

    fn older_guest(conn: &mut std::os::unix::net::UnixStream, files: &Files) {
        let req = match read_frame::<_, OldRequest>(conn) {
            Ok(r) => r,
            Err(e) => {
                let message = format!("bad request: {e}");
                let _ = write_frame(conn, &GuestResponse::Error { message });
                return;
            }
        };
        let mut files = files.lock().unwrap();
        let reply = match req {
            OldRequest::ReadFile { path } => GuestResponse::File {
                data: B64.encode(files.get(&path).cloned().unwrap_or_default()),
            },
            OldRequest::WriteFile { path, data } => {
                files.insert(path, B64.decode(data).unwrap());
                GuestResponse::Ok
            }
            OldRequest::Exec { args } => GuestResponse::Exec {
                exit_code: 3,
                stdout: B64.encode(args.join(" ")),
                stderr: B64.encode("warn"),
                signal: None,
                oom_killed: false,
                disk_full: false,
            },
        };
        let _ = write_frame(conn, &reply);
    }

    struct Rig {
        host: Arc<Host>,
        id: String,
        files: Files,
    }

    fn rig(name: &str, raw: bool, older: bool) -> Rig {
        let root =
            std::env::temp_dir().join(format!("cmux-vmd-raw-test-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let id = format!("vm-{name}");
        let dir = root.join("machines").join(&id);
        std::fs::create_dir_all(&dir).unwrap();
        let files: Files = Arc::default();
        let listener = UnixListener::bind(dir.join("v.sock")).unwrap();
        let guest_files = files.clone();
        std::thread::spawn(move || {
            for conn in listener.incoming() {
                let Ok(mut conn) = conn else { return };
                let files = guest_files.clone();
                std::thread::spawn(move || {
                    // Firecracker's vsock bridge: CONNECT <port>\n, then OK <n>\n.
                    let mut line = Vec::new();
                    let mut b = [0u8; 1];
                    while conn.read_exact(&mut b).is_ok() && b[0] != b'\n' {
                        line.push(b[0]);
                    }
                    conn.write_all(b"OK 1073741824\n").unwrap();
                    if older {
                        older_guest(&mut conn, &files);
                    } else {
                        let _ = serve_one(&mut conn, |r, body| current_guest(r, body, &files));
                    }
                });
            }
        });
        let host = Arc::new(Host {
            cfg: Config { root, raw_guest_io: raw, ..Config::default() },
            state: Mutex::new(State::default()),
            scope: cmux_scope::Scope::new("cmux-vmd raw io test"),
            warm_wanted: Arc::new(tokio::sync::Notify::new()),
        });
        let meta = MachineMeta {
            id: id.clone(),
            name: id.clone(),
            image: "default".into(),
            vcpus: 2,
            mem_mib: 1024,
            labels: BTreeMap::new(),
            egress: Egress::None,
            slot: 0,
            pid: 1,
            state: RunState::Running,
            from_snapshot: None,
            created_unix_ms: now_ms(),
            on_disk: false,
            state_since_ms: now_ms(),
            lost: None,
        };
        host.lock_state().machines.insert(id.clone(), meta);
        Rig { host, id, files }
    }

    fn exec_args(args: &[&str]) -> ExecRequest {
        ExecRequest {
            program: "echo".into(),
            args: args.iter().map(|a| (*a).to_owned()).collect(),
            timeout_ms: 5000,
            ..Default::default()
        }
    }

    /// Every byte value, so a lost or re-encoded byte shows.
    fn payload(n: usize) -> Vec<u8> {
        (0..n).map(|i| (i * 7 + i / 251) as u8).collect()
    }

    /// Every combination: raw on or off, against a current guest and an older one. The bytes
    /// that come back are the bytes that went in, every time.
    #[tokio::test]
    async fn files_and_exec_round_trip_raw_or_not_against_either_guest() {
        for (raw, older) in [(true, false), (true, true), (false, false), (false, true)] {
            let r = rig(&format!("combo-{raw}-{older}"), raw, older);
            let data = payload(300_000);
            r.host.write_file(&r.id, "/w/a.bin", &data, Some(0o600)).await.unwrap();
            assert_eq!(r.files.lock().unwrap()["/w/a.bin"], data, "raw={raw} older={older}");
            assert_eq!(r.host.read_file(&r.id, "/w/a.bin").await.unwrap(), data);
            let empty: Vec<u8> = Vec::new();
            r.host.write_file(&r.id, "/w/empty", &empty, None).await.unwrap();
            assert_eq!(r.host.read_file(&r.id, "/w/empty").await.unwrap(), empty);
            let (code, out, err, _) =
                r.host.exec(&r.id, exec_args(&["hi", "there"])).await.unwrap();
            assert_eq!((code, out.as_slice(), err.as_slice()), (3, &b"hi there"[..], &b"warn"[..]));
        }
    }

    /// The done-when's size: 5 MB back from the guest. Over a Unix socket here (Firecracker's
    /// vsock is measured on a host; see the PR), raw has to stay well inside its 100 ms budget.
    #[tokio::test]
    async fn a_5_mb_read_comes_back_whole() {
        let r = rig("five-mb", true, false);
        let data = payload(5 * 1024 * 1024);
        r.files.lock().unwrap().insert("/out/rg".into(), data.clone());
        let t = Instant::now();
        let got = r.host.read_file(&r.id, "/out/rg").await.unwrap();
        let took = t.elapsed();
        assert_eq!(got, data);
        eprintln!("5 MiB raw read over a unix socket: {took:?}");
    }

    #[test]
    fn only_the_older_guests_unknown_op_refusal_falls_back() {
        assert!(older_guest_refusal(
            "bad request: unknown variant `write_file_raw`, expected one of `ping`, `exec`"
        ));
        assert!(!older_guest_refusal("/w/a: Permission denied (os error 13)"));
        assert!(!older_guest_refusal("bad request body: raw body too large"));
    }
}
