//! Fleet placement, scheduling, host health/drain/load monitoring, worktree/trust/settings,
//! and remote command routing extracted from `acpmux`.

#![allow(clippy::too_many_arguments, clippy::type_complexity, clippy::result_large_err)]
#![cfg_attr(not(unix), allow(dead_code, unused_imports, unused_variables, unused_mut))]

pub(crate) use acpmux_rpc::rpc;
pub(crate) use acpmux_sandbox::daemon_parts;
#[cfg(test)]
pub(crate) use acpmux_store::disk_writer;
pub(crate) use acpmux_store::{config, home_fs, store};
pub(crate) use cmux_deadline::timeout;

pub mod autocloud_enroll;
pub mod bg_exit_masking;
pub mod cell_report;
pub mod clock_text;
pub mod cloud_host;
pub mod cwd_pin;
pub mod death_route;
pub mod device_chat;
pub mod disk_evict;
pub mod disk_usage;
pub mod fleet_elastic;
pub mod fork_spec;
pub mod heap_sample;
pub mod heavy_precheck;
pub mod host_drain;
pub mod host_drain_hold;
pub mod host_label;
pub mod host_load;
pub mod host_load_watch;
pub mod host_pressure;
pub mod lane_death_watch;
pub mod log_repeats;
pub mod log_sink;
pub mod oom_rank;
pub mod own_bin;
pub mod place_mode;
pub mod place_move;
pub mod place_pin;
pub mod placement;
pub mod protected_folders;
#[cfg(target_os = "linux")]
pub mod quiet_dirs;
pub mod rearm;
pub mod rebalance;
pub mod run_ask;
pub mod run_elsewhere;
pub mod self_command;
pub mod shell_words;
pub mod sr2_cost_labels;
pub mod ssh_target;
pub mod state_read_cache;
// fleet-only-ok: exposes the pre-existing acpmux::subrouter_session module moved verbatim into acpmux-placement
pub mod subrouter_session;
pub mod subsession_worktree;
pub mod suggestion_gate;
pub mod surge_triage;
pub mod trust;
pub mod trust_auto;
pub mod user_settings;
pub mod which_on_path;

/// Hook for `acpmux::tool_env::var` so placement code honors gateway task-local env overrides
/// when linked into `acpmux`, while falling back to `std::env::var` standalone.
pub mod tool_env {
    use std::sync::OnceLock;

    static READER: OnceLock<fn(&str) -> Option<String>> = OnceLock::new();

    pub fn install_reader(reader: fn(&str) -> Option<String>) {
        let _ = READER.set(reader);
    }

    pub fn var(key: &str) -> Option<String> {
        match READER.get() {
            Some(reader) => reader(key),
            None => std::env::var(key).ok(),
        }
    }
}
