//! Consolidated integration tests running under `daemon_env::Process::deny().keep(...)`.
//!
//! Each suite previously linked the whole `acpmux` binary (~220 MiB each) only to pass through
//! disjoint optional bench/knob environment variables. Grouping them cuts 13 binaries to 1.

#![allow(clippy::duplicate_mod, clippy::needless_borrow)]

#[path = "../support/daemon_env.rs"]
mod daemon_env;

const HERMETIC: daemon_env::Process = daemon_env::Process::deny().tools(&["node"]).keep(&[
    "ACPMUX_COST_ATTACHED",
    "ACPMUX_COST_CHUNKS",
    "ACPMUX_COST_DAEMON_BIN",
    "ACPMUX_COST_DHAT_DIR",
    "ACPMUX_COST_DHAT_TOP",
    "ACPMUX_COST_NS",
    "ACPMUX_COST_ROUNDS",
    "ACPMUX_COST_SETTLE_SECS",
    "ACPMUX_COST_STREAMING",
    "ACPMUX_COST_WINDOWS",
    "ACPMUX_COST_WINDOW_SECS",
    "ACPMUX_HANDOFF_GOD_SCALE",
    "ACPMUX_HANDOFF_RUNS",
    "ACPMUX_HOT_MODULE",
    "ACPMUX_HOT_SWAP_TO",
    "ACPMUX_MEMORY_BENCH_BINARY",
    "ACPMUX_MEMORY_BENCH_CHATS",
    "ACPMUX_MEMORY_BENCH_LEFTOVERS",
    "ACPMUX_MEMORY_BUDGET_MB",
    "ACPMUX_PEER_SNAPSHOT_CPU_MS",
    "ACPMUX_PEER_SNAPSHOT_PEAK_MB",
    "ACPMUX_REQUIRE_BWRAP",
    "ACPMUX_SCALE_CATALOGS",
    "ACPMUX_SCALE_CHATS",
    "ACPMUX_SCALE_DHAT_DIR",
    "ACPMUX_SCALE_TURNS",
    "ACPMUX_STARTUP_BENCH_EVENTS",
    "ACPMUX_STARTUP_BENCH_SESSIONS",
    "ACPMUX_STARTUP_BUDGET_MS",
    "ACPMUX_STEADY_CHATS",
    "ACPMUX_STEADY_GROWTH_MB",
    "ACPMUX_STEADY_ROUNDS",
    "ACPMUX_STEADY_WARMUP",
    "ACPMUX_SUMMARY_TOOLS_OUTPUT",
    "ACPMUX_TAIL_BIN",
    "ACPMUX_TAIL_LOG_MB",
    "ACPMUX_TAIL_MEASURE_ONLY",
    "ACPMUX_TEST_BINARY",
    "ACPMUX_WAIT_BENCH_SECS",
    "ACPMUX_WATCHDOG_GOD_SCALE",
    "ACPMUX_WATCHDOG_RUNS",
    "BENCH_DIR",
    "CASES",
    "CHATS",
    "CMUX_CHROME_HEADLESS_SHELL",
    "CMUX_HISTORY_BROWSER_BUN",
    "CMUX_HISTORY_PACKED_PAGES",
    "CMUX_HISTORY_WEBVIEWS",
    "COLD_RTT_MS",
    "COLD_RUNS",
    "DAEMON_LOG",
    "DEADLINE_S",
    "FAST_CHECKS_OUT",
    "NO_EARLY",
    "PAGES",
    "ROUNDS",
    "TURNS",
]);

mod agent_login;
mod chats_transcript;
mod daemon_handoff;
mod daemon_memory;
mod daemon_summary_tools;
mod linux_sandbox_keeper;
mod local_sessions_cost;
mod machine_join;
mod peer_cold_connect_bench;
mod reconnect_bench;
mod session_tail_orphan;
mod startup_load;
mod stop_watchdog;
mod web_image_attachments;
