//! The machine's own workload for the Cloud's idle decision: processes using CPU, sockets
//! listening and timers (cron, systemd timers, at jobs) that are not the system's.
//!
//! The Cloud pauses a machine it reads as idle. Until this, idle meant no input and no agent
//! turn, so a pause froze what an agent left running: a dev server, a build, a cron job
//! (exe.dev, <https://blog.exe.dev/persistent>: "Every time we talked about quiescing, we
//! realized it would break cron jobs."). The report's `activity.workload` (capability
//! `activity-workload`) now says what runs, and cmux-platform reads a machine as idle only when
//! it counts nothing:
//!
//! - `busy_processes`: processes that used more than [`CPU_BUSY_PERCENT`] of one CPU between
//!   two probes ([`PROBE_INTERVAL_MS`] apart). A process's reaped children count toward it, so
//!   a `make` whose compilers each live a second still reads busy. The machine's own network
//!   transfer counts as one more, named [`NETWORK_BUSY`], while it moves more than
//!   [`NET_BUSY_BYTES_PER_S`] (every interface but loopback, both ways, from `/proc/net/dev`): a
//!   download or a clone waits on the network, not the CPU, so its `curl` or `git` uses almost
//!   none, and a 45 MB toolchain download over a slow link read as idle and was paused mid-way
//!   (a 2-vCPU Cloud machine, 2026-11-25). The bytes count only while a connected socket belongs
//!   to real work: a process that is not the system's, not a keepalive daemon
//!   ([`KEEPALIVE_PROCESSES`]: warp-svc, tailscaled, sshd, cmux-rd, ...) and not a chat's own
//!   agent (its chat says whether it works). Keepalive and transport traffic alone never holds a
//!   machine awake. A container's sockets are in its own network namespace, which these tables
//!   do not show, so transfer on a container bridge ([`BRIDGE_PREFIXES`]) counts by bytes alone.
//! - `listening_ports`: TCP sockets in LISTEN (IPv4 and IPv6, loopback included: a dev server on
//!   127.0.0.1 is still a dev server). A socket whose owner cannot be found counts.
//! - `timers`: user crontabs, `/etc/cron.d` entries, at jobs, transient (`systemd-run`) timers
//!   and timer units under `/etc/systemd/system` or a user's `~/.config/systemd/user`.
//!
//! Each count comes with at most [`NAMES_MAX`] names: a process's `comm` (15 characters, never
//! a command line), a port number, a timer's unit or crontab name. Never a command line, an
//! argument or an environment, so no secret travels.
//!
//! System work never counts, by the documented allowlists [`SYSTEM_PROCESSES`],
//! [`SYSTEM_PROCESS_PREFIXES`], [`SYSTEM_TIMERS`] and [`SYSTEM_CRON_D`]: kernel threads, systemd
//! and its daemons, sshd, cron and atd themselves, journald, dbus, this agent (cmux-host), the
//! terminal daemon (cmux-tui and its terminal hosts), acpmux, the machine health timer, the
//! image's desktop (Xvnc, websockify, openbox, ...) and the distribution's housekeeping timers.
//!
//! A probe that cannot read `/proc` is unknown: the report then drops `activity-workload`, and
//! the Cloud never pauses a machine whose workload it does not know.

use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet};

/// How often the agent probes.
pub const PROBE_INTERVAL_MS: u64 = 30_000;
/// A process above this share of one CPU between two probes is busy.
pub const CPU_BUSY_PERCENT: u64 = 2;
/// At most this many names per list.
pub const NAMES_MAX: usize = 8;
/// Network transfer above this, on average between two probes, counts as one busy process.
/// Keepalives, the agent's own reports and an idle terminal move a few KB a second; a download
/// on the slowest link a Cloud machine has (1.7 Mbit/s, about 210 KB/s) moves several times this.
pub const NET_BUSY_BYTES_PER_S: u64 = 64 * 1024;
/// The name the network transfer counts under in `busy_processes` (never a real `comm`: those
/// hold no parentheses at the start and end both).
pub const NETWORK_BUSY: &str = "(network)";

/// Synthetic socket-owner `comm` assigned by [`read_snapshot`] to the verified Cloud v2 machine
/// agent (`cloud-ts-machine.service` running `.cmux/cloud-v2/agent.js`). Longer than Linux's
/// 15-byte `TASK_COMM_LEN - 1`, so no user process can spoof it via `/proc/<pid>/comm`.
pub const CLOUD_V2_AGENT_COMM: &str = "cmux-cloud-v2-agent";

