//! The CPU class a session's harness runs at (macOS). Agent harnesses and the tools they run
//! (builds, tests) otherwise compete with cmux and its Chromium renderers at the same priority,
//! and a busy Mac makes a dragged pane's page trail it (cmuxterm-hq#4947: p95 55 ms with 14 busy
//! processes at the default class, 6 ms with the same load at background class).
//!
//! `normal` (the default) runs the harness and every tool it starts as a shell in a terminal runs
//! them: the daemon's CPU priority (never above nice 0) and the default disk tier. acpmux lowers
//! nothing. `background` (opt-in) puts the harness in `PRIO_DARWIN_BG`, as cmux-git starts its
//! git children (`cmux-git` `run.rs`): the lowest CPU priority, throttled disk I/O and
//! background-class new sockets.
//!
//! `dynamic` (opt-in) keeps the terminal's class while the Mac is calm and uses
//! `PRIO_DARWIN_BG` only during measured contention. It returns to the terminal's class after
//! clear samples, so a temporary CPU peak cannot strand a chat at background priority. A person's
//! attended turn stays above background class until its first token, thought, or completed
//! tool result arrives; subsequent work may yield under pressure.
//!
//! `background` was the default until 2026-11-24, and it made NEXT agents slower than terminal
//! agents: every tool a turn ran (git, tests, builds) inherited throttled disk I/O and waited on
//! the disk whenever the Mac was busy. Over 130 sessions in 21 days on one Mac, tests took 37 s at
//! the median against 11 s in a terminal, `git push` 79 s against 43 s, and the slowest tenth of
//! builds 220 s against 52 s. The same `git grep` took 6 s at normal class and 61 s at background
//! class, and 32 s against 962 s on another run. A 1-commit rebase took 87 minutes at 0% CPU, and a
//! task with an 11-minute change took 3 h 55 min. The model's and the hooks' time per call were
//! the same in both apps. The app's own main thread already runs at the frontmost app's priority
//! (`qos.rs`), so the GUI does not need the agents' tools lowered below a terminal's.
//!
//! The start never runs at background class. A caller may retain a real hazard bound, and a
//! background harness can miss it on a busy disk: on 2026-10-30 (load 125 on 18 cores, `du` and
//! `git` scans of a 3.3 TB disk)
//! a `claude` harness at `PRIO_DARWIN_BG` spent 90 s in its trust-settings reads (`open()` and a
//! plist parse at disk tier 3) with under 1 s of CPU, and every Chief turn failed; the same
//! command at normal class answered in 14.5 s. So:
//!
//! 1. The harness starts at the daemon's class (its agent host starts there too and takes no
//!    utility clamp, `qos.rs`: a person waits on a start) and keeps no background class it would
//!    inherit: between fork and exec it
//!    clears one set on its starter by the starter itself (an agent host under
//!    `ACPMUX_QOS=background`, [`start_at_normal`]), and right after the spawn the daemon clears
//!    one that another process set ([`clear_running`]; a process cannot clear that one itself).
//!    The exec and the harness's own start run at normal CPU class. Its disk I/O goes back to the
//!    default tier at its exec (`qos::default_disk_io`): its agent host's `IOPOL_UTILITY` is
//!    throttled behind any default-tier disk work, and a terminal's shell does not take it.
//! 2. Once the session's start is over (its `initialize` and `session/new` or `session/load`
//!    answered, `hub/lifecycle.rs` `ensure_child`), the daemon puts the running harness in its
//!    class ([`CpuClass::enter`]): `setpriority(PRIO_DARWIN_PROCESS, pid, PRIO_DARWIN_BG)`, which
//!    macOS allows on another process of the same user, with its whole process group at the agent
//!    tier's nice (`qos::AGENT_NICE`: +11 on macOS, the utility clamp's base priority) in one
//!    `setpriority(PRIO_PGRP)`: the processes it started during its start, its MCP servers and a
//!    launcher's agent. A `normal` harness is left as it started on macOS; on Linux it goes to
//!    nice +5 and its host's session group with it. Every process a `background` harness starts after
//!    that inherits it, so the builds and tests of its turns run below the GUI. A process it
//!    started during its start keeps the class it started at: an MCP server, and the real agent
//!    of a harness that is only a launcher (a script or adapter that starts the agent as a child
//!    and waits for it), whose turns then run at normal class. acpmux does not list processes
//!    (`scripts/cmux-next/check-no-process-scan.py`), so only the harness itself is reniced, once.
//!    So a Claude Code launcher defaults to `normal` ([`default_for`]): lowering it cannot reach
//!    its agent's tools, and it can carry the agent's stream. So does Codex's `app-server`: it
//!    holds its model websocket in its own process and reads the macOS trust settings again on
//!    every connect (`rustls-native-certs`). At background class on a busy Mac (2026-11-15,
//!    load 217 on 15 cores) that read failed (`native_root_error_count=1`), the connect failed
//!    `invalid peer certificate: UnknownIssuer` and a turn waited on its startup prewarm for
//!    minutes: first token 167 s at background class, 3.4 s at normal, same `codex app-server`,
//!    same minutes. An in-app Codex chat read as ready and never answered. `sr2 claude` relays
//!    Claude Code's stdin and stdout, so at background class on a busy Mac (2026-11-08, load 450 on 15 cores)
//!    what Claude Code wrote reached acpmux 6.5 s late at the median and 54 s at p90, against
//!    0.1 s at p90 for the relays moved back to normal class in the same minutes. A tool call
//!    whose PreToolUse hook got no answer within its 90 s was refused ("hook did not respond").
//! 3. A cold start that still fails or misses its deadline with its harness at background class
//!    (set again during the start by another process) is retried once, and the retry is logged.
//! 4. A start that misses its deadline says what its harness was doing ([`HarnessSeen`]): alive or
//!    not, its class and priority, how long it ran, its CPU time and its threads on a CPU.
//! 5. What a harness did is read over its whole process tree, never its first process alone: a
//!    launcher (`sr2 claude`) does nothing itself while the agent it started does the work. And a
//!    page-in is work: on 2026-11-04 (swap 26.8 of 27.6 GB full, about 60 `git fetch` processes
//!    of 0.5 to 1.5 GB each) every Chief start failed at 90 s with "0.1 s of CPU, 0 of 12 threads
//!    running", read off the `sr2` launcher, while its `claude` was in uninterruptible page-in
//!    waits (ps state `U`, 24 MB resident after 14 minutes). Such a harness is slow, not hung.
//!    The cost: any process of the tree that works (an MCP server's timer) keeps a hung harness
//!    counted as working, so that case falls to its caller's longer bound (Chief's start ceiling,
//!    the pool's `START_HAZARD`).
//! 6. A person's own turn (their prompt, not a trigger's delivery: `prompt_sender::person_turn`)
//!    lifts a `background` harness out of background class for the turn, at the agent tier's
//!    nice (+11, below the app), and puts it back once the turn ended (`hub/turns.rs`). The tools
//!    it starts while a person waits inherit that, not `PRIO_DARWIN_BG`: background class keeps a
//!    process off the performance cores and throttles its disk, so with the Mac busy a person's
//!    tool call waited on whatever the app left idle (Lucas's report, 2026-11-25: with the app at
//!    high CPU, agents' tool calls ran at background priority;
//!    `scripts/measure/agent-tool-priority.sh` has the numbers). Turns nobody waits on (triggers, deliveries,
//!    scheduled work) keep background class, and a tool a person's turn started keeps the agent
//!    tier after the turn.
//!
//! The class, first set wins: the profile's env `ACPMUX_SESSION_CPU_CLASS` as the harness gets it
//! (its `${env:…}` references resolved; one build-heavy profile can opt out), the daemon's env
//! `ACPMUX_SESSION_CPU_CLASS`, config `session.cpuClass`
//! (`acpmux config --set session.cpu_class=background`), then [`default_for`] the harness:
//! `normal` ([`DEFAULT`]), or `normal` for a Claude Code launcher and Codex's `app-server` even
//! if [`DEFAULT`] changes. Linux sessions get their
//! CPU share from their cgroup scope's `CPUWeight` instead (`session_scope.rs`), and other
//! platforms start harnesses as before: there the class is read and ignored.

