//! Stand-in acpmux integration tests for daemon lifecycle, CLI, policies, watchers, and core
//! runtime flows (`daemon_env::Process::stand_in()`).
//!
//! Split alongside `stand_in_harnesses`, `stand_in_remote`, and `stand_in_sessions` so rustc can
//! compile and link the stand-in suite in parallel across four balanced binaries instead of one
//! single-crate bottleneck.

#[path = "../support/daemon_env.rs"]
mod daemon_env;
#[allow(dead_code)]
const HERMETIC: daemon_env::Process = daemon_env::Process::stand_in();

mod additional_directories;
mod admission;
mod agent_channels;
mod agent_launch_deny;
mod bg_resume_blocked;
mod caller_declared_cli;
mod cli_disk_writes;
mod cli_ergonomics;
mod cli_parse_errors;
mod cmux_tools_answer;
mod conn_auth;
mod cwd_pin;
mod daemon_log_blocked;
mod daemon_open_file_limit;
mod daemon_page_memory;
mod daemon_unused_exit;
mod disallowed_tools;
mod dispatch_durable;
mod durable_watch_lifecycle;
mod durable_watch_rpc;
mod elevation_leak;
mod forum;
mod fuzz_g_prompt_accept_race;
mod gateway_new_wake;
mod host_lifetime;
mod host_start_wave;
mod lane_reports;
mod launch_roots;
mod launcher_modes;
mod mcp_control_tools;
mod meta_save_kill_point;
mod meta_save_order;
mod no_keychain;
mod owner_phone_deferred;
mod owner_phone_is_the_app;
mod pairing;
mod permission_json_cli;
mod person_auto_start;
mod person_policy_grant;
mod person_prompt_activity;
mod process_census_rpc;
mod stuck_liveness_cli;
mod suggestion_gate_per_person;
mod supervisor_faults;
mod time_watch_wake;
mod tools_mcp;
mod trust_set_home_rule;
mod typed_errors;
mod watch_cli;
mod workspace_roots;