/// Processes by `comm` (exact) whose connections are keepalive and transport traffic, never a
/// person's or an agent's transfer: the VPN and mesh daemons, remote access, the remote desktop
/// daemon and cmux's own relay. Their sockets never make the network busy (nor do those of any
/// [`SYSTEM_PROCESSES`] entry). Their CPU is judged as before.
/// Leo, 2026-12-03, on a machine these kept running: "we already have subsecond pausing".
pub const KEEPALIVE_PROCESSES: &[&str] =
    &["warp-svc", "warp-dex", "tailscaled", "sshd", "sshd-session", "cmux-rd", "cmux-server"];

/// Interface name prefixes of container and VM bridges. A container's sockets live in its own
/// network namespace, which this probe's socket tables do not show, so transfer on these counts
/// by bytes alone.
pub const BRIDGE_PREFIXES: &[&str] = &["docker", "br-", "veth", "cni", "podman", "virbr"];

/// System processes by `comm` (exact): never busy, their listeners never count.
pub const SYSTEM_PROCESSES: &[&str] = &[
    // init and systemd's own daemons (comm is at most 15 characters).
    "systemd",
    "(sd-pam)",
    "init",
    "systemd-journal",
    "systemd-logind",
    "systemd-udevd",
    "systemd-network",
    "systemd-resolve",
    "systemd-timesyn",
    "systemd-oomd",
    "systemd-userdbd",
    "systemd-userwor",
    // Remote access, scheduling, logging, the bus.
    "sshd",
    "sshd-session",
    "cron",
    "crond",
    "atd",
    "rsyslogd",
    "dbus-daemon",
    "dbus-broker",
    "dbus-broker-lau",
    "agetty",
    "polkitd",
    "chronyd",
    "irqbalance",
    "multipathd",
    "unattended-upgr",
    "snapd",
    "tailscaled",
    "containerd",
    "dockerd",
    // cmux on the machine: this agent, the CLI, acpmux and its idle daemon, machine health,
    // and the verified Cloud v2 machine agent (synthetic >15-byte comm from `read_snapshot`).
    "cmux-host",
    "cmux",
    "acpmux",
    "cmux-machine-he",
    CLOUD_V2_AGENT_COMM,
    // The image's desktop (Cloud computer use).
    "Xtigervnc",
    "Xvnc",
    "openbox",
    "tint2",
    "vncconfig",
    "websockify",
    "at-spi-bus-laun",
    "at-spi2-registr",
    "cmux-desktop-bo",
];

/// System processes by `comm` prefix: the terminal daemon and its terminal hosts.
pub const SYSTEM_PROCESS_PREFIXES: &[&str] = &["cmux-tui", "__terminal"];

/// Coding agents by `comm` (exact). One a chat runs ([`chat_agents`]) never counts by its own CPU:
/// the chat's state says whether it works (`active_sessions` counts a turn at work, and the Cloud
/// reads sessions before the workload), and an idle agent CLI still wakes every few seconds (a
/// Node or Bun event loop, a status poll) above [`CPU_BUSY_PERCENT`]. Before this, a machine whose
/// chats were all quiet read busy every 3 to 5 minutes from its agent alone and never paused: the
/// fleet's kept reasons over one hour (2026-11-27 11:45Z, 211 lines) were 109 `workload`, its
/// most named busy process `claude`, then `opencode`. The agent's children (a build, a test, a dev
/// server it started) still count by their own CPU, and an agent a person runs in a terminal
/// counts as any process does.
pub const AGENT_PROCESSES: &[&str] = &[
    "claude",
    "claude-acp",
    "claude-agent-ac",
    "codex",
    "codex-acp",
    "opencode",
    "gemini",
    "pi",
    "cursor-agent",
    "amp",
    // Warmed claude-agent-acp under bun (cmux#77188).
    "node-MainThread",
];

/// ACP adapter shims (also in [`AGENT_PROCESSES`]) that sit between a chat launcher (`acpmux` or
/// `cloud-ts-machine.service`) and the coding agent CLI (`cloud-ts-machine` -> `node-MainThread`
/// -> `claude`). [`chat_agents_with`] climbs through these to reach the launcher while still
/// stopping at a coding agent so a nested agent spawned by an agent counts as workload.
pub const ACP_ADAPTER_PROCESSES: &[&str] =
    &["node-MainThread", "claude-agent-ac", "claude-acp", "codex-acp"];

