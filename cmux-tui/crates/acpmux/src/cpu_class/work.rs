//! A held harness’s work over a launch sampling window.

use serde::Serialize;

/// What a harness was doing when its start missed its deadline or failed, read from the kernel
/// with no process listing (`proc_pidinfo` or `/proc/<pid>/stat` for the one pid).
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HarnessState {
    pub pid: u32,
    /// Its scheduler base priority: 4 at background class, 20 under the agent hosts' utility
    /// clamp (`qos.rs`), 31 at the default.
    pub priority: i32,
    /// At background class (`PRIO_DARWIN_BG`, whatever set it): priority 4 or lower.
    pub background: bool,
    /// Seconds since it started.
    pub ran_secs: u64,
    /// CPU time it used, user and system, in milliseconds.
    pub cpu_ms: u64,
    pub threads: i32,
    /// Its threads on a CPU or ready for one when read: 0 while every thread waits (on the disk,
    /// memory, a lock or input).
    pub threads_running: i32,
    /// Its processes: the harness and those it started (a launcher's agent, its MCP servers).
    /// CPU time, threads and page-ins are the sums over them.
    pub processes: i32,
    /// Pages it read in from disk or swap: the work a harness does while memory is short and
    /// every thread waits on a page.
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

/// The span [`WORK_CPU_MS`] is measured over. A reader that reads more often keeps its older read
/// until this much time has passed (`HarnessState::worked_since`), so the bar is a rate, the same
/// at any tick.
pub const WORK_WINDOW: std::time::Duration = std::time::Duration::from_secs(10);

impl HarnessState {
    /// Whether it did any work in the `between` since `earlier`: a thread on a CPU, a page read
    /// in, a process started or ended, or [`WORK_CPU_MS`] of CPU time per [`WORK_WINDOW`] (never
    /// less than one window's worth, so a read sooner than a window asks for the whole budget). A
    /// loaded host or short memory slows that down; only a harness that waits on input or a lock
    /// does none of it.
    pub fn worked_since(&self, earlier: &HarnessState, between: std::time::Duration) -> bool {
        let windows = between.max(WORK_WINDOW).as_millis() as f64 / WORK_WINDOW.as_millis() as f64;
        self.threads_running > 0
            || self.cpu_ms.abs_diff(earlier.cpu_ms) as f64 >= WORK_CPU_MS as f64 * windows
            || self.pageins != earlier.pageins
            || self.processes != earlier.processes
    }
}

/// What a start's deadline error can say about its harness.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HarnessSeen {
    /// The start had not spawned it yet.
    NotStarted,
    /// It ended.
    Ended,
    /// It runs, and its state cannot be read (the platform lacks accounting, or the kernel refused).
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

    /// The clause a start's deadline error ends with (`agent_start`, the pool's start): what its
    /// harness was doing. Empty when that is not known.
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