use serde::{Deserialize, Serialize};

pub mod pressure;

/// The knob, in a profile's env or the daemon's.
pub const ENV: &str = "ACPMUX_SESSION_CPU_CLASS";

/// The CPU class a session's harness runs at once its start is over.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum CpuClass {
    /// Its starter's class: acpmux lowers nothing.
    #[default]
    Normal,
    /// Background when contended and unattended (`cpu_class/pressure.rs`).
    Dynamic,
    /// `PRIO_DARWIN_BG` on macOS, from the end of its start on.
    Background,
}

/// Default class for a non-launcher.
pub const DEFAULT: CpuClass = CpuClass::Normal;

/// Claude Code install dirs (`harness_health/channel.rs`); a path inside is Claude Code.
const CLAUDE_INSTALLS: &[&str] =
    &["/.local/share/claude/", "/.claude/local/", "/@anthropic-ai/claude-code/"];

/// Class when none is named (module docs, item 2), from the profile's `argv` (not the spawned
/// program, `sandbox-exec` on remote): a Claude Code profile not starting with Claude Code is a
/// launcher (`normal`), as is a wrapper that execs it; empty `argv` runs `claude`. Codex
/// `app-server` also `normal`.
pub fn default_for(kind: crate::config::HarnessKind, argv: &[String]) -> CpuClass {
    if crate::codex_app_server::is_profile_launch(argv) {
        return CpuClass::Normal;
    }
    let launcher = kind == crate::config::HarnessKind::ClaudeStdio
        && argv.first().is_some_and(|program| {
            let name = std::path::Path::new(program).file_name().and_then(|name| name.to_str());
            !matches!(name, Some("claude" | "claude.exe"))
                && !CLAUDE_INSTALLS.iter().any(|install| program.contains(install))
        });
    if launcher { CpuClass::Normal } else { DEFAULT }
}