/// Whether a process is Cloud v2's `cloud-ts-machine.service` runtime
/// (`bun .../.cmux/cloud-v2/agent.js`), verified by `comm`, systemd cgroup and NUL-delimited argv
/// together so a user `bun` command spawned inside the same service cgroup is never exempted.
pub fn is_cloud_v2_agent_proc(comm: &str, cgroup: &str, cmdline: &[u8]) -> bool {
    if comm != "bun" || !cgroup.contains("cloud-ts-machine.service") {
        return false;
    }
    cmdline
        .split(|&b| b == 0)
        .skip(1)
        .any(|arg| arg == b".cmux/cloud-v2/agent.js" || arg.ends_with(b"/.cmux/cloud-v2/agent.js"))
}

/// The chat launcher's `comm`: an agent it started, through no shell and no terminal host, is a
/// chat's agent.
const CHAT_LAUNCHER: &str = "acpmux";

/// How many parents [`chat_agents`] climbs at most: past this, a chain is not a chat's.
const CHAT_DEPTH_MAX: usize = 16;

/// Shells by `comm`: an agent under one was started by hand or by a script, not by a chat.
const SHELLS: &[&str] = &["sh", "bash", "dash", "zsh", "fish"];

/// Timer units that are the system's: the distribution's housekeeping (the same list
/// [`crate::config::HOUSEKEEPING_TIMERS`] stops at park, plus common others) and cmux's own.
pub const SYSTEM_TIMERS: &[&str] = &[
    "apt-daily.timer",
    "apt-daily-upgrade.timer",
    "dpkg-db-backup.timer",
    "e2scrub_all.timer",
    "fstrim.timer",
    "logrotate.timer",
    "man-db.timer",
    "motd-news.timer",
    "systemd-tmpfiles-clean.timer",
    "fwupd-refresh.timer",
    "ua-timer.timer",
    "update-notifier-download.timer",
    "update-notifier-motd.timer",
    "snapd.snap-repair.timer",
    "sysstat-collect.timer",
    "sysstat-summary.timer",
    "phpsessionclean.timer",
    "certbot.timer",
    "apport-autoreport.timer",
    "plocate-updatedb.timer",
    "mlocate.timer",
    "anacron.timer",
    "cmux-machine-health.timer",
    "cmux-self-update-guard.timer",
    // The Cloud Chief host's self-update (images/cmux-vm/chief): installed in every image, so on a
    // guest that is not a Chief it still kept every machine awake as workload (staging, 2026-11-24).
    "cmux-chief-update.timer",
];

/// `/etc/cron.d` entries that are the distribution's.
pub const SYSTEM_CRON_D: &[&str] = &[
    ".placeholder",
    "e2scrub_all",
    "popularity-contest",
    "sysstat",
    "php",
    "anacron",
    "certbot",
    "mdadm",
];

/// Whether `comm` is a system process.
pub fn is_system_process(comm: &str) -> bool {
    SYSTEM_PROCESSES.contains(&comm) || SYSTEM_PROCESS_PREFIXES.iter().any(|p| comm.starts_with(p))
}

/// Whether a timer the reader found is the system's. Names come as `KIND:NAME` (`cron:alice`,
/// `cron.d:backup`, `at:a0001`, `systemd:x.timer`, `user:x.timer`).
pub fn is_system_timer(name: &str) -> bool {
    match name.split_once(':') {
        Some(("systemd", unit)) => SYSTEM_TIMERS.contains(&unit),
        Some(("cron.d", file)) => SYSTEM_CRON_D.contains(&file),
        _ => false,
    }
}

/// One process at one probe (`/proc/<pid>/stat`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ProcStat {
    pub pid: u32,
    /// The parent's pid (0 for init and kernel threads' parent).
    pub ppid: u32,
    pub comm: String,
    /// Start time in clock ticks after boot: with the pid, the process's identity.
    pub start: u64,
    /// utime + stime + cutime + cstime, in clock ticks.
    pub ticks: u64,
    pub kthread: bool,
}

/// `/proc/<pid>/stat`, or None when it does not read. `comm` may hold spaces and parens.
pub fn parse_stat(pid: u32, text: &str) -> Option<ProcStat> {
    let open = text.find('(')?;
    let close = text.rfind(')')?;
    let comm = text.get(open + 1..close)?.to_owned();
    let rest: Vec<&str> = text.get(close + 1..)?.split_whitespace().collect();
    // rest[0] is field 3 (state): field k is rest[k - 3].
    let field = |k: usize| rest.get(k - 3).and_then(|v| v.parse::<u64>().ok());
    const PF_KTHREAD: u64 = 0x0020_0000;
    let flags = field(9)?;
    let ticks =
        [14, 15, 16, 17].iter().try_fold(0u64, |sum, k| Some(sum.saturating_add(field(*k)?)))?;
    let ppid = u32::try_from(field(4)?).ok()?;
    Some(ProcStat { pid, ppid, comm, start: field(22)?, ticks, kthread: flags & PF_KTHREAD != 0 })
}

