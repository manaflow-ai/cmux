//! A session scope's memory ceiling, told to the heavy tools that run in it, so that a lint or
//! build sizes itself to the room it has instead of growing until the kernel ends it.
//!
//! The ceiling (`session_budget.rs`) keeps the agent alive, but the tool still dies: the census
//! of 2026-11-29 12:04Z counted 0 agent kills since cmux#67020 and 21 tool kills on two slots in
//! the hours before (huge-blue: python3, clippy, rustc, cargo; lane-19: tsgolint 9 times, 6 GB
//! each). tsgolint is a Go program whose heap grows until its GC is told a limit, with one checker
//! per `GOMAXPROCS`; cargo starts one rustc per core whatever the memory. Each reads a standard
//! variable, set here as a default:
//!
//! - `GOMEMLIMIT`: the Go runtime's soft heap limit; its GC works harder as the heap nears it.
//!   [`GO_HEAP_TENTHS`] of the room (the rest: stacks, mapped files, non-Go memory).
//! - `GOMAXPROCS`: one per [`GO_WORKER_BYTES`] of room, at most the scope's cores.
//! - `CARGO_BUILD_JOBS`: one rustc per [`RUSTC_JOB_BYTES`] of room, at most the scope's cores.
//!
//! - `CLAUDE_CODE_TOOL_MEMORY_LIMIT`: the tool cgroup's share of the room, in bytes
//!   (`session_budget::tool_room`; the tasks slice beside it gets the rest). Claude Code then runs every command it
//!   starts (Bash, MCP and LSP servers, hooks, subagents) in its own tool cgroup beside the
//!   harness's scope (`<session slice>/claude-code-bash`), capped there, and tells the agent a
//!   command died at the limit. Before, they ran in the harness's `run-r*.scope` itself, so a lint
//!   at the session's cap took the agent's room with it (p4's census, 2026-11-29: 8 kills of
//!   tsgolint in vm-d6adf898's run-r scope). Other harnesses ignore it.
//!
//! The room is the scope's `MemoryMax` less `HARNESS_RESERVE` for the agent beside the tool
//! (at most half), split between Claude Code's tool cgroup and the session's tasks slice. The Go
//! and cargo values size to the smaller share, since the same env reaches both. A background task's env is its session harness's (`hub/bg_tasks.rs`
//! `bg_env`), so it gets the same values; its own scope is the session's total less the same
//! reserve (`session_budget::task_memory_max`). A value the person's login shell, the daemon's
//! env or the profile sets wins, and a scope with no memory ceiling sets none.
// Only Linux reads a session scope's budget; the rest is its arithmetic.
#![cfg_attr(not(target_os = "linux"), allow(dead_code))]

use crate::session_budget::{Budget, tasks_room, tool_room};

const GIB: u64 = 1 << 30;
/// `GOMEMLIMIT`'s share of the room, in tenths.
pub(crate) const GO_HEAP_TENTHS: u64 = 7;
/// Room per Go worker: lane-19's tsgolint over cmux's webviews peaked near 6 GB on 4 checkers.
pub(crate) const GO_WORKER_BYTES: u64 = 3 * GIB / 2;
/// Room per rustc job: an acpmux-sized crate's rustc peaks near 2 GB in a debug build.
pub(crate) const RUSTC_JOB_BYTES: u64 = 2 * GIB;

/// The variables these tools read.
pub(crate) const KEYS: [&str; 4] =
    ["GOMEMLIMIT", "GOMAXPROCS", "CARGO_BUILD_JOBS", "CLAUDE_CODE_TOOL_MEMORY_LIMIT"];

/// The values for a scope with `budget` on a host of `host_cores`; empty with no memory ceiling.
pub(crate) fn for_budget(budget: &Budget, host_cores: u64) -> Vec<(&'static str, String)> {
    if budget.memory_max == 0 {
        return Vec::new();
    }
    let tools = tool_room(budget.memory_max);
    let room = tools.min(tasks_room(budget.memory_max));
    // `CPUQuota` is a percent of one core; none means every core.
    let cores = match budget.cpu_quota / 100 {
        0 => host_cores,
        n => n.min(host_cores.max(1)),
    }
    .max(1);
    let per = |unit: u64| (room / unit).clamp(1, cores).to_string();
    vec![
        (KEYS[0], format!("{}MiB", (room / 10 * GO_HEAP_TENTHS) >> 20)),
        (KEYS[1], per(GO_WORKER_BYTES)),
        (KEYS[2], per(RUSTC_JOB_BYTES)),
        (KEYS[3], tools.to_string()),
    ]
}

/// [`for_budget`] for this host's session scope, read as `session_scope` reads it, less the keys
/// `set` already names. Linux only: elsewhere no session scope holds a ceiling.
pub(crate) fn for_session(
    env: &std::collections::BTreeMap<String, String>,
    set: impl Fn(&str) -> bool,
) -> Vec<(&'static str, String)> {
    #[cfg(target_os = "linux")]
    {
        let host = crate::session_budget::this_host();
        let get = crate::session_scope::knob_reader(env, crate::session_scope::daemon_limits());
        let budget = Budget::read(&get, &host);
        for_budget(&budget, host.cores).into_iter().filter(|(k, _)| !set(k)).collect()
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = (env, set);
        Vec::new()
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "heavy_tool_env_tests.rs"]
mod tests;