impl CpuClass {
    /// `normal`, `dynamic`, `background`.
    pub fn parse(value: &str) -> Option<Self> {
        match value.trim().to_ascii_lowercase().as_str() {
            "normal" => Some(Self::Normal),
            "dynamic" => Some(Self::Dynamic),
            "background" => Some(Self::Background),
            _ => None,
        }
    }

    /// Its name, as `parse` reads it.
    pub fn name(self) -> &'static str {
        match self {
            Self::Normal => "normal",
            Self::Dynamic => "dynamic",
            Self::Background => "background",
        }
    }

    /// Class for profile `kind`/`argv` with env `harness_env` (resolved, minus the daemon's
    /// `ACPMUX_*`); daemon env and config read per spawn.
    #[cfg(target_os = "macos")]
    pub fn for_session<'a>(
        kind: crate::config::HarnessKind,
        argv: &[String],
        harness_env: impl IntoIterator<Item = (&'a str, &'a str)>,
    ) -> Self {
        let profile = harness_env.into_iter().find(|(k, _)| *k == ENV).map(|(_, v)| v);
        let config = crate::config::Config::load().ok().and_then(|c| c.session.cpu_class);
        Self::resolve(profile, std::env::var(ENV).ok(), config, default_for(kind, argv))
    }

    /// Off macOS: `normal`, with nothing read.
    #[cfg(not(target_os = "macos"))]
    pub fn for_session<'a>(
        _kind: crate::config::HarnessKind,
        _argv: &[String],
        _harness_env: impl IntoIterator<Item = (&'a str, &'a str)>,
    ) -> Self {
        Self::Normal
    }

    /// First valid of profile, env, config, else `default`; bad ones warn.
    pub fn resolve(
        profile: Option<&str>,
        daemon: Option<String>,
        config: Option<Self>,
        default: Self,
    ) -> Self {
        let named = |source: &str, value: Option<&str>| {
            let value = value?;
            let class = Self::parse(value);
            if class.is_none() {
                tracing::warn!(
                    "{source} {ENV}={value:?} names no CPU class (normal, dynamic, background)"
                );
            }
            class
        };
        named("profile env", profile)
            .or_else(|| named("daemon env", daemon.as_deref()))
            .or(config)
            .unwrap_or(default)
    }

    /// Lowers held harness `pid` (unreaped child or host-reported live; else a reused pid is
    /// hit) after its start. `Background`: group at `qos::AGENT_NICE`, then macOS background class.
    /// `Normal`: macOS untouched; Linux the agent nice, host session too. `ACPMUX_QOS=off` skips the
    /// nice. True if lowered.
    pub fn enter(self, pid: u32) -> bool {
        // Linux: agent tier only. macOS background also takes start-time children (MCP servers).
        let tier = || crate::qos::enabled() && imp::to_agent_tier(pid);
        match self {
            Self::Background => {
                let tier = tier();
                imp::set_background(pid, true) || tier
            }
            Self::Normal | Self::Dynamic => cfg!(target_os = "linux") && tier(),
        }
    }
}

/// At exec, drops an inherited background class or utility disk tier (macOS); every start
/// has a deadline (module docs, item 1).
pub fn start_at_normal(cmd: &mut tokio::process::Command) {
    // Only with acpmux QoS on; else keep a starter's `taskpolicy -d`. Hook reads no env.
    #[cfg(target_os = "macos")]
    let reset_disk = crate::qos::enabled();
    #[cfg(target_os = "macos")]
    // SAFETY: the hook runs in the child between fork and exec and makes one setpriority(2) and
    // at most one setiopolicy_np(3) call on itself: no allocation, no lock, async-signal-safe. It
    // never fails the spawn: a harness whose class could not be cleared starts as before.
    unsafe {
        cmd.pre_exec(move || {
            libc::setpriority(libc::PRIO_DARWIN_PROCESS, 0, 0);
            if reset_disk {
                crate::qos::default_disk_io();
            }
            Ok(())
        });
    }
    // A negative-nice daemon (`daemon_priority.rs`) never lends its rank to a harness.
    #[cfg(unix)]
    // SAFETY: as above: getpriority(2) and setpriority(2) on itself, async-signal-safe.
    unsafe {
        cmd.pre_exec(|| {
            crate::qos::at_least_default_nice();
            Ok(())
        });
    }
    #[cfg(not(unix))]
    let _ = cmd;
}

/// Clears a background class others set on `pid` or its starter (macOS), which
/// [`start_at_normal`] can't; `pid` as in [`CpuClass::enter`].
pub fn clear_running(pid: u32) -> bool {
    imp::set_background(pid, false)
}

/// Cap per class change: a build forks many compilers, a few µs each.
pub const CLASS_TREE_MAX: usize = 1024;