/// The pids of the agents chats run: a process named in [`AGENT_PROCESSES`] whose parents reach
/// [`CHAT_LAUNCHER`] within [`CHAT_DEPTH_MAX`] steps through no shell, no terminal host and no
/// other coding agent (climbing through [`ACP_ADAPTER_PROCESSES`] shims). Anything else (an agent
/// in a terminal, one a script started) is not a chat's.
pub fn chat_agents(procs: &[ProcStat]) -> BTreeSet<u32> {
    chat_agents_with(procs, &BTreeSet::new())
}

/// Like [`chat_agents`], also treating `extra_launchers` (verified Cloud v2
/// `cloud-ts-machine.service` pids) as chat launchers.
pub fn chat_agents_with(procs: &[ProcStat], extra_launchers: &BTreeSet<u32>) -> BTreeSet<u32> {
    let by_pid: BTreeMap<u32, &ProcStat> = procs.iter().map(|p| (p.pid, p)).collect();
    procs
        .iter()
        .filter(|p| !p.kthread && AGENT_PROCESSES.contains(&p.comm.as_str()))
        .filter(|p| {
            let mut at = p.ppid;
            for _ in 0..CHAT_DEPTH_MAX {
                let Some(parent) = by_pid.get(&at) else { return false };
                let comm = parent.comm.as_str();
                if comm == CHAT_LAUNCHER || extra_launchers.contains(&parent.pid) {
                    return true;
                }
                if SHELLS.contains(&comm)
                    || comm.starts_with("__terminal")
                    || (AGENT_PROCESSES.contains(&comm) && !ACP_ADAPTER_PROCESSES.contains(&comm))
                    || parent.ppid == 0
                {
                    return false;
                }
                at = parent.ppid;
            }
            false
        })
        .map(|p| p.pid)
        .collect()
}

/// The LISTEN sockets of one `/proc/net/tcp` or `/proc/net/tcp6`: (port, inode), or None when a
/// row does not read: a garbled row could hide a listener.
pub fn parse_listeners(text: &str) -> Option<Vec<(u16, u64)>> {
    let mut listeners = Vec::new();
    for line in text.lines().skip(1) {
        let f: Vec<&str> = line.split_whitespace().collect();
        if f.is_empty() {
            continue;
        }
        let port = u16::from_str_radix(f.get(1)?.rsplit_once(':')?.1, 16).ok()?;
        let state = u8::from_str_radix(f.get(3)?, 16).ok()?;
        let inode = f.get(9)?.parse::<u64>().ok()?;
        if state == 0x0A && inode > 0 {
            listeners.push((port, inode));
        }
    }
    Some(listeners)
}

/// Whether a crontab holds a job: a line that is not blank, a comment or an assignment.
pub fn crontab_has_jobs(text: &str) -> bool {
    text.lines().map(str::trim).any(|line| {
        !line.is_empty()
            && !line.starts_with('#')
            && !line.split_whitespace().next().is_some_and(|first| first.contains('='))
    })
}

/// What one probe read.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Snapshot {
    /// Monotonic milliseconds of the probe.
    pub mono_ms: u64,
    /// Clock ticks per second (`sysconf(_SC_CLK_TCK)`).
    pub clk_tck: u64,
    pub procs: Vec<ProcStat>,
    /// Each LISTEN socket's port and its owner's `comm`, None when no process holds it.
    pub listeners: Vec<(u16, Option<String>)>,
    /// Every timer found, as `KIND:NAME` ([`is_system_timer`]).
    pub timers: Vec<String>,
    /// Bytes received and sent on every interface but loopback since boot, None when
    /// `/proc/net/dev` does not read (the network then never counts as busy).
    pub net_bytes: Option<u64>,
    /// Bytes received and sent on container bridges ([`BRIDGE_PREFIXES`]) since boot, None when
    /// there is none.
    pub bridge_bytes: Option<u64>,
    /// The owner, as (pid, `comm`), of each connected socket (TCP ESTABLISHED, a UDP socket with
    /// a peer), None for a socket no process was found holding. None for the whole list when a
    /// table did not read: the network then counts by bytes alone, as before.
    pub net_users: Option<Vec<Option<(u32, String)>>>,
    /// Verified Cloud v2 `cloud-ts-machine.service` agent pids ([`is_cloud_v2_agent_proc`]).
    pub cloud_v2_agents: BTreeSet<u32>,
}

