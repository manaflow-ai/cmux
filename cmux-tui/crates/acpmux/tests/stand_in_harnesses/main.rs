//! Stand-in acpmux integration tests for harnesses, model catalogs, presets, local apps, and
//! web modes (`daemon_env::Process::stand_in()`).
//!
//! Split alongside `stand_in_remote`, `stand_in_sessions`, and `stand_in_tests` so rustc can
//! compile and link the stand-in suite in parallel across four balanced binaries instead of one
//! single-crate bottleneck.

#[path = "../support/daemon_env.rs"]
mod daemon_env;
#[allow(dead_code)]
const HERMETIC: daemon_env::Process = daemon_env::Process::stand_in();

mod catalog_rpc;
mod chief_builtin_presets;
mod claude_auth_env;
mod claude_native_messaging;
mod claude_reasoning;
mod claude_stream_budget;
mod claude_stream_timing;
mod codex_bridge_budget;
mod codex_bridge_config;
mod codex_live_catalog;
mod folder_harness;
mod harness_breadth_matrix;
mod harness_bun_binding;
mod harness_bytes;
mod harness_fixture;
mod harness_health;
mod harness_helpers;
mod harness_rediscovered_at_start;
mod harness_restart;
mod harness_update_prefix;
mod live_models;
mod local_app_origin;
mod local_app_presets;
mod local_app_trust_gate;
mod opencode_policy;
mod opencode_task_subagents;
mod unattended_presets;
mod web_mode_current;
mod web_mode_drift;
mod web_modes_op;
mod web_token_rotation_connections;
