//! Consolidated integration tests running under `daemon_env::Process::stand_in().keep(...)`.
//!
//! Each suite previously linked the whole `acpmux` binary (~220 MiB each) only to pass through
//! disjoint optional bench/knob environment variables. Grouping them cuts 11 binaries to 1.

#![recursion_limit = "256"]
#![allow(clippy::duplicate_mod, clippy::needless_borrow)]

#[path = "../support/daemon_env.rs"]
mod daemon_env;

const HERMETIC: daemon_env::Process = daemon_env::Process::stand_in().keep(&[
    "ACPMUX_BENCH_CHATS",
    "ACPMUX_BENCH_GOD_MB",
    "ACPMUX_BENCH_ROUNDS",
    "ACPMUX_CODEX_LIVE",
    "ACPMUX_DELTA_N",
    "ACPMUX_DELTA_ROUNDS",
    "ACPMUX_DURESS_CPU_X",
    "ACPMUX_FUZZ_ROUNDS",
    "ACPMUX_FUZZ_SEED",
    "ACPMUX_GOD_DAEMON_BIN",
    "ACPMUX_GOD_SCALE",
    "ACPMUX_GOD_SHAPES",
    "ACPMUX_HANDOFF_GAP_OUT",
    "ACPMUX_IDLE_SUBS",
    "ACPMUX_IDLE_SUBS_OUT",
    "ACPMUX_IDLE_SUBS_WINDOW_S",
    "ACPMUX_REATTACH_BUDGET_MS",
    "ACPMUX_REATTACH_CLOSED",
    "ACPMUX_REATTACH_IDLE",
    "ACPMUX_REATTACH_LIVE",
    "ACPMUX_REATTACH_OPEN_BUDGET_MS",
    "ACPMUX_REATTACH_RECORDS",
    "ACPMUX_REATTACH_SCAN_DELAY_MS",
    "ACPMUX_REQUIRE_BWRAP",
    "ACPMUX_SCALE_CLOSED_PCT",
    "ACPMUX_SCALE_DHAT_DIR",
    "ACPMUX_SCALE_IDLE_SECS",
    "ACPMUX_SCALE_LS_REPEATS",
    "ACPMUX_SCALE_NS",
    "ACPMUX_SCALE_PEERS",
    "ACPMUX_SCALE_PER_PEER",
    "ACPMUX_SCALE_PROBES",
    "ACPMUX_SCALE_SECS",
    "ACPMUX_SUBSESSIONS_LIVE_CLAUDE",
    "ACPMUX_SUBSESSIONS_LIVE_CODEX",
    "ACPMUX_TEST_BINARY",
    "CMUX_CI_STEP_KEY",
    "CMUX_FAULT_PARALLEL",
    "CMUX_FAULT_RUNS",
    "CMUX_FAULT_SEED",
    "CMUX_FAULT_SEED_BASE",
    "FPW_BYTES",
    "FPW_DURESS_TURNS",
    "FPW_LOADS",
    "FPW_PROFILES",
    "FPW_RUNS",
    "FPW_WINDOWS",
]);

mod delta_cost;
#[cfg(unix)]
mod durable_agents;
#[cfg(unix)]
mod file_put_window_bench;
#[cfg(unix)]
mod fuzz_crash_durable;
mod hub_rejoin_duress;
mod permission_matrix;
mod person_allow;
mod rc_faults;
mod remote_sandbox_linux;
mod sessions_scale;
mod startup_accept_bench;