/// The workload as the report carries it.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Workload {
    pub busy_processes: Vec<String>,
    pub listening_ports: Vec<u16>,
    pub timers: Vec<String>,
    /// When a probe last found the machine busy (Unix ms): the idle period starts no earlier.
    pub last_busy_at: Option<u64>,
}

impl Snapshot {
    /// Whether an `acpmux` process (a daemon, or a CLI call) is in the process list.
    pub fn acpmux_running(&self) -> bool {
        self.procs.iter().any(|p| !p.kthread && p.comm == "acpmux")
    }

    /// Whether a connected socket belongs to real work: a process that is not the system's, not
    /// a keepalive daemon and not one of `chats` (a chat's own agent), or a socket whose owner
    /// was not found. With no tables read this is true, so the bytes decide as before.
    pub fn transfer_owned(&self, chats: &BTreeSet<u32>) -> bool {
        let Some(users) = &self.net_users else { return true };
        users.iter().any(|user| match user {
            None => true,
            Some((pid, comm)) => {
                !is_system_process(comm)
                    && !KEEPALIVE_PROCESSES.contains(&comm.as_str())
                    && !self.cloud_v2_agents.contains(pid)
                    && !chats.contains(pid)
            }
        })
    }
}

impl Workload {
    pub fn busy(&self) -> bool {
        !(self.busy_processes.is_empty()
            && self.listening_ports.is_empty()
            && self.timers.is_empty())
    }

    /// What a new report waits for: busy or not, the ports and timers, and the last busy time
    /// while quiet. Which processes use CPU while busy changes from probe to probe; it rides along
    /// with the next report instead of making one every probe.
    pub fn key(&self) -> (bool, &[u16], &[String], Option<u64>) {
        let busy = !self.busy_processes.is_empty();
        let quiet_since = if self.busy() { None } else { self.last_busy_at };
        (busy, &self.listening_ports, &self.timers, quiet_since)
    }

    /// `activity.workload` of the report: counts, at most [`NAMES_MAX`] names each.
    pub fn to_json(&self) -> Value {
        let first = |v: &[String]| v.iter().take(NAMES_MAX).cloned().collect::<Vec<_>>();
        let mut out = json!({
            "busy_processes": self.busy_processes.len(),
            "listening_ports": self.listening_ports.len(),
            "timers": self.timers.len(),
            "process_names": first(&self.busy_processes),
            "ports": self.listening_ports.iter().take(NAMES_MAX).collect::<Vec<_>>(),
            "timer_names": first(&self.timers),
        });
        if let (Some(at), Value::Object(map)) = (self.last_busy_at, &mut out) {
            map.insert("last_busy_at".to_owned(), json!(at));
        }
        out
    }
}

/// CPU ticks by process identity (pid, start time).
type Ticks = BTreeMap<(u32, u64), u64>;

/// The probes' memory: the last sample's CPU ticks and when the machine was last busy.
#[derive(Debug, Default)]
pub struct Tracker {
    prev: Option<(u64, Ticks)>,
    prev_net: Option<u64>,
    prev_bridge: Option<u64>,
    last_busy_at: Option<u64>,
}

/// Bytes received plus sent on every interface but `lo`, from `/proc/net/dev`'s text, or None
/// when no interface line parses.
pub fn parse_net_dev(text: &str) -> Option<u64> {
    let mut total: Option<u64> = None;
    for line in text.lines() {
        let Some((name, rest)) = line.split_once(':') else { continue };
        if name.trim() == "lo" {
            continue;
        }
        let fields: Vec<u64> = rest.split_whitespace().filter_map(|f| f.parse().ok()).collect();
        // Receive: bytes packets errs drop fifo frame compressed multicast; transmit: bytes ...
        if let (Some(rx), Some(tx)) = (fields.first(), fields.get(8)) {
            total = Some(total.unwrap_or(0).saturating_add(*rx).saturating_add(*tx));
        }
    }
    total
}

/// Bytes received plus sent on container bridges ([`BRIDGE_PREFIXES`]) from `/proc/net/dev`'s
/// text, or None when there is none.
pub fn parse_bridge_bytes(text: &str) -> Option<u64> {
    let mut total: Option<u64> = None;
    for line in text.lines() {
        let Some((name, rest)) = line.split_once(':') else { continue };
        let name = name.trim();
        if !BRIDGE_PREFIXES.iter().any(|p| name.starts_with(p)) {
            continue;
        }
        let fields: Vec<u64> = rest.split_whitespace().filter_map(|f| f.parse().ok()).collect();
        if let (Some(rx), Some(tx)) = (fields.first(), fields.get(8)) {
            total = Some(total.unwrap_or(0).saturating_add(*rx).saturating_add(*tx));
        }
    }
    total
}

