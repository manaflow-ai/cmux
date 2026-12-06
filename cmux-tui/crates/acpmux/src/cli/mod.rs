//! Shared CLI-adjacent library helpers kept in `acpmux` because the daemon, hub, server, MCP
//! server, or `cmux-tui` depend on them directly (without `clap` or the command grammar, which
//! live in `acpmux-cli`).

pub use crate::bounded_child;
pub mod cloud_join;
pub mod consent_grant;
pub mod daemon_service_spec;
pub mod errors;
pub mod fanout_core;
pub mod harness;
pub mod harness_folder;
pub mod harness_login;
pub mod harness_login_cloud;
pub mod harness_registry;
pub mod harness_secret;
#[cfg(unix)]
pub mod host_broker_forward;
pub mod host_candidates_core;
pub mod host_vault;
pub mod hosts;
pub mod hub_reply;
pub mod last_reply;
pub mod list_read;
pub mod ls_far;
pub mod ls_ssh;
pub mod machine_auth;
pub use crate::machine_consent;
pub use crate::mesh_node_key;
pub mod output;
pub mod owned_child;
pub mod place;
pub mod plain_attach;
#[cfg(unix)]
pub mod process_census;
#[cfg(unix)]
pub mod process_owner;
pub mod race_core;
pub mod resolve;
pub mod run;
pub mod select;
pub mod send_async_core;
pub mod send_notice;
pub mod send_relay;
pub mod sender;
pub mod session_inbox_core;
pub mod session_key;
pub mod session_move_carry;
pub mod session_move_plan;
pub use crate::slow_notice;
pub mod ssh_join;
pub mod steer_reply;
pub mod watch_core;
pub mod who_else_core;
pub mod worktree_add;

/// Whether `argv` runs `daemon run` (the acpmux daemon). Every OS: the vault egress proxy asks.
pub fn is_daemon_run(argv: &[String]) -> bool {
    argv.windows(2).any(|w| matches!(w, [a, b] if a == "daemon" && b == "run"))
}
