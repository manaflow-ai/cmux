//! VM lifecycle on one host: images, machines, snapshots, forks, and their files on disk.
//!
//! Layout under the root (default `/var/lib/cmux-vmd`):
//!
//! ```text
//! images/<name>/{vmlinux, rootfs.ext4, boot_args?}
//! machines/<id>/{api.sock, v.sock, rootfs.ext4, console.log, meta.json}
//! (jailed: the chroot holds run/{api.sock, v.sock}; meta is jail-meta/<id>.json, outside it)
//! snapshots/<id>/{vmstate, mem, rootfs.ext4, meta.json}
//! ```
//!
//! Firecracker runs in each machine's directory (inside its network namespace), so the drive and
//! vsock paths baked into a snapshot are relative and every fork opens its own copies. Disks are
//! copied with `cp --reflink=auto`: instant on XFS or btrfs, a full copy elsewhere. Each
//! Firecracker is its own process group and its pid sits in `meta.json`, so a restarted daemon
//! reattaches to running VMs.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use anyhow::{Context, anyhow};
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as B64;
use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::health::{self, ExecFacts, Lost, Symptom};
use crate::net::{self, Egress, Slot};
mod capacity;
use crate::proto::{GuestRequest, GuestResponse};
use crate::{cmd, console, diskstate, fc, jail, vsock};
use capacity::contract_capacity;

pub mod lease;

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
    /// Pause a running machine after this many seconds with no guest call in flight or finished
    /// (exec, file read or write) and no create, fork or resume; 0 is off. A machine's own
    /// `cmux.vmd/idle-pause-seconds` label overrides it. The next guest call resumes it
    /// ([`Host::guest`]), so an agent's machine sleeps between its tool calls and wakes on the next.
    /// Only a caller that drives the guest through this API should opt in: work the guest starts
    /// on its own (a background build, a model stream it holds) does not count as activity.
    pub idle_pause_seconds: u64,
    /// Every pause writes the machine's memory to disk and ends its Firecracker, so a paused
    /// machine holds no RAM (resume then restores from disk). Off: a pause keeps the VM in RAM
    /// and only a full host writes paused machines out (`evict_paused`).
    pub pause_to_disk: bool,
    /// When a create or fork finds the memory budget spent, write the longest-paused in-memory
    /// machines to disk until it fits, instead of refusing with host_full.
    pub evict_paused: bool,
    /// A machine resumed from disk keeps KVM's dirty-page log, so its next write-out is a diff
    /// snapshot (only the pages it wrote since) merged onto the memory file it was loaded from,
    /// instead of all of its memory again. Off: every write-out is full.
    pub diff_pause: bool,
    /// Snapshots no template names and no machine maps are deleted once unused this long.
    pub snapshot_ttl: Option<Duration>,
    /// When snapshots plus machine files pass this many bytes on disk, unheld snapshots are
    /// deleted least recently used first (0: no bound). Machines are never deleted for space.
    pub disk_budget_bytes: u64,
    /// Pause a machine in memory the moment its guest starts waiting on a model call through the
    /// credential proxy ([`Host::model_wait_begin`]), and resume it before the reply is handed
    /// back ([`Host::model_wait_end`]): an agent's machine sleeps through every model turn, not
    /// only between tool calls. An exec blocked on that reply does not hold it awake.
    pub pause_on_model_wait: bool,
    /// Write a machine paused in memory out to disk once it has been paused this long, so a
    /// long idle frees its RAM; 0 is off. A short pause (a model turn, a gap between tool calls)
    /// stays in memory and resumes in milliseconds.
    pub disk_pause_seconds: u64,
    /// While a guest call is in flight, how often the host checks the machine's Firecracker is
    /// alive and pings its guest agent; a dead Firecracker or `watchdog_strikes` unanswered pings
    /// in a row end the call with `work_machine_lost` instead of letting it hang to its timeout.
    pub watchdog_interval: Duration,
    pub watchdog_ping_timeout: Duration,
    pub watchdog_strikes: u32,
    /// Run each Firecracker under the jailer: its own uid, chroot, mount namespace and cgroup
    /// with memory, CPU and pids limits ([`jail`]). None (the default) runs it as root in its
    /// network namespace.
    pub jail: Option<jail::Jail>,
    /// Per-machine abuse limits and egress pool (`net::Limits`); the default limits nothing.
    pub limits: net::Limits,
    /// Quarantine a machine whose dropped tcp/25 attempts in one abuse sweep reach this; 0 is off.
    pub quarantine_smtp: u64,
    /// Quarantine a machine whose new connections dropped over the rate limit in one abuse
    /// sweep reach this (a port scan or a flood); 0 is off.
    pub quarantine_rate: u64,
    /// File contents and exec output cross the vsock as raw bytes after the frame instead of
    /// base64 inside JSON ([`crate::proto`], "Raw bodies"). A guest from before raw bodies still
    /// answers: it ignores the ask and replies in base64, and a raw write it refuses is resent
    /// as base64. Off by default (`--raw-guest-io` turns it on).
    pub raw_guest_io: bool,
    /// Each machine's root drive bandwidth cap in MB/s (Firecracker `rate_limiter`); 0 is off.
    pub disk_mbps: u32,
    /// Each machine's root drive operations-per-second cap; 0 is off.
    pub disk_iops: u32,
    /// MiB the root filesystem keeps free once every sparse disk is full; 0 is off (S6).
    pub disk_reserve_mib: u64,
    /// Leases (RFD 0100 §6, [`lease`]): a running machine the hub has not renewed for this long
    /// is paused to disk and kept. None (the default) is off.
    pub lease_grace: Option<Duration>,
    /// Creates restore a base snapshot of a freshly booted machine of the same image and shape
    /// instead of cold-booting (`--boot-from-base`, [`boot_base`]).
    pub boot_from_base: bool,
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
            diff_pause: true,
            snapshot_ttl: None,
            disk_budget_bytes: 0,
            idle_pause_seconds: 2,
            pause_on_model_wait: true,
            disk_pause_seconds: 120,
            watchdog_interval: health::WATCHDOG_INTERVAL,
            watchdog_ping_timeout: health::WATCHDOG_PING_TIMEOUT,
            watchdog_strikes: health::WATCHDOG_STRIKES,
            jail: None,
            limits: net::Limits::default(),
            quarantine_smtp: 0,
            quarantine_rate: 0,
            raw_guest_io: false,
            disk_mbps: 0,
            disk_iops: 0,
            disk_reserve_mib: 0,
            lease_grace: None,
            boot_from_base: false,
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
    /// Its running Firecracker was loaded from `pause/` with dirty pages tracked and has made no
    /// snapshot since, so `pause/mem` plus a diff is its memory: the next write-out is a diff.
    #[serde(default)]
    pub dirty_base: bool,
    /// It has been written out at least once, so its memory is its own `pause/mem`, not the
    /// snapshot it was forked from: that snapshot no longer holds it up.
    #[serde(default)]
    pub own_mem: bool,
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