/// The inodes of the connected sockets of one `/proc/net/{tcp,tcp6,udp,udp6}` table (state 01:
/// TCP ESTABLISHED, or a UDP socket with a peer), or None when a row does not read.
pub fn parse_connected(text: &str) -> Option<Vec<u64>> {
    let mut inodes = Vec::new();
    for line in text.lines().skip(1) {
        let f: Vec<&str> = line.split_whitespace().collect();
        if f.is_empty() {
            continue;
        }
        let state = u8::from_str_radix(f.get(3)?, 16).ok()?;
        let inode = f.get(9)?.parse::<u64>().ok()?;
        if state == 0x01 && inode > 0 {
            inodes.push(inode);
        }
    }
    Some(inodes)
}

impl Tracker {
    /// The workload from this probe (`wall_ms`: its Unix time), or None while CPU use is not
    /// known yet (the first probe) or the clock did not move.
    pub fn observe(&mut self, snap: &Snapshot, wall_ms: u64) -> Option<Workload> {
        let ticks: Ticks = snap.procs.iter().map(|p| ((p.pid, p.start), p.ticks)).collect();
        let prev = self.prev.replace((snap.mono_ms, ticks));
        let prev_net = std::mem::replace(&mut self.prev_net, snap.net_bytes);
        let prev_bridge = std::mem::replace(&mut self.prev_bridge, snap.bridge_bytes);
        let (prev_ms, prev_ticks) = prev?;
        let window_ms = snap.mono_ms.checked_sub(prev_ms).filter(|ms| *ms > 0)?;
        let clk_tck = snap.clk_tck.max(1);
        let mut busy = BTreeSet::new();
        let chats = chat_agents_with(&snap.procs, &snap.cloud_v2_agents);
        for p in &snap.procs {
            if p.kthread
                || is_system_process(&p.comm)
                || snap.cloud_v2_agents.contains(&p.pid)
                || chats.contains(&p.pid)
            {
                continue;
            }
            // A process new since the last probe used all its ticks inside the window.
            let used =
                p.ticks.saturating_sub(prev_ticks.get(&(p.pid, p.start)).copied().unwrap_or(0));
            // used / clk_tck seconds over window_ms / 1000 seconds, above CPU_BUSY_PERCENT.
            if used.saturating_mul(1000 * 100) > CPU_BUSY_PERCENT * clk_tck * window_ms {
                busy.insert(p.comm.clone());
            }
        }
        // A counter that went down (an interface gone, a wrap) is no transfer.
        let moved = |now: Option<u64>, before: Option<u64>| match (now, before) {
            (Some(now), Some(before)) => {
                now.saturating_sub(before).saturating_mul(1000) > NET_BUSY_BYTES_PER_S * window_ms
            }
            _ => false,
        };
        // Bytes alone are not work: keepalives, the relay, the mesh and VPN daemons move them on
        // a machine nobody uses. They count while a socket of real work is connected, or on a
        // container bridge, whose sockets these tables do not show.
        if (moved(snap.net_bytes, prev_net) && snap.transfer_owned(&chats))
            || moved(snap.bridge_bytes, prev_bridge)
        {
            busy.insert(NETWORK_BUSY.to_owned());
        }
        let ports: BTreeSet<u16> = snap
            .listeners
            .iter()
            .filter(|(_, owner)| !owner.as_deref().is_some_and(is_system_process))
            .map(|(port, _)| *port)
            .collect();
        let timers: BTreeSet<String> =
            snap.timers.iter().filter(|t| !is_system_timer(t)).cloned().collect();
        let mut w = Workload {
            busy_processes: busy.into_iter().collect(),
            listening_ports: ports.into_iter().collect(),
            timers: timers.into_iter().collect(),
            last_busy_at: None,
        };
        if w.busy() {
            // Never earlier than a busy time already seen: a clock stepped back must not lengthen the idle period.
            self.last_busy_at = Some(self.last_busy_at.map_or(wall_ms, |t| t.max(wall_ms)));
        }
        w.last_busy_at = self.last_busy_at;
        Some(w)
    }
}

#[cfg(unix)]
pub use reader::read_snapshot;

#[cfg(unix)]
mod reader {
    use super::{ProcStat, Snapshot, crontab_has_jobs, parse_listeners, parse_stat};
    use std::collections::{BTreeMap, BTreeSet};
    use std::fs;
    use std::path::Path;