/// Background class `on`/off for `pid` and its running descendants (kernel-read, up to
/// [`CLASS_TREE_MAX`]; macOS). Returns how many accepted.
pub fn set_tree_background(pid: u32, on: bool) -> usize {
    imp::tree_pids(pid, CLASS_TREE_MAX).into_iter().filter(|p| imp::set_background(*p, on)).count()
}

/// Whether `pid` is in background class.
pub fn is_background(pid: u32) -> Option<bool> {
    imp::is_background(pid)
}

/// Out of background class during a person's turn (`on`), back after (module docs, item 6);
/// agent nice stays. `pid` as in [`CpuClass::enter`].
pub fn person_turn(pid: u32, on: bool) -> bool {
    imp::set_background(pid, !on)
}

/// Harness state at a stalled/failed start, read for one pid (`proc_pidinfo`, `/proc`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HarnessState {
    pub pid: u32,
    /// Base priority: 4 bg, 20 utility (`qos.rs`), 31 default.
    pub priority: i32,
    /// `PRIO_DARWIN_BG` (priority <= 4).
    pub background: bool,
    /// Seconds since it started.
    pub ran_secs: u64,
    /// CPU time it used, user and system, in milliseconds.
    pub cpu_ms: u64,
    pub threads: i32,
    /// Threads running or runnable; 0 when all wait.
    pub threads_running: i32,
    /// Harness plus its children (agent, MCP servers); totals sum over them.
    pub processes: i32,
    /// Pages read from disk/swap: work while short of memory.
    pub pageins: u64,
    /// Its own program name (`sr2`, `claude`), so an error says which process it read.
    #[serde(skip_serializing_if = "String::is_empty")]
    pub name: String,
    /// The earliest-started process it still has, if any: for a launcher (`sr2 claude`) usually
    /// its agent. An error names it, so a start that stalled before the launcher started its agent
    /// reads apart from one whose agent is slow (#36028: the stall was in `claude`, after `sr2`
    /// started it).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub first_child: Option<ChildSeen>,
}

/// The first process a harness started, as a start's deadline error names it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ChildSeen {
    pub pid: u32,
    pub name: String,
    pub cpu_ms: u64,
    pub pageins: u64,
}

/// The CPU time a harness must use in a [`WORK_WINDOW`] to count as working: an idle launcher's
/// runtime spends some on its own. An `sr2` waiting on a stopped `claude` used 0.6 ms per 10 s
/// (2026-11-05, #36028), so "any change" kept a harness that did nothing counted as working and its
/// start never ended. A harness short of memory still reads pages in, and one short of CPU has a
/// thread ready, so neither needs this budget to count as working.
pub const WORK_CPU_MS: u64 = 5;

/// [`WORK_CPU_MS`]'s span; faster readers keep the older read this long, so the bar is a rate.
pub const WORK_WINDOW: std::time::Duration = std::time::Duration::from_secs(10);

impl HarnessState {
    /// Any work since `earlier`: a running thread, a page-in, a process change, or [`WORK_CPU_MS`]
    /// per [`WORK_WINDOW`] (at least one window's worth). Only waiting on input or a lock does none.
    pub fn worked_since(&self, earlier: &HarnessState, between: std::time::Duration) -> bool {
        let windows = between.max(WORK_WINDOW).as_millis() as f64 / WORK_WINDOW.as_millis() as f64;
        self.threads_running > 0
            || self.cpu_ms.abs_diff(earlier.cpu_ms) as f64 >= WORK_CPU_MS as f64 * windows
            || self.pageins != earlier.pageins
            || self.processes != earlier.processes
    }
}

/// `pid`'s state (macOS, Linux); None if ended or refused.
pub fn harness_state(pid: u32) -> Option<HarnessState> {
    imp::state(pid)
}

/// Cumulative CPU ticks of `pid` (Linux `/proc/<pid>/stat` utime+stime, macOS kernel); else None.
pub fn harness_cpu_ticks(pid: u32) -> Option<u64> {
    imp::cpu_ticks(pid)
}

/// `root` and its descendants (no listing; at most 64 macOS, 256 Linux; else `root` alone).
/// Read by `hub/session_usage.rs` (RFD 0072 piece 2).
pub fn own_tree(root: u32) -> Vec<u32> {
    imp::own_tree(root)
}

/// `/proc/<pid>/stat` from field 3 on.
#[cfg(target_os = "linux")]
pub fn stat_fields(pid: u32) -> Option<Vec<String>> {
    imp::stat(pid)
}

/// What a start's deadline error can say about its harness.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HarnessSeen {
    /// The start had not spawned it yet.
    NotStarted,
    /// It ended.
    Ended,
    /// Running, state unreadable.
    Unread,
    Running(HarnessState),
}

impl HarnessSeen {
    /// Running at background class.
    pub fn background(&self) -> Option<&HarnessState> {
        match self {
            Self::Running(state) if state.background => Some(state),
            _ => None,
        }
    }

    /// Suffix for `agent_start`'s deadline error; empty if unknown.
    pub fn detail(&self) -> String {
        match self {
            Self::NotStarted => "; its agent process had not started".to_owned(),
            Self::Ended => "; its agent process is not running".to_owned(),
            Self::Unread => String::new(),
            Self::Running(state) => format!("; {state}"),
        }
    }
}

