//! Consolidated env-mutating integration tests running under `daemon_env::Process::stand_in()`.
//!
//! Each test acquires `env_guard::lock()` (async) or `env_guard::lock_blocking()` (sync) and
//! restores any mutated environment variables on drop, eliminating 53 redundant links of `acpmux`.

#![allow(clippy::duplicate_mod, clippy::needless_borrow)]

#[path = "../support/daemon_env.rs"]
mod daemon_env;
const HERMETIC: daemon_env::Process =
    daemon_env::Process::stand_in().keep(&["ACPMUX_REQUIRE_BWRAP"]);

#[path = "../support/env_guard.rs"]
pub(crate) mod env_guard;

#[cfg(unix)]
mod admission_redirect;
mod admission_subsessions;
mod agent_displays;
#[cfg(unix)]
mod agent_host;
mod agent_tools;
mod cache_compact;
#[cfg(unix)]
mod carrier_faults;
mod chat_fork;
mod chat_secrets;
mod claude_plugin_dirs_env;
mod complete_rpc;
#[cfg(target_os = "macos")]
mod cpu_class;
#[cfg(unix)]
mod dispatch_last_resort;
mod fix_from_link;
mod full_access_managed;
mod full_access_resume;
mod full_access_setting;
mod full_access_subsessions;
mod github_broker;
mod hunk_summary_rpc;
mod launch_credential;
#[cfg(unix)]
mod peer_admission_origin;
mod peer_degraded;
#[cfg(unix)]
mod peer_dispatch_origin;
mod peer_long_turn;
#[cfg(unix)]
mod peer_request_deadlines;
mod peer_status;
mod plan_build;
mod probe_cwd;
mod probe_no_credential_prompt;
mod probe_refresh_unlisted;
mod registry_one_click_install;
mod remote_sandbox;
mod routes_account_home;
mod routes_antigravity_switch_fork;
mod routes_cloud_gateway;
mod routes_codex_login;
mod routes_codex_shadow;
mod routes_file_secret;
mod routes_rpc;
mod routing_env;
mod send_attach_family;
#[cfg(unix)]
mod session_control_peer_cli;
mod session_lineage;
mod session_mcp_servers;
mod session_new_worktree;
#[cfg(unix)]
mod start_mode;
mod start_mode_settings;
mod subsession_cwd_swap;
mod subsession_fork;
mod subsession_runs;
mod subsession_trust;
mod subsession_trust_inherit;
mod subsession_working;
mod subsessions;
mod subsessions_delivery;
mod subsessions_questions;
mod subsessions_safety;
mod subsessions_worktree;
mod surgery;
mod tool_inventory;
mod trust_canonical;