mod paths;
mod snapshot;

mod boot_base;
pub use boot_base::BASE_LABEL;
mod disk_reserve;
mod drain;
mod lost;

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
    /// When a fork last read it, ms since the Unix epoch (0: never; the collector then counts
    /// from `created_unix_ms`).
    #[serde(default)]
    pub last_used_unix_ms: u64,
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
    /// Forks reading each snapshot right now; the collector leaves those alone.
    snap_readers: HashMap<String, usize>,
    /// What the last collection did, for `GET /v1/host`.
    gc_last: serde_json::Value,
    /// Killed Firecrackers still tearing down, by slot: each holds its slot's tap until it exits.
    exiting: HashMap<u16, cmd::Exiting>,
    /// Model calls through the credential proxy in flight per machine ([`Host::model_wait_begin`]).
    model_waiting: HashMap<String, u32>,
    /// Machines paused because they wait on a model; the reply resumes only these.
    model_paused: BTreeSet<String>,
    /// When the hub last renewed each machine's lease, ms since the epoch ([`lease`]).
    lease_renewed: HashMap<String, u64>,
    /// What the last lease sweep did, for `GET /v1/leases`.
    lease_last: serde_json::Value,
    /// Base snapshots per `image@VCPUSxMEM` ([`boot_base`]), as in `<root>/bases.json`.
    bases: BTreeMap<String, boot_base::Base>,
    /// Shapes whose base is being baked now.
    baking: BTreeSet<String>,
}

/// How long a start waits for the slot's previous Firecracker to exit.
const SLOT_SETTLE: Duration = Duration::from_secs(60);

/// The label that sets one machine's idle-pause window in seconds (0 or unparseable: the host's).
pub const IDLE_PAUSE_LABEL: &str = "cmux.vmd/idle-pause-seconds";

/// Whether `id` counts as busy for idle pause: a guest call in flight, unless the machine is
/// waiting on a model, since an exec blocked on a model reply is not work.
fn busy(st: &State, id: &str) -> bool {
    st.inflight.contains_key(id) && !st.model_waiting.contains_key(id)
}

/// How often the idle-pause sweep looks.
mod abuse;
mod boot;
mod disk_limit;
pub use abuse::{ABUSE_SWEEP, QUARANTINE_LABEL};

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

/// A fork reading snapshot `sid`; the collector skips it until this drops.
struct SnapReader<'a> {
    host: &'a Host,
    sid: &'a str,
}

impl Drop for SnapReader<'_> {
    fn drop(&mut self) {
        let mut st = self.host.lock_state();
        if let Some(n) = st.snap_readers.get_mut(self.sid) {
            *n = n.saturating_sub(1);
            if *n == 0 {
                st.snap_readers.remove(self.sid);
            }
        }
    }
}

/// How often the snapshot collector looks, when a TTL or disk budget is set.
const GC_EVERY: Duration = Duration::from_secs(60);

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

/// A jailed machine's directory Firecracker writes a snapshot into, before it moves out.
const SNAPSHOT_OUT: &str = "snapshot-out";