impl HarnessState {
    /// The class's name for people: "background" or "normal".
    pub fn class(&self) -> &'static str {
        if self.background { "background" } else { "normal" }
    }
}

impl std::fmt::Display for HarnessState {
    /// One clause for an error a person reads (no vendor names).
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let named = if self.name.is_empty() { String::new() } else { format!(", {}", self.name) };
        write!(
            f,
            "its agent process (pid {}{named}, {} process{} in all) is alive at {} CPU class (priority {}), ran {} s, used {:.1} s of CPU, {} of {} threads running, {} page-ins",
            self.pid,
            self.processes,
            if self.processes == 1 { "" } else { "es" },
            self.class(),
            self.priority,
            self.ran_secs,
            self.cpu_ms as f64 / 1000.0,
            self.threads_running,
            self.threads,
            self.pageins,
        )?;
        // Only when it was read: an empty name means the platform names no process.
        if self.name.is_empty() {
            return Ok(());
        }
        match &self.first_child {
            Some(child) => write!(
                f,
                "; the first process it started is {} (pid {}), which used {:.1} s of CPU and {} page-ins",
                child.name,
                child.pid,
                child.cpu_ms as f64 / 1000.0,
                child.pageins,
            ),
            None => write!(f, "; it has started no process"),
        }
    }
}

/// `pid`'s process group (it leads one: `agent_host/host.rs`, `agent/command.rs`): its
/// start's children and, on Linux, all threads to [`crate::qos::AGENT_NICE`] in one call, no
/// listing; later children inherit. Never raises.
#[cfg(any(target_os = "macos", target_os = "linux"))]
fn lower_group(pid: u32) -> bool {
    // `id_t` is the pid's own width on both platforms.
    let group: libc::id_t = pid;
    if group == 0 {
        return false;
    }
    // `getpriority` answers -1 both for nice -1 and for an error: errno says which.
    #[cfg(target_os = "macos")]
    // SAFETY: the calling thread's errno.
    let errno = || unsafe { libc::__error() };
    #[cfg(target_os = "linux")]
    // SAFETY: the calling thread's errno.
    let errno = || unsafe { libc::__errno_location() };
    // SAFETY: plain syscalls on a group its caller holds the leader of; the kernel checks that
    // each process runs as this user. `PRIO_PGRP`'s get answers the group's lowest nice.
    unsafe {
        *errno() = 0;
        let now = libc::getpriority(libc::PRIO_PGRP, group);
        if *errno() != 0 {
            return false;
        }
        now >= crate::qos::AGENT_NICE
            || libc::setpriority(libc::PRIO_PGRP, group, crate::qos::AGENT_NICE) == 0
    }
}

#[cfg(target_os = "macos")]
mod imp {
    use super::HarnessState;

    pub(super) fn to_agent_tier(pid: u32) -> bool {
        super::lower_group(pid)
    }

    /// `PRIO_DARWIN_BG` `on`/off for `pid`.
    pub(super) fn set_background(pid: u32, on: bool) -> bool {
        // Never 0: that is the caller itself.
        let id: libc::id_t = pid;
        if id == 0 {
            return false;
        }
        let value = if on { libc::PRIO_DARWIN_BG } else { 0 };
        // SAFETY: plain syscall; the kernel checks that `pid` runs as this user.
        let set = unsafe { libc::setpriority(libc::PRIO_DARWIN_PROCESS, id, value) } == 0;
        if !set {
            tracing::debug!(
                pid,
                on,
                "setpriority(PRIO_DARWIN_PROCESS) failed: {}",
                std::io::Error::last_os_error()
            );
        }
        set
    }

    pub(super) fn tree_pids(pid: u32, max: usize) -> Vec<u32> {
        let Some(root) = libc::c_int::try_from(pid).ok().filter(|p| *p > 0) else {
            return Vec::new();
        };
        tree_bounded(root, max).into_iter().filter_map(|(p, _)| u32::try_from(p).ok()).collect()
    }

    pub(super) fn is_background(pid: u32) -> Option<bool> {
        let id: libc::id_t = pid;
        if id == 0 {
            return None;
        }
        let errno = || unsafe { libc::__error() };
        unsafe {
            *errno() = 0;
            let value = libc::getpriority(libc::PRIO_DARWIN_PROCESS, id);
            (*errno() == 0).then_some(value != 0)
        }
    }

    /// `proc_pidinfo` as `T`.
    ///
    /// # Safety
    /// `T`: `flavor`'s int-only struct.
    unsafe fn pidinfo<T>(pid: libc::c_int, flavor: libc::c_int) -> Option<T> {
        let mut out = std::mem::MaybeUninit::<T>::zeroed();
        let size = libc::c_int::try_from(std::mem::size_of::<T>()).ok()?;
        // SAFETY: the buffer is `size` bytes of a `T`, which the kernel fills for this flavor.
        let n = unsafe { libc::proc_pidinfo(pid, flavor, 0, out.as_mut_ptr().cast(), size) };
        // SAFETY: the kernel wrote all `size` bytes (a short answer is refused above).
        (n == size).then(|| unsafe { out.assume_init() })
    }