    /// One probe of the machine under `root` (`/` in production), or None when `/proc` does not
    /// read: the workload is then unknown.
    pub fn read_snapshot(root: &Path, mono_ms: u64) -> Option<Snapshot> {
        let proc_dir = root.join("proc");
        let mut pids: Vec<u32> = Vec::new();
        for entry in fs::read_dir(&proc_dir).ok()? {
            // An entry that does not read could be a running process: the workload is unknown.
            let entry = entry.ok()?;
            if let Some(pid) = entry.file_name().to_str().and_then(|n| n.parse().ok()) {
                pids.push(pid);
            }
        }
        let mut procs: Vec<ProcStat> = Vec::with_capacity(pids.len());
        for pid in pids {
            match fs::read_to_string(proc_dir.join(format!("{pid}/stat"))) {
                // A process that exited between the listing and the read is gone, not unknown.
                Err(e) if gone(&e) => {}
                // Any other failure could hide a running process: the workload is unknown.
                Err(_) => return None,
                Ok(text) => procs.push(parse_stat(pid, &text)?),
            }
        }
        if procs.is_empty() {
            return None;
        }
        let mut sockets: Vec<(u16, u64)> = Vec::new();
        let mut connected: Option<Vec<u64>> = Some(Vec::new());
        for table in ["net/tcp", "net/tcp6"] {
            match fs::read_to_string(proc_dir.join(table)) {
                Ok(text) => {
                    sockets.extend(parse_listeners(&text)?);
                    note_connected(&mut connected, &text);
                }
                // No IPv6 table (a kernel without IPv6): nothing listens there. IPv4's is required.
                Err(e) if table == "net/tcp6" && e.kind() == std::io::ErrorKind::NotFound => {}
                // A table that exists but does not read could hide a listener: unknown.
                Err(_) => return None,
            }
        }
        // UDP (a QUIC download): a missing table is no socket; a garbled one leaves the bytes
        // alone to decide, as before.
        for table in ["net/udp", "net/udp6"] {
            if let Ok(text) = fs::read_to_string(proc_dir.join(table)) {
                note_connected(&mut connected, &text);
            }
        }
        let mut cloud_v2_agents = BTreeSet::new();
        for p in procs.iter().filter(|p| !p.kthread && p.comm == "bun") {
            let Ok(cgroup) = fs::read_to_string(proc_dir.join(format!("{}/cgroup", p.pid))) else {
                continue;
            };
            let Ok(cmdline) = fs::read(proc_dir.join(format!("{}/cmdline", p.pid))) else {
                continue;
            };
            if super::is_cloud_v2_agent_proc(&p.comm, &cgroup, &cmdline) {
                cloud_v2_agents.insert(p.pid);
            }
        }
        let mut wanted: BTreeSet<u64> = sockets.iter().map(|(_, inode)| *inode).collect();
        wanted.extend(connected.iter().flatten().copied());
        let owners = socket_owners(&proc_dir, &procs, &wanted, &cloud_v2_agents);
        let listeners = sockets
            .iter()
            .map(|(port, inode)| (*port, owners.get(inode).map(|(_, comm)| comm.clone())))
            .collect();
        let net_users =
            connected.map(|inodes| inodes.iter().map(|i| owners.get(i).cloned()).collect());
        let net_dev = fs::read_to_string(proc_dir.join("net/dev")).ok();
        // SAFETY: sysconf has no preconditions.
        let clk_tck = unsafe { libc::sysconf(libc::_SC_CLK_TCK) };
        Some(Snapshot {
            mono_ms,
            clk_tck: u64::try_from(clk_tck).ok().filter(|t| *t > 0).unwrap_or(100),
            procs,
            listeners,
            timers: timers(root),
            net_bytes: net_dev.as_deref().and_then(super::parse_net_dev),
            bridge_bytes: net_dev.as_deref().and_then(super::parse_bridge_bytes),
            net_users,
            cloud_v2_agents,
        })
    }

    /// Adds one table's connected sockets; a table that does not read makes the list unknown.
    fn note_connected(connected: &mut Option<Vec<u64>>, text: &str) {
        match (super::parse_connected(text), connected.as_mut()) {
            (Some(inodes), Some(all)) => all.extend(inodes),
            (None, _) => *connected = None,
            (Some(_), None) => {}
        }
    }

    /// A read failed because the process exited (its `/proc` entry is gone).
    fn gone(e: &std::io::Error) -> bool {
        e.kind() == std::io::ErrorKind::NotFound || e.raw_os_error() == Some(libc::ESRCH)
    }