async fn copy_out(src: PathBuf, dst: PathBuf) -> Result<()> {
    Ok(tokio::task::spawn_blocking(move || jail::copy_out(&src, &dst))
        .await
        .map_err(anyhow::Error::from)??)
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
        if cfg.jail.is_some() {
            use std::os::unix::fs::PermissionsExt as _;
            tokio::fs::create_dir_all(jail::machines_base(&cfg.root, &cfg.firecracker)).await?;
            tokio::fs::create_dir_all(jail::meta_dir(&cfg.root)).await?;
            // Jailed uids never need the root: each sees only its own chroot.
            tokio::fs::set_permissions(&cfg.root, std::fs::Permissions::from_mode(0o700)).await?;
        }
        net::init_host(cfg.ipv6, &cfg.limits).await?;
        let host = Arc::new(Self {
            cfg,
            state: Mutex::new(State::default()),
            scope: cmux_scope::Scope::new("cmux-vmd host"),
            warm_wanted: Arc::new(tokio::sync::Notify::new()),
        });
        host.reattach().await?;
        host.load_bases().await;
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
                host.write_out_long_paused(now_ms()).await;
            }
        });
        if host.cfg.snapshot_ttl.is_some() || host.cfg.disk_budget_bytes > 0 {
            let weak = Arc::downgrade(&host);
            host.scope.spawn_until_cancelled("snapshot-gc", async move {
                loop {
                    let Some(host) = weak.upgrade() else { return };
                    host.gc().await;
                    drop(host);
                    tokio::time::sleep(GC_EVERY).await;
                }
            });
        }
        abuse::spawn_sweep(&host);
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
        let weak = Arc::downgrade(&host);
        host.scope.spawn_until_cancelled("leases", async move {
            loop {
                tokio::time::sleep(lease::LEASE_SWEEP).await;
                let Some(host) = weak.upgrade() else { return };
                if host.leases_wanted() {
                    host.sweep_leases(now_ms()).await;
                }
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
        if let Some(j) = &self.cfg.jail {
            // Slots of deleted machines whose cgroup outlived them: free once it is gone.
            for (id, slot) in jail::holds(&self.cfg.root) {
                match j.remove_cgroup(&id).await {
                    true => jail::clear_hold(&self.cfg.root, &id),
                    false => drop(self.lock_state().slots.insert(slot)),
                }
            }
        }
        let mut dirs = tokio::fs::read_dir(self.machines_base()).await?;
        while let Some(e) = dirs.next_entry().await? {
            let dir = match self.cfg.jail {
                Some(_) => e.path().join("root"),
                None => e.path(),
            };
            // Jailed, meta sits outside the chroot. A chroot with it inside is from before that
            // layout (sockets at its top, not in `run/`): its meta is the jail's to forge, so it
            // is neither adopted nor killed; its slot stays taken and an operator removes it.
            let meta_file = match (&self.cfg.jail, e.file_name().to_str()) {
                (Some(_), Some(id)) => self.meta_path(id),
                _ => dir.join("meta.json"),
            };
            let bytes = tokio::fs::read(&meta_file).await.ok();
            if bytes.is_none() && self.cfg.jail.is_some() {
                if let Ok(b) = tokio::fs::read(dir.join("meta.json")).await
                    && let Ok(m) = serde_json::from_slice::<MachineMeta>(&b)
                {
                    eprintln!("cmux-vmd: {} has the old jail layout; left as is", dir.display());
                    self.lock_state().slots.insert(m.slot);
                }
                continue;
            }
            let meta = bytes.and_then(|b| serde_json::from_slice::<MachineMeta>(&b).ok());
            let found = match &meta {
                Some(m) => Some(classify(
                    m,
                    cmd::firecracker_pid(&self.api_sock(&dir)).await,
                    &dir.join(PAUSE_DIR),
                )),
                None => None,
            };
            match (meta, found) {
                (Some(meta), Some(Found::Running)) => {
                    // A write-out the last daemon finished but never took: the VM went on
                    // running, so those files are stale.
                    let _ = tokio::fs::remove_dir_all(e.path().join(PAUSE_NEXT_DIR)).await;
                    net::apply_egress(&Slot { n: meta.slot }, &meta.egress).await?;
                    if meta.labels.contains_key(QUARANTINE_LABEL) {
                        net::quarantine(&Slot { n: meta.slot }).await?;
                    }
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
                    if meta.labels.contains_key(QUARANTINE_LABEL) {
                        net::quarantine(&slot).await?;
                    }
                    let mut st = self.lock_state();
                    st.slots.insert(meta.slot);
                    st.machines.insert(meta.id.clone(), meta);
                }
                (Some(mut meta), Some(Found::Dead))
                    if e.path().join(PAUSE_NEXT_DIR).join(diskstate::COMPLETE).is_file() =>
                {
                    // The last daemon wrote this machine out, stopped its Firecracker and went
                    // away before recording it: finish the write-out and keep it, paused on disk.
                    let dir = e.path();
                    let finished = tokio::task::spawn_blocking(move || {
                        diskstate::finish_write_out(&dir.join(PAUSE_NEXT_DIR), &dir.join(PAUSE_DIR))
                    })
                    .await?;
                    if let Err(err) = finished {
                        eprintln!(
                            "cmux-vmd: machine {}: finishing its write-out failed ({err}); removing it",
                            meta.id
                        );
                        let _ = net::teardown(&Slot { n: meta.slot }).await;
                        let _ = tokio::fs::remove_dir_all(e.path()).await;
                        continue;
                    }
                    meta.state = RunState::Paused;
                    meta.on_disk = true;
                    meta.own_mem = true;
                    meta.dirty_base = false;
                    meta.pid = 0;
                    meta.state_since_ms = now_ms();
                    write_json(&e.path().join("meta.json"), &meta)
                        .await
                        .map_err(|e| anyhow!("{e}"))?;
                    net::setup(&Slot { n: meta.slot }, &meta.egress).await?;
                    eprintln!("cmux-vmd: machine {}: finished an interrupted write-out", meta.id);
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
                    self.kill_vmm(&meta.id, &dir, 0).await;
                    if !self.remove_machine_files(&dir, Some(meta.slot)).await {
                        // Its cgroup outlived it: keep the slot (its uid) off other machines.
                        self.lock_state().slots.insert(meta.slot);
                    }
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
            let Some(m) = st.machines.values_mut().find(|m| m.pid == pid) else { continue };
            eprintln!("cmux-vmd: firecracker {pid} of machine {} exited", m.id);
            // A running machine whose VM ended on its own is lost: say why from its console.
            if m.state == RunState::Running && m.lost.is_none() {
                let console = tail(&self.machine_dir(&m.id).join("console.log"), 16 * 1024);
                let lost = Lost::new(&m.id, Symptom::ProcessGone, &console, None, now_ms());
                eprintln!(
                    "cmux-vmd: machine {} lost ({}): {}",
                    m.id,
                    lost.reason.as_str(),
                    lost.message
                );
                m.lost = Some(lost);
                if let Ok(b) = serde_json::to_vec_pretty(&*m) {
                    let meta = self.meta_path(&m.id);
                    let tmp = meta.with_extension("json.tmp");
                    let _ = std::fs::write(&tmp, b).and_then(|()| std::fs::rename(&tmp, &meta));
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

    /// Diff write-outs are on (`--no-diff-pause` turns them off) and the host is not jailed:
    /// a diff is merged onto `pause/mem` by root, and a jailed VMM's files are not root's to
    /// read through until sealed, so a jailed host writes every pause in full.
    fn diff_pause(&self) -> bool {
        self.cfg.diff_pause && self.cfg.jail.is_none()
    }

    /// Kill machine `id`'s Firecracker behind `dir` ([`Host::kill_vmm`] when jailed); one still
    /// exiting is held against `slot`, so the next start there waits for its tap device.
    async fn kill_in_slot(&self, id: Option<&str>, dir: &Path, pid: u32, slot: u16) {
        // Out of the reaper's set first: a Firecracker ended on purpose is not a lost machine.
        self.lock_state().children.remove(&pid);
        if let (Some(id), Some(_)) = (id, &self.cfg.jail) {
            self.kill_vmm(id, dir, pid).await;
            return;
        }
        if pid == 0 {
            return;
        }
        if let Some(e) = cmd::kill_firecracker(&self.api_sock(dir), pid).await {
            eprintln!(
                "cmux-vmd: firecracker {pid} in slot {slot} still exiting; the next start there waits"
            );
            self.lock_state().exiting.insert(slot, e);
        }
    }

    /// Wait for the slot's previous Firecracker to exit: until it has, its tap device is busy and
    /// a new Firecracker there fails with EBUSY.
    async fn settle_slot(&self, slot: u16) -> Result<()> {
        let Some(e) = self.lock_state().exiting.remove(&slot) else { return Ok(()) };
        if e.wait(SLOT_SETTLE).await {
            return Ok(());
        }
        let pid = e.pid();
        self.lock_state().exiting.insert(slot, e);
        Err(anyhow!(
            "the previous firecracker in slot {slot} (pid {pid}) has not exited after {} s; try again",
            SLOT_SETTLE.as_secs()
        )
        .into())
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
            "disk_reserve_mib": self.cfg.disk_reserve_mib,
            "pause_to_disk": self.cfg.pause_to_disk,
            "evict_paused": self.cfg.evict_paused,
            "diff_pause": self.cfg.diff_pause,
            "gc": {
                "snapshot_ttl_secs": self.cfg.snapshot_ttl.map(|d| d.as_secs()),
                "disk_budget_bytes": self.cfg.disk_budget_bytes,
                "last": st.gc_last,
            },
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

    /// Snapshot ids a template file under `<root>/ownhost/templates` names.
    fn template_snapshots(&self) -> HashSet<String> {
        std::fs::read_dir(self.cfg.root.join("ownhost").join("templates"))
            .map(|it| {
                it.flatten()
                    .filter_map(|e| std::fs::read_to_string(e.path()).ok())
                    .map(|s| s.trim().to_owned())
                    .collect()
            })
            .unwrap_or_default()
    }

    /// Delete the snapshots [`diskstate::plan_gc`] picks under `snapshot_ttl` and
    /// `disk_budget_bytes`. Held: one a template names, one a machine still maps (forked from it
    /// and never written out), one a fork is reading. Machines are never deleted for space.
    pub async fn gc(&self) -> serde_json::Value {
        let pinned = self.template_snapshots();
        let root = self.cfg.root.clone();
        let (snaps, ids) = {
            let st = self.lock_state();
            let mapped: HashSet<&str> = st
                .machines
                .values()
                .filter(|m| !m.on_disk && !m.own_mem)
                .filter_map(|m| m.from_snapshot.as_deref())
                .collect();
            let snaps: Vec<(String, u64, bool)> = st
                .snapshots
                .values()
                .map(|s| {
                    let held = pinned.contains(&s.id)
                        || mapped.contains(s.id.as_str())
                        || st.snap_readers.contains_key(&s.id);
                    (s.id.clone(), s.last_used_unix_ms.max(s.created_unix_ms), held)
                })
                .collect();
            let ids: Vec<String> = st.machines.keys().cloned().collect();
            (snaps, ids)
        };
        let sizes = tokio::task::spawn_blocking(move || {
            let snaps: Vec<diskstate::SnapUse> = snaps
                .into_iter()
                .map(|(id, used, held)| diskstate::SnapUse {
                    bytes: diskstate::allocated_bytes(&root.join("snapshots").join(&id)),
                    id,
                    last_used_ms: used,
                    held,
                })
                .collect();
            let machines: u64 = ids
                .iter()
                .map(|id| diskstate::allocated_bytes(&root.join("machines").join(id)))
                .sum();
            (snaps, machines)
        })
        .await;
        let Ok((snaps, machine_bytes)) = sizes else { return serde_json::Value::Null };
        let ttl_ms =
            self.cfg.snapshot_ttl.map(|d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX));
        let doomed =
            diskstate::plan_gc(&snaps, now_ms(), ttl_ms, self.cfg.disk_budget_bytes, machine_bytes);
        let mut deleted = Vec::new();
        for sid in doomed {
            // Re-check under the lock: a fork may have started reading it since.
            let gone = {
                let mut st = self.lock_state();
                if st.snap_readers.contains_key(&sid) { None } else { st.snapshots.remove(&sid) }
            };
            if gone.is_some() {
                match tokio::fs::remove_dir_all(self.snapshot_dir(&sid)).await {
                    Ok(()) => deleted.push(sid),
                    Err(e) => eprintln!("cmux-vmd: gc: removing snapshot {sid}: {e}"),
                }
            }
        }
        if !deleted.is_empty() {
            eprintln!("cmux-vmd: gc deleted snapshots {}", deleted.join(", "));
        }
        let total: u64 = machine_bytes + snaps.iter().map(|s| s.bytes).sum::<u64>();
        let report = json!({
            "at_unix_ms": now_ms(), "deleted": deleted, "disk_bytes_before": total,
            "held": snaps.iter().filter(|s| s.held).count(),
        });
        self.lock_state().gc_last = report.clone();
        report
    }

    pub fn snapshots(&self) -> Vec<SnapshotMeta> {
        let mut v: Vec<_> = self.lock_state().snapshots.values().cloned().collect();
        v.sort_by_key(|s| s.created_unix_ms);
        v
    }

    /// Start Firecracker for machine `id` inside `slot`'s namespace; returns its pid once the API
    /// socket is up.
    async fn spawn_firecracker(
        &self,
        dir: &Path,
        slot: &Slot,
        vcpus: u8,
        mem_mib: u32,
    ) -> Result<u32> {
        self.settle_slot(slot.n).await?;
        let log = console::open(&dir.join("console.log"))?;
        let api_arg = match self.cfg.jail {
            Some(_) => "run/api.sock",
            None => "api.sock",
        };
        let fc_args = ["--api-sock", api_arg, "--level", "Warning"];
        let mut c = match &self.cfg.jail {
            None => {
                let mut c = cmux_process::Command::new("ip");
                c.args(["netns", "exec", &slot.netns()]).arg(&self.cfg.firecracker).args(fc_args);
                c
            }
            Some(j) => {
                // The chroot is the machine directory. It stays root's (0755), so the jail can't
                // put a name in it that root later opens; its uid gets `run/` (its sockets) and
                // the files it writes (the disk, a snapshot's out dir), each by fd, never through
                // a symlink, never a linked-in shared file.
                let uid = j.uid(slot.n);
                let run = dir.join(jail::RUN_DIR);
                match std::fs::create_dir(&run) {
                    Err(e) if e.kind() != std::io::ErrorKind::AlreadyExists => {
                        return Err(e.into());
                    }
                    _ => {}
                }
                jail::own(&run, uid)?;
                // The jailer creates its device nodes and `firecracker.pid` on every start and
                // refuses one already there (EEXIST), so a second spawn in the same chroot, a resume
                // from disk, never came up. Those are the jailer's alone: drop them before each start.
                jail::clear_jailer_leftovers(dir)?;
                for f in ["rootfs.ext4", SNAPSHOT_OUT] {
                    match jail::own(&dir.join(f), uid) {
                        Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e.into()),
                        _ => {}
                    }
                }
                let id = dir
                    .parent()
                    .and_then(|p| p.file_name())
                    .and_then(|n| n.to_str())
                    .ok_or_else(|| anyhow!("bad chroot {}", dir.display()))?;
                let mut c = cmux_process::Command::new(&j.jailer);
                c.args(j.args(
                    id,
                    &self.cfg.firecracker,
                    &jail::chroot_base(&self.cfg.root),
                    &Path::new("/var/run/netns").join(slot.netns()),
                    slot.n,
                    vcpus,
                    mem_mib,
                    &fc_args,
                ));
                c
            }
        };
        c.current_dir(dir)
            .stdin(cmux_process::Stdio::null())
            .stdout(log.try_clone()?)
            .stderr(log)
            .process_group(0);
        // Until its API socket is up the handle owns it: an early return drops (ends) it.
        let mut child = c.spawn().context("spawn firecracker")?;
        let pid = child.id();
        let sock = self.api_sock(dir);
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
                    self.remove_machine_files(&dir, None).await;
                    return Err(e);
                }
            },
        };
        match built {
            Ok(()) => Ok((dir, slot)),
            Err(e) => {
                let _ = net::teardown(&slot).await;
                self.free_slot(slot.n);
                self.remove_machine_files(&dir, Some(slot.n)).await;
                Err(e.into())
            }
        }
    }

    async fn abandon(&self, dir: &Path, slot: &Slot, pid: Option<u32>) {
        if let Some(pid) = pid {
            let id = dir.parent().and_then(|p| p.file_name()).and_then(|n| n.to_str());
            self.kill_in_slot(id, dir, pid, slot.n).await;
        }
        let _ = net::teardown(slot).await;
        // A slot is its jail uid: free it only once that uid's cgroup is gone.
        if self.remove_machine_files(dir, Some(slot.n)).await {
            self.free_slot(slot.n);
        }
    }

    /// Make a machine from an image: from the shape's base snapshot with `--boot-from-base` once
    /// one is baked (timing then has `"boot": "base"` and the fork's fields), else a cold boot.
    pub async fn create(
        self: &Arc<Self>,
        req: CreateRequest,
    ) -> Result<(MachineMeta, serde_json::Value)> {
        if self.cfg.boot_from_base {
            let image = req.image.clone().unwrap_or_else(|| self.cfg.default_image.clone());
            if valid_name(&image) {
                let vcpus = req.vcpus.unwrap_or(self.cfg.default_vcpus).clamp(1, 32);
                let mem_mib =
                    req.mem_mib.unwrap_or(self.cfg.default_mem_mib).clamp(128, 256 * 1024);
                if let Some(made) = self.create_from_base(&req, &image, vcpus, mem_mib).await {
                    return Ok(made);
                }
            }
        }
        self.create_cold(req).await
    }

    /// Cold-boot a machine from an image. Timing: `boot_ms` runs from the first API call to the
    /// guest agent's first answer.
    pub async fn create_cold(
        &self,
        req: CreateRequest,
    ) -> Result<(MachineMeta, serde_json::Value)> {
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
        if let Err(e) = self.copy_checked(&image_dir.join("rootfs.ext4"), &dir).await {
            self.abandon(&dir, &slot, None).await;
            return Err(e);
        }
        let kernel = match self.fc_input(&dir, &image_dir.join("vmlinux"), "vmlinux").await {
            Ok(k) => k,
            Err(e) => {
                self.abandon(&dir, &slot, None).await;
                return Err(e);
            }
        };
        let disk_ms = ms(t);
        let pid = match self.spawn_firecracker(&dir, &slot, vcpus, mem_mib).await {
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
        let api = self.api_sock(&dir);
        let booted = async {
            self.boot_calls(&api, &kernel, boot_args.trim(), vcpus, mem_mib, &id).await?;
            vsock::wait_ready(&self.vsock_path(&dir), self.cfg.boot_timeout).await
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
            dirty_base: false,
            own_mem: false,
            lost: None,
        };
        write_json(&self.meta_path(&id), &meta).await?;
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
        write_json(&self.meta_path(id), &meta).await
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
        self.pause_locked(id, to_disk).await
    }

    /// Pause a machine, writing it out when `to_disk`; the caller holds its machine lock.
    async fn pause_locked(&self, id: &str, to_disk: bool) -> Result<serde_json::Value> {
        let m = self.machine(id)?;
        if to_disk {
            return self.write_out(id, &m).await;
        }
        let t = Instant::now();
        fc::call(
            &self.api_sock(&self.machine_dir(id)),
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
    /// Firecracker is stopped only after that, so a failure leaves the machine as it was. A
    /// machine loaded from `pause/` with dirty pages tracked (`dirty_base`) writes a diff, which
    /// is merged onto `pause/mem` once Firecracker is gone; a refused diff falls back to full.
    async fn write_out(&self, id: &str, m: &MachineMeta) -> Result<serde_json::Value> {
        let dir = self.machine_dir(id);
        let api = self.api_sock(&dir);
        let next = dir.join(PAUSE_NEXT_DIR);
        let t = Instant::now();
        let was_running = m.state == RunState::Running;
        if was_running {
            fc::call(&api, "PATCH", "/vm", Some(&json!({"state": "Paused"}))).await?;
        }
        let pause_ms = ms(t);
        let t = Instant::now();
        let pause = dir.join(PAUSE_DIR);
        let diff_ok = self.diff_pause() && m.dirty_base && pause.join("mem").is_file();
        let written = async {
            let _ = tokio::fs::remove_dir_all(&next).await;
            tokio::fs::create_dir_all(&next).await?;
            // Jailed, the VMM writes as its own uid, inside its chroot.
            if let Some(j) = &self.cfg.jail {
                jail::own(&next, j.uid(m.slot))?;
            }
            let mut kind = "full";
            if diff_ok {
                let diff = fc::call(&api, "PUT", "/snapshot/create", Some(&json!({
                    "snapshot_type": "Diff",
                    "snapshot_path": self.fc_path(&dir, &next.join("vmstate")),
                    "mem_file_path": self.fc_path(&dir, &next.join(diskstate::MEM_DIFF)),
                }))).await;
                match diff {
                    Ok(_) => kind = "diff",
                    Err(e) => {
                        eprintln!("cmux-vmd: machine {id}: diff write-out refused ({e:#}); writing it in full");
                        let _ = tokio::fs::remove_file(next.join(diskstate::MEM_DIFF)).await;
                    }
                }
            }
            if kind == "full" {
                fc::call(&api, "PUT", "/snapshot/create", Some(&json!({
                    "snapshot_type": "Full",
                    "snapshot_path": self.fc_path(&dir, &next.join("vmstate")),
                    "mem_file_path": self.fc_path(&dir, &next.join("mem")),
                }))).await?;
            }
            tokio::fs::write(next.join(diskstate::COMPLETE), b"").await?;
            Ok::<_, VmdError>(kind)
        }
        .await;
        let kind = *written.as_ref().unwrap_or(&"full");
        let written = written.map(|_| ());
        let written_bytes = diskstate::allocated_bytes(&next.join(if kind == "diff" {
            diskstate::MEM_DIFF
        } else {
            "mem"
        }));
        if let Err(e) = written {
            let _ = tokio::fs::remove_dir_all(&next).await;
            if was_running {
                let _ = fc::call(&api, "PATCH", "/vm", Some(&json!({"state": "Resumed"}))).await;
            }
            return Err(e);
        }
        let write_ms = ms(t);
        self.kill_in_slot(Some(id), &dir, m.pid, m.slot).await;
        if cmd::firecracker_pid(&api).await.is_some() {
            let _ = tokio::fs::remove_dir_all(&next).await;
            if was_running {
                let _ = fc::call(&api, "PATCH", "/vm", Some(&json!({"state": "Resumed"}))).await;
            }
            return Err(anyhow!("firecracker for {id} would not stop; left it in memory").into());
        }
        // The jailer leaves the cgroup behind; the resume's jailer makes a fresh one.
        if let Some(j) = &self.cfg.jail {
            j.remove_cgroup(id).await;
        }
        let t = Instant::now();
        let (n2, p2) = (next.clone(), pause.clone());
        tokio::task::spawn_blocking(move || diskstate::finish_write_out(&n2, &p2))
            .await
            .map_err(anyhow::Error::from)?
            .map_err(anyhow::Error::from)?;
        let merge_ms = ms(t);
        for s in [self.api_sock(&dir), self.vsock_path(&dir)] {
            let _ = tokio::fs::remove_file(s).await;
        }
        let mem_bytes = std::fs::metadata(pause.join("mem")).map(|f| f.len()).unwrap_or(0);
        let meta = {
            let mut st = self.lock_state();
            let mm = st.machines.get_mut(id).ok_or(VmdError::MachineNotFound)?;
            mm.state = RunState::Paused;
            mm.on_disk = true;
            mm.own_mem = true;
            mm.dirty_base = false;
            mm.pid = 0;
            mm.state_since_ms = now_ms();
            mm.clone()
        };
        write_json(&self.meta_path(id), &meta).await?;
        // The VMM that wrote it is gone (its whole cgroup): give the image back to root, read
        // only. A refusal (a symlink or hard link it planted) leaves the machine on disk with the
        // image still the jail's: its resume reads it inside the jail, and a snapshot of it goes
        // through `jail::copy_out`, which refuses the same links, so root never reads through one.
        if self.cfg.jail.is_some()
            && let Err(e) = jail::seal_dir(&pause, &["vmstate", "mem"])
        {
            eprintln!("cmux-vmd: sealing the pause image of {id}: {e:#}");
        }
        Ok(json!({
            "pause_ms": pause_ms, "write_ms": write_ms, "merge_ms": merge_ms, "mem_bytes": mem_bytes,
            "snapshot_type": kind, "written_bytes": written_bytes, "on_disk": true,
        }))
    }

    pub async fn resume(&self, id: &str) -> Result<serde_json::Value> {
        let lock = self.machine_lock(id);
        let _g = lock.lock().await;
        let m = self.machine(id)?;
        if m.state == RunState::Running {
            return Err(VmdError::InvalidState { operation: "resume", state: "running" });
        }
        self.refuse_if_draining()?; // even in memory: a draining host is about to reboot
        self.lock_state().model_paused.remove(id);
        // resume_locked restores from disk when the machine was written out.
        self.resume_locked(id).await
    }

    /// Resume a paused machine (from memory, or from disk when it was written out) and mark it
    /// active, so the idle sweep counts from now; the caller holds its machine lock.
    async fn resume_locked(&self, id: &str) -> Result<serde_json::Value> {
        let m = self.machine(id)?;
        let resumed = if m.on_disk {
            self.resume_from_disk(id, &m).await
        } else {
            self.resume_in_memory(id).await
        };
        if resumed.is_ok() {
            self.lock_state().last_active.insert(id.to_owned(), Instant::now());
        }
        resumed
    }

    async fn resume_in_memory(&self, id: &str) -> Result<serde_json::Value> {
        let t = Instant::now();
        fc::call(
            &self.api_sock(&self.machine_dir(id)),
            "PATCH",
            "/vm",
            Some(&json!({"state": "Resumed"})),
        )
        .await?;
        let resume_ms = ms(t);
        self.set_state(id, RunState::Running).await?;
        let clock = sync_clock(&self.vsock_path(&self.machine_dir(id))).await;
        Ok(json!({"resume_ms": resume_ms, "clock": clock}))
    }

    /// Start a new Firecracker in the machine's own directory and slot and load `pause/`. On
    /// failure the machine stays paused on disk. The caller holds its lock.
    async fn resume_from_disk(&self, id: &str, m: &MachineMeta) -> Result<serde_json::Value> {
        let _held = self.reserve_evicting(m.mem_mib).await?;
        let dir = self.machine_dir(id);
        let pause = dir.join(PAUSE_DIR);
        let slot = Slot { n: m.slot };
        for s in [self.api_sock(&dir), self.vsock_path(&dir)] {
            let _ = tokio::fs::remove_file(s).await;
        }
        let t = Instant::now();
        let pid = self.spawn_firecracker(&dir, &slot, m.vcpus, m.mem_mib).await?;
        let api = self.api_sock(&dir);
        let restored = async {
            fc::call(
                &api,
                "PUT",
                "/snapshot/load",
                Some(&json!({
                    "snapshot_path": self.fc_path(&dir, &pause.join("vmstate")),
                    "mem_backend": {"backend_type": "File", "backend_path": self.fc_path(&dir, &pause.join("mem"))},
                    "track_dirty_pages": self.diff_pause(),
                    "resume_vm": false,
                })),
            )
            .await?;
            fc::call(&api, "PUT", "/mmds", Some(&mmds_data(id))).await?;
            fc::call(&api, "PATCH", "/vm", Some(&json!({"state": "Resumed"}))).await?;
            let restore_ms = ms(t);
            vsock::wait_ready(&self.vsock_path(&dir), DISK_RESUME_READY)
                .await
                .context("guest agent never answered after resume from disk")?;
            Ok::<_, anyhow::Error>(restore_ms)
        }
        .await;
        let restore_ms = match restored {
            Ok(r) => r,
            Err(e) => {
                let console = tail(&dir.join("console.log"), 2000);
                self.kill_in_slot(Some(id), &dir, pid, m.slot).await;
                if let Some(j) = &self.cfg.jail {
                    j.remove_cgroup(id).await;
                }
                return Err(e
                    .context(format!("resume from disk failed; console tail:\n{console}"))
                    .into());
            }
        };
        let ready_ms = ms(t);
        let clock = sync_clock(&self.vsock_path(&dir)).await;
        let meta = {
            let mut st = self.lock_state();
            let mm = st.machines.get_mut(id).ok_or(VmdError::MachineNotFound)?;
            mm.state = RunState::Running;
            mm.on_disk = false;
            mm.dirty_base = self.diff_pause();
            mm.pid = pid;
            mm.state_since_ms = now_ms();
            mm.clone()
        };
        write_json(&self.meta_path(id), &meta).await?;
        // The memory file is MAP_PRIVATE-mapped by the new Firecracker; `pause/` stays until the
        // next write-out replaces it or the machine is deleted.
        Ok(
            json!({"resume_ms": restore_ms, "ready_ms": ready_ms, "from_disk": true, "clock": clock}),
        )
    }

    pub async fn delete(&self, id: &str) -> Result<()> {
        let lock = self.machine_lock(id);
        let _g = lock.lock().await;
        let m = self.machine(id)?;
        self.kill_in_slot(Some(id), &self.machine_dir(id), m.pid, m.slot).await;
        let slot = Slot { n: m.slot };
        let _ = net::teardown(&slot).await;
        let gone = if self.cfg.jail.is_some() {
            self.remove_machine_files(&self.machine_dir(id), Some(m.slot)).await
        } else {
            tokio::fs::remove_dir_all(self.machine_dir(id)).await.or_else(|e| {
                if e.kind() == std::io::ErrorKind::NotFound { Ok(()) } else { Err(e) }
            })?;
            true
        };
        let mut st = self.lock_state();
        st.machines.remove(id);
        if gone {
            st.slots.remove(&m.slot);
        } else {
            eprintln!("cmux-vmd: cgroup of {id} outlived it; slot {} stays taken", m.slot);
        }
        st.locks.remove(id);
        st.last_active.remove(id);
        st.inflight.remove(id);
        st.model_waiting.remove(id);
        st.model_paused.remove(id);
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
        let uds = self.vsock_path(&dir);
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
            let t = self.resume_locked(id).await.map_err(|e| match e {
                VmdError::Backend(e) => {
                    VmdError::Backend(e.context(format!("resume to {operation} it")))
                }
                e => e,
            })?;
            self.lock_state().model_paused.remove(id);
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
                    !busy(&st, id) && now.saturating_duration_since(last) >= *w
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
                    && !busy(&st, &id)
                    && w.is_some_and(|w| now.saturating_duration_since(last) >= w)
            };
            if !still {
                continue;
            }
            // Follows --pause-to-disk: an idle machine gives back its RAM there, not only its CPU.
            match self.pause_locked(&id, self.cfg.pause_to_disk).await {
                Ok(t) => {
                    eprintln!("cmux-vmd: paused idle {id}: {t}");
                    paused.push(id);
                }
                Err(e) => eprintln!("cmux-vmd: idle pause of {id} failed: {e}"),
            }
        }
        paused
    }

    /// The machine in `slot`, if any.
    fn id_of_slot(&self, slot: u16) -> Option<String> {
        self.lock_state().machines.values().find(|m| m.slot == slot).map(|m| m.id.clone())
    }

    /// The guest in `slot` started a model call through the credential proxy: count it and,
    /// with `pause_on_model_wait`, pause the machine in memory until the reply (P2). A machine
    /// not running, or one whose wait already ended, is left as it is. Returns whether it paused.
    pub async fn model_wait_begin(&self, slot: u16) -> bool {
        let Some(id) = self.id_of_slot(slot) else { return false };
        *self.lock_state().model_waiting.entry(id.clone()).or_default() += 1;
        if !self.cfg.pause_on_model_wait {
            return false;
        }
        let lock = self.machine_lock(&id);
        let _g = lock.lock().await;
        let due = {
            let st = self.lock_state();
            st.model_waiting.get(&id).is_some_and(|n| *n > 0)
                && st.machines.get(&id).is_some_and(|m| m.state == RunState::Running)
        };
        if !due {
            return false;
        }
        match self.pause_locked(&id, false).await {
            Ok(_) => {
                self.lock_state().model_paused.insert(id);
                true
            }
            Err(e) => {
                eprintln!("cmux-vmd: model-wait pause of {id} failed: {e}");
                false
            }
        }
    }

    /// The model call [`Host::model_wait_begin`] counted for `slot` has its reply: resume the
    /// machine if the wait paused it, before the proxy hands the reply back, and mark it active.
    /// Returns whether it resumed.
    pub async fn model_wait_end(&self, slot: u16) -> bool {
        let Some(id) = self.id_of_slot(slot) else { return false };
        {
            let mut st = self.lock_state();
            if let Some(n) = st.model_waiting.get_mut(&id) {
                *n = n.saturating_sub(1);
                if *n == 0 {
                    st.model_waiting.remove(&id);
                }
            }
        }
        let lock = self.machine_lock(&id);
        let _g = lock.lock().await;
        let paused = {
            let mut st = self.lock_state();
            let m = st.machines.get(&id).cloned();
            let ours = st.model_paused.remove(&id);
            m.filter(|m| ours && m.state == RunState::Paused)
        };
        let resumed = match paused {
            None => false,
            Some(m) => {
                let r = if m.on_disk {
                    self.resume_from_disk(&id, &m).await
                } else {
                    self.resume_locked(&id).await
                };
                match r {
                    Ok(_) => true,
                    Err(e) => {
                        eprintln!("cmux-vmd: model-reply resume of {id} failed: {e}");
                        false
                    }
                }
            }
        };
        self.lock_state().last_active.insert(id, Instant::now());
        resumed
    }

    /// Write every machine paused in memory for `disk_pause_seconds` or longer out to disk, as
    /// of `now_ms`, so a long idle frees its RAM. Returns the ids it wrote out.
    pub async fn write_out_long_paused(&self, now_ms: u64) -> Vec<String> {
        let secs = self.cfg.disk_pause_seconds;
        if secs == 0 {
            return Vec::new();
        }
        let due = |m: &MachineMeta| {
            m.state == RunState::Paused
                && !m.on_disk
                && m.state_since_ms > 0
                && now_ms.saturating_sub(m.state_since_ms) >= secs * 1000
        };
        let ids: Vec<String> =
            self.lock_state().machines.values().filter(|m| due(m)).map(|m| m.id.clone()).collect();
        let mut out = Vec::new();
        for id in ids {
            let lock = self.machine_lock(&id);
            let _g = lock.lock().await;
            let Ok(m) = self.machine(&id) else { continue };
            if !due(&m) {
                continue;
            }
            match self.write_out(&id, &m).await {
                Ok(t) => {
                    eprintln!("cmux-vmd: wrote out long-paused {id}: {t}");
                    out.push(id);
                }
                Err(e) => eprintln!("cmux-vmd: writing out long-paused {id} failed: {e}"),
            }
        }
        out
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
mod raw_io_tests;
#[cfg(test)]
mod tests;