    /// Tree cap: a launcher, agent and MCP servers are few; a build fork costs no more.
    const TREE_MAX: usize = 64;

    /// `root`'s descendants with their parents (`root`'s 0), up to [`TREE_MAX`]; no listing.
    fn tree(root: libc::c_int) -> Vec<(libc::c_int, libc::c_int)> {
        tree_bounded(root, TREE_MAX)
    }

    /// [`tree`] with its bound `max`.
    fn tree_bounded(root: libc::c_int, max: usize) -> Vec<(libc::c_int, libc::c_int)> {
        let max = max.max(1);
        let mut all = vec![(root, 0)];
        let mut next = 0;
        let mut kids = vec![0 as libc::c_int; max];
        while next < all.len() && all.len() < max {
            let parent = all[next].0;
            let bytes = libc::c_int::try_from(std::mem::size_of_val(kids.as_slice())).unwrap_or(0);
            // SAFETY: the buffer holds `bytes` bytes of pids, which the kernel fills.
            let n = unsafe { libc::proc_listchildpids(parent, kids.as_mut_ptr().cast(), bytes) };
            let n = usize::try_from(n).unwrap_or(0).min(max);
            for kid in kids[..n].iter().copied() {
                if all.len() == max {
                    break;
                }
                if kid > 0 && !all.iter().any(|(p, _)| *p == kid) {
                    all.push((kid, parent));
                }
            }
            next += 1;
        }
        all
    }

    pub(super) fn own_tree(root: u32) -> Vec<u32> {
        let Ok(root) = libc::c_int::try_from(root) else { return Vec::new() };
        tree(root).into_iter().filter_map(|(pid, _)| u32::try_from(pid).ok()).collect()
    }

    // Deprecated for the `mach2` crate, which acpmux doesn't use; not defective.
    #[allow(deprecated)]
    pub(super) fn state(pid: u32) -> Option<HarnessState> {
        let id = libc::c_int::try_from(pid).ok().filter(|p| *p > 0)?;
        // SAFETY: proc_taskinfo is the integer-only struct PROC_PIDTASKINFO writes.
        let task: libc::proc_taskinfo = unsafe { pidinfo(id, libc::PROC_PIDTASKINFO) }?;
        // SAFETY: proc_bsdinfo is the integer-only struct PROC_PIDTBSDINFO writes.
        let bsd: libc::proc_bsdinfo = unsafe { pidinfo(id, libc::PROC_PIDTBSDINFO) }?;
        // The task's CPU times are in Mach time units (nanoseconds only on Intel).
        let mut base = libc::mach_timebase_info { numer: 1, denom: 1 };
        // SAFETY: the call fills the struct it is given.
        let ok = unsafe { libc::mach_timebase_info(&mut base) } == 0;
        let (numer, denom) = if ok && base.denom != 0 {
            (u128::from(base.numer), u128::from(base.denom))
        } else {
            (1, 1)
        };
        let (mut ticks, mut threads, mut running, mut pageins, mut processes) =
            (0u128, 0i32, 0i32, 0u64, 0i32);
        let to_ms = |ticks: u128| {
            u64::try_from(ticks.saturating_mul(numer) / denom / 1_000_000).unwrap_or(u64::MAX)
        };
        // The harness itself, then each process under it that is still there to read.
        let kids: Vec<(libc::c_int, libc::c_int, libc::proc_taskinfo)> = tree(id)
            .into_iter()
            .skip(1)
            .filter_map(|(kid, parent)| {
                // SAFETY: proc_taskinfo is the integer-only struct PROC_PIDTASKINFO writes.
                let task = unsafe { pidinfo(kid, libc::PROC_PIDTASKINFO) }?;
                Some((kid, parent, task))
            })
            .collect();
        // Its first process: of those it started itself, the one that started first.
        let first_child = kids
            .iter()
            .filter(|(_, parent, _)| *parent == id)
            .filter_map(|(kid, _, t)| {
                // SAFETY: proc_bsdinfo is the integer-only struct PROC_PIDTBSDINFO writes.
                let b: libc::proc_bsdinfo = unsafe { pidinfo(*kid, libc::PROC_PIDTBSDINFO) }?;
                Some(((b.pbi_start_tvsec, b.pbi_start_tvusec), *kid, name_of(&b), t))
            })
            .min_by_key(|(started, kid, _, _)| (*started, *kid))
            .map(|(_, kid, name, t)| super::ChildSeen {
                pid: u32::try_from(kid).unwrap_or(0),
                name,
                cpu_ms: to_ms(u128::from(t.pti_total_user.saturating_add(t.pti_total_system))),
                pageins: u64::try_from(t.pti_pageins).unwrap_or(0),
            });
        let rest = kids.iter().map(|(_, _, t)| *t);
        for t in std::iter::once(task).chain(rest) {
            ticks += u128::from(t.pti_total_user.saturating_add(t.pti_total_system));
            threads = threads.saturating_add(t.pti_threadnum);
            running = running.saturating_add(t.pti_numrunning);
            pageins = pageins.saturating_add(u64::try_from(t.pti_pageins).unwrap_or(0));
            processes += 1;
        }
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        Some(HarnessState {
            pid,
            priority: task.pti_priority,
            // MAXPRI_THROTTLE: the base priority of a darwinbg task.
            background: task.pti_priority <= 4,
            ran_secs: now.saturating_sub(bsd.pbi_start_tvsec),
            cpu_ms: to_ms(ticks),
            threads,
            threads_running: running,
            processes,
            pageins,
            name: name_of(&bsd),
            first_child,
        })
    }