    /// The pid and `comm` of the process holding each wanted socket inode (`/proc/<pid>/fd`).
    fn socket_owners(
        proc_dir: &Path,
        procs: &[ProcStat],
        wanted: &BTreeSet<u64>,
        cloud_v2_agents: &BTreeSet<u32>,
    ) -> BTreeMap<u64, (u32, String)> {
        let mut owners: BTreeMap<u64, (u32, String)> = BTreeMap::new();
        if wanted.is_empty() {
            return owners;
        }
        for p in procs.iter().filter(|p| !p.kthread) {
            let Ok(fds) = fs::read_dir(proc_dir.join(format!("{}/fd", p.pid))) else { continue };
            let comm = if cloud_v2_agents.contains(&p.pid) {
                super::CLOUD_V2_AGENT_COMM
            } else {
                p.comm.as_str()
            };
            for fd in fds.flatten() {
                let Ok(target) = fs::read_link(fd.path()) else { continue };
                let target = target.to_string_lossy();
                let inode = target
                    .strip_prefix("socket:[")
                    .and_then(|s| s.strip_suffix(']'))
                    .and_then(|s| s.parse::<u64>().ok());
                if let Some(inode) = inode.filter(|i| wanted.contains(i)) {
                    // A socket shared by a system parent and a user child counts as the user's.
                    let system =
                        owners.get(&inode).is_some_and(|(_, c)| super::is_system_process(c));
                    if !owners.contains_key(&inode) || system {
                        owners.insert(inode, (p.pid, comm.to_owned()));
                    }
                }
            }
            if owners.len() == wanted.len()
                && owners.values().all(|(_, c)| !super::is_system_process(c))
            {
                break;
            }
        }
        owners
    }

    fn files(dir: &Path) -> Vec<(String, std::path::PathBuf)> {
        let Ok(entries) = fs::read_dir(dir) else { return Vec::new() };
        let mut out: Vec<(String, std::path::PathBuf)> = entries
            .flatten()
            .filter(|e| e.file_type().is_ok_and(|t| !t.is_dir()))
            .filter_map(|e| Some((e.file_name().to_str()?.to_owned(), e.path())))
            .collect();
        out.sort();
        out
    }

    fn timer_units(dir: &Path, kind: &str, out: &mut Vec<String>) {
        let mut dirs = vec![dir.to_path_buf()];
        if let Ok(entries) = fs::read_dir(dir) {
            dirs.extend(
                entries
                    .flatten()
                    .filter(|e| e.file_name().to_string_lossy().ends_with(".wants"))
                    .map(|e| e.path()),
            );
        }
        for d in dirs {
            for (name, path) in files(&d) {
                // A masked unit links to /dev/null: it never runs.
                let masked = fs::read_link(&path).is_ok_and(|t| t == Path::new("/dev/null"));
                if name.ends_with(".timer") && !masked {
                    out.push(format!("{kind}:{name}"));
                }
            }
        }
    }

    /// Every timer under `root`, as `KIND:NAME`.
    pub(super) fn timers(root: &Path) -> Vec<String> {
        let mut out = Vec::new();
        for spool in ["var/spool/cron/crontabs", "var/spool/cron"] {
            for (name, path) in files(&root.join(spool)) {
                if fs::read_to_string(&path).is_ok_and(|t| crontab_has_jobs(&t)) {
                    out.push(format!("cron:{name}"));
                }
            }
        }
        for (name, path) in files(&root.join("etc/cron.d")) {
            if fs::read_to_string(&path).is_ok_and(|t| crontab_has_jobs(&t)) {
                out.push(format!("cron.d:{name}"));
            }
        }
        for spool in ["var/spool/cron/atjobs", "var/spool/at"] {
            for (name, _) in files(&root.join(spool)) {
                if !name.starts_with('.') {
                    out.push(format!("at:{name}"));
                }
            }
        }
        timer_units(&root.join("run/systemd/transient"), "transient", &mut out);
        // `systemd-run --user --on-calendar=...`: each user manager's own transient units.
        if let Ok(users) = fs::read_dir(root.join("run/user")) {
            for user in users.flatten() {
                timer_units(&user.path().join("systemd/transient"), "transient", &mut out);
            }
        }
        timer_units(&root.join("etc/systemd/system"), "systemd", &mut out);
        timer_units(&root.join("root/.config/systemd/user"), "user", &mut out);
        if let Ok(homes) = fs::read_dir(root.join("home")) {
            for home in homes.flatten() {
                timer_units(&home.path().join(".config/systemd/user"), "user", &mut out);
            }
        }
        out.sort();
        out.dedup();
        out
    }
}

#[cfg(test)]
#[path = "workload_tests.rs"]
mod tests;
