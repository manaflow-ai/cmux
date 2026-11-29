//! A scope's memory ceiling, told to the heavy tools that run in it, so that a lint or build sizes
//! itself to the room it has instead of growing until the kernel ends it.
//!
//! A ceiling alone (`session_budget.rs`) keeps the agent alive, but the tool still dies: p4's
//! census of 2026-11-29 12:04Z counted 0 agent kills since cmux#67020 and 21 tool kills on two
//! Freestyle slots in the hours before (huge-blue: python3, clippy, rustc, cargo; lane-19:
//! tsgolint 9 times). tsgolint is a Go program that type-checks one program per worker, one
//! worker per `GOMAXPROCS`, and its heap grows freely until its GC is told a limit; cargo starts a
//! rustc per core whatever the memory. Each reads a standard variable:
//!
//! - `GOMEMLIMIT`: the Go runtime's soft heap limit; its GC works harder as the heap nears it.
//!   [`GO_HEAP_SHARE`] of the room (the rest is its stacks, mapped files and the non-Go memory).
//! - `GOMAXPROCS`: Go's parallelism, one per [`GO_WORKER_BYTES`] of room, at most the scope's
//!   cores.
//! - `CARGO_BUILD_JOBS`: one rustc per [`RUSTC_JOB_BYTES`] of room, at most the scope's cores.
//!
//! The room is the scope's `MemoryMax` less [`HARNESS_RESERVE`] for the agent beside the tool.
//! Each variable is only a default: the person's, the profile's or the login shell's own value is
//! applied after it and wins, and a scope with no memory ceiling sets none.

use crate::session_budget::{Budget, HARNESS_RESERVE};

const GIB: u64 = 1 << 30;
/// The heap share of the room `GOMEMLIMIT` gets, in tenths.
pub(crate) const GO_HEAP_SHARE: u64 = 7;
/// Room per Go worker: a tsgolint checker over cmux's webviews held about 1.5 GB of heap
/// (lane-19's 5.7 GB peak over its 4 workers, 2026-11-29).
pub(crate) const GO_WORKER_BYTES: u64 = 3 * GIB / 2;
/// Room per rustc job: an acpmux crate's rustc peaks at about 2 GB in a debug build.
pub(crate) const RUSTC_JOB_BYTES: u64 = 2 * GIB;

/// The variables a scope with `budget` gives the tools run in it; empty with no memory ceiling.
pub(crate) fn for_budget(budget: &Budget) -> Vec<(&'static str, String)> {
    if budget.memory_max == 0 {
        return Vec::new();
    }
    let room = budget.memory_max.saturating_sub(HARNESS_RESERVE.min(budget.memory_max / 2));
    // CPUQuota is a percent of one core; none means the whole machine.
    let cores = match budget.cpu_quota / 100 {
        0 => std::thread::available_parallelism().map_or(1, |n| n.get() as u64),
        n => n,
    };
    let per = |unit: u64| (room / unit).clamp(1, cores.max(1)).to_string();
    vec![
        ("GOMEMLIMIT", format!("{}MiB", room / 10 * GO_HEAP_SHARE >> 20)),
        ("GOMAXPROCS", per(GO_WORKER_BYTES)),
        ("CARGO_BUILD_JOBS", per(RUSTC_JOB_BYTES)),
    ]
}

#[cfg(test)]
#[path = "tool_env_tests.rs"]
mod tests;