    /// Long name, else short (NUL-ended).
    fn name_of(bsd: &libc::proc_bsdinfo) -> String {
        let text = |chars: &[libc::c_char]| {
            let bytes: Vec<u8> =
                chars.iter().take_while(|c| **c != 0).map(|c| c.to_ne_bytes()[0]).collect();
            String::from_utf8_lossy(&bytes).into_owned()
        };
        let long = text(&bsd.pbi_name);
        if long.is_empty() { text(&bsd.pbi_comm) } else { long }
    }

    pub(super) fn cpu_ticks(pid: u32) -> Option<u64> {
        state(pid).map(|state| state.cpu_ms)
    }
}

#[cfg(target_os = "linux")]
mod imp {
    use super::HarnessState;

    pub(super) fn set_background(_pid: u32, _on: bool) -> bool {
        false
    }

    pub(super) fn tree_pids(_pid: u32, _max: usize) -> Vec<u32> {
        Vec::new()
    }

    pub(super) fn is_background(_pid: u32) -> Option<bool> {
        None
    }

    /// Group ([`super::lower_group`]) and session (agent host's, `agent_host/link.rs`) to
    /// [`crate::qos::AGENT_NICE`]: autogroup shares go by session nice. Never the daemon's session.
    pub(super) fn to_agent_tier(pid: u32) -> bool {
        let lowered = super::lower_group(pid);
        let Ok(target) = libc::pid_t::try_from(pid) else { return lowered };
        // SAFETY: getsid reads; a pid that is gone answers -1.
        let (theirs, ours) = unsafe { (libc::getsid(target), libc::getsid(0)) };
        if lowered && theirs > 0 && theirs != ours {
            lower_autogroup(pid);
        }
        lowered
    }

    /// `/proc/<pid>/autogroup` to [`crate::qos::AGENT_NICE`] (needs `CONFIG_SCHED_AUTOGROUP`, no
    /// CPU cgroup). Machine-wide one change per 100 ms; `EAGAIN` keeps it.
    fn lower_autogroup(pid: u32) {
        let path = format!("/proc/{pid}/autogroup");
        // "/autogroup-123 nice 0"
        let now = std::fs::read_to_string(&path).ok().and_then(|text| {
            text.split_whitespace().last().and_then(|nice| nice.parse::<libc::c_int>().ok())
        });
        if now.is_none_or(|nice| nice >= crate::qos::AGENT_NICE) {
            return;
        }
        if let Err(e) = std::fs::write(&path, crate::qos::AGENT_NICE.to_string()) {
            tracing::debug!(pid, "lowering {path}: {e}");
        }
    }

    /// Fields after the final `)`: the command may hold spaces.
    pub(super) fn stat(pid: u32) -> Option<Vec<String>> {
        let raw = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
        let (_, fields) = raw.rsplit_once(')')?;
        Some(fields.split_whitespace().map(str::to_owned).collect())
    }

    /// `utime`, `stime` (fields 14, 15) at indexes 11, 12.
    fn ticks(pid: u32) -> Option<u64> {
        let fields = stat(pid)?;
        let user = fields.get(11)?.parse::<u64>().ok()?;
        let system = fields.get(12)?.parse::<u64>().ok()?;
        Some(user.saturating_add(system))
    }

    pub(super) fn cpu_ticks(pid: u32) -> Option<u64> {
        ticks(pid)
    }

    /// The kernel's clock ticks per second (`USER_HZ`), for `/proc` CPU times.
    fn clock_ticks() -> u64 {
        // SAFETY: sysconf reads a constant.
        let hz = unsafe { libc::sysconf(libc::_SC_CLK_TCK) };
        u64::try_from(hz).ok().filter(|hz| *hz > 0).unwrap_or(100)
    }

    /// Children per thread's `children`; none sans `CONFIG_PROC_CHILDREN`.
    fn children(pid: u32) -> Vec<u32> {
        let Ok(tasks) = std::fs::read_dir(format!("/proc/{pid}/task")) else { return Vec::new() };
        let mut kids = Vec::new();
        for task in tasks.flatten() {
            let Ok(text) = std::fs::read_to_string(task.path().join("children")) else { continue };
            kids.extend(text.split_whitespace().filter_map(|k| k.parse::<u32>().ok()));
        }
        kids
    }

