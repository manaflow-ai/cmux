//! Shared leaf primitives used by `cmux-tui-lib` and its extracted sub-crates.

#[cfg(unix)]
pub mod agent_start_host;
pub mod app_action_help;
#[cfg(unix)]
pub mod app_identity;
pub mod build_identity_store;
pub mod feature_flags;
#[cfg(unix)]
pub mod launchd_refresh;
#[cfg(unix)]
pub mod machine_identity;
#[cfg(unix)]
pub mod machine_secrets;
#[cfg(unix)]
pub mod platform_client;
pub mod program_name;
#[cfg(unix)]
pub mod route_select;
pub mod shutdown_flag;
pub mod startup_notice;
#[cfg(all(any(test, feature = "test-support"), unix))]
pub mod test_exec;