    /// `(pid, parent)` for `pid` and descendants, at most 256.
    fn tree(root: u32) -> Vec<(u32, u32)> {
        let mut out = vec![(root, 0)];
        let mut i = 0;
        while i < out.len() && out.len() < 256 {
            let (pid, _) = out[i];
            for kid in children(pid) {
                if !out.iter().any(|(p, _)| *p == kid) {
                    out.push((kid, pid));
                }
            }
            i += 1;
        }
        out
    }

    pub(super) fn own_tree(root: u32) -> Vec<u32> {
        tree(root).into_iter().map(|(pid, _)| pid).collect()
    }

    /// How many of `pid`'s threads were on a CPU or ready for one (`R`) when read.
    fn running_threads(pid: u32) -> i32 {
        let Ok(tasks) = std::fs::read_dir(format!("/proc/{pid}/task")) else { return 0 };
        let mut running = 0;
        for task in tasks.flatten() {
            let Ok(raw) = std::fs::read_to_string(task.path().join("stat")) else { continue };
            if raw.rsplit_once(')').and_then(|(_, f)| f.split_whitespace().next()) == Some("R") {
                running += 1;
            }
        }
        running
    }

    fn comm(pid: u32) -> String {
        std::fs::read_to_string(format!("/proc/{pid}/comm"))
            .map(|s| s.trim_end().to_owned())
            .unwrap_or_default()
    }

    /// Faults are major (page-ins); start is boot ticks.
    struct Record {
        ticks: u64,
        threads: i32,
        majflt: u64,
        priority: i32,
        started: u64,
    }

    /// Index 9 `majflt`, 11/12 times, 15 prio, 17 threads, 19 start.
    fn record(pid: u32) -> Option<Record> {
        let f = stat(pid)?;
        let num = |i: usize| f.get(i).and_then(|v| v.parse::<u64>().ok());
        Some(Record {
            ticks: num(11)?.saturating_add(num(12)?),
            majflt: num(9).unwrap_or(0),
            priority: f.get(15).and_then(|v| v.parse::<i32>().ok()).unwrap_or(20),
            threads: i32::try_from(num(17).unwrap_or(1)).unwrap_or(i32::MAX),
            started: num(19).unwrap_or(0),
        })
    }

    /// `pid`'s tree state from `/proc` (no-hangs, 2026-11-24: else Linux `StartWatch` starts never ended).
    pub(super) fn state(pid: u32) -> Option<HarnessState> {
        let root = record(pid)?;
        let hz = clock_ticks();
        let to_ms = |ticks: u64| ticks.saturating_mul(1000) / hz;
        let (mut ticks, mut threads, mut running, mut pageins, mut processes) =
            (0u64, 0i32, 0i32, 0u64, 0i32);
        let mut first: Option<(u64, u32, Record)> = None;
        for (p, parent) in tree(pid) {
            let Some(r) = record(p) else { continue };
            ticks = ticks.saturating_add(r.ticks);
            threads = threads.saturating_add(r.threads);
            running = running.saturating_add(running_threads(p));
            pageins = pageins.saturating_add(r.majflt);
            processes += 1;
            if parent == pid && first.as_ref().is_none_or(|(at, k, _)| (r.started, p) < (*at, *k)) {
                first = Some((r.started, p, r));
            }
        }
        let uptime = std::fs::read_to_string("/proc/uptime")
            .ok()
            .and_then(|s| s.split_whitespace().next().and_then(|v| v.parse::<f64>().ok()))
            .unwrap_or(0.0) as u64;
        let first_child = first.map(|(_, kid, r)| super::ChildSeen {
            pid: kid,
            name: comm(kid),
            cpu_ms: to_ms(r.ticks),
            pageins: r.majflt,
        });
        Some(HarnessState {
            pid,
            priority: root.priority,
            // Linux has no background class acpmux sets (`set_background`).
            background: false,
            ran_secs: uptime.saturating_sub(root.started / hz),
            cpu_ms: to_ms(ticks),
            threads,
            threads_running: running,
            processes,
            pageins,
            name: comm(pid),
            first_child,
        })
    }
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
mod imp {
    use super::HarnessState;

    pub(super) fn set_background(_pid: u32, _on: bool) -> bool {
        false
    }

    pub(super) fn tree_pids(_pid: u32, _max: usize) -> Vec<u32> {
        Vec::new()
    }

    pub(super) fn is_background(_pid: u32) -> Option<bool> {
        None
    }

    pub(super) fn to_agent_tier(_pid: u32) -> bool {
        false
    }

    pub(super) fn state(_pid: u32) -> Option<HarnessState> {
        None
    }

    pub(super) fn cpu_ticks(_pid: u32) -> Option<u64> {
        None
    }

    pub(super) fn own_tree(root: u32) -> Vec<u32> {
        vec![root]
    }
}

#[cfg(test)]
#[path = "cpu_class_tests.rs"]
mod tests;
