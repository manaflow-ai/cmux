//! The `acpmux` command line: `entry` is the program (the `acpmux` binary
//! and `cmux acp` both call it); `command` is the argument grammar; `run`
//! dispatches a parsed command; `output` formats what the daemon answers;
//! `orchestrate` holds the commands other agents and scripts call; `handoff`
//! is `continue`; `errors` maps every failure to one exit code and envelope.

pub mod app_bridge;
pub mod app_open;
pub(crate) mod archive;
pub(crate) mod audit_export;
pub mod beads;
pub mod bg;
pub(crate) use crate::bounded_child;
pub mod account;
pub mod bridge;
pub mod channel;
pub mod chats;
pub mod ci_wait;
pub mod cli_agent;
pub mod cloud_join;
pub mod command;
pub mod command_daemon;
pub mod command_harness;
pub mod command_host;
pub mod command_new;
pub mod command_session;
pub(crate) mod consent_admin;
pub mod consent_grant;
pub mod daemon_felt;
pub mod daemon_heap;
pub mod daemon_placement;
pub mod daemon_service;
pub mod daemon_stats;
pub mod desktop;
pub mod detach;
pub mod entry;
pub mod errors;
pub mod fetch;
pub mod forum;
pub mod gh_shim;
pub mod group;
pub mod handoff;
pub mod harness;
pub mod harness_folder;
pub mod harness_login;
pub mod harness_login_cloud;
pub mod harness_registry;
pub mod harness_run;
pub mod harness_secret;
pub(crate) mod help_examples;
pub(crate) mod hold_line;
pub mod hook_register;
pub mod host_agents;
pub mod host_approvals;
#[cfg(unix)]
pub mod host_broker_forward;
pub mod host_budget;
pub mod host_candidates;
pub mod host_enroll;
pub mod host_join_doctor;
pub mod host_peering;
#[cfg(all(unix, feature = "hub-carrier"))]
pub mod host_pipe;
pub(crate) mod host_sandbox;
pub mod host_ssh_key;
pub mod host_steps;
pub mod host_vault;
pub mod hosts;
pub(crate) mod hub_reply;
pub(crate) mod icon_fit;
pub(crate) mod icon_input;
pub mod join_input;
pub(crate) mod last_reply;
pub mod ledger;
pub(crate) mod list_read;
pub(crate) mod ls_far;
pub(crate) mod ls_ssh;
pub mod ls_table;
pub mod mac_read_grants;
pub mod machine_auth;
pub mod machine_logout;
pub mod memory;
pub(crate) mod one_shot;
pub(crate) mod owned_child;
pub mod scorecard;
pub mod standing_grant;
pub mod watchdog_hold;
pub(crate) use crate::machine_consent;
pub mod machine_deps;
pub mod machine_hypervisor;
pub mod mesh_control;
pub(crate) mod new_relay;
pub use crate::mesh_node_key;
pub mod fork_run;
pub mod gh_content;
pub mod gh_merged;
pub mod gh_read;
pub mod gh_write;
pub mod notices;
pub mod orchestrate;
pub mod output;
pub mod pairing;
pub mod peer_status;
pub mod place;
pub(crate) mod plain_attach;
pub mod pr_wait;
pub mod process;
#[cfg(unix)]
pub mod process_census;
#[cfg(unix)]
pub mod process_owner;

/// Whether `argv` runs `daemon run` (the acpmux daemon). Every OS: the vault egress proxy asks.
pub(crate) fn is_daemon_run(argv: &[String]) -> bool {
    argv.windows(2).any(|w| matches!(w, [a, b] if a == "daemon" && b == "run"))
}
pub mod fork_merge;
pub mod race;
pub(crate) mod register;
pub(crate) mod reply_address;
pub mod resolve;
pub mod resume_here;
pub mod resume_here_ask;
pub(crate) mod resume_report;
pub mod retry;
pub mod run;
pub mod run_elsewhere_carrier;
pub mod search_all;
pub(crate) mod select;
pub(crate) mod send_notice;
pub(crate) mod send_relay;
pub mod sender;
pub mod session_folder;
pub mod session_inbox;
pub mod session_limits;
pub(crate) mod session_move_carry;
pub(crate) mod session_move_plan;
pub mod session_queue;
pub mod session_search;
pub(crate) mod session_tail;
pub mod session_turn_cap;
pub mod shutdown;
pub(crate) mod soft_delete;
pub(crate) use crate::slow_notice;
pub mod care;
pub mod care_paused;
#[cfg(all(test, acpmux_tests_cli))]
mod cmux_commands_tests;
pub mod cmux_forward;
#[cfg(all(test, acpmux_tests_cli))]
mod skill_coverage_tests;
pub mod ssh_join;
pub mod stdio;
pub(crate) mod steer_reply;
pub mod task;
pub(crate) mod tools_mcp;
pub mod trigger;
pub mod trigger_chat;
pub mod uniichat_agent;
pub mod uniichat_login;
pub(crate) mod unknown_command;
pub(crate) mod unknown_flag;
pub mod warm_home;
pub mod watch;
pub mod who_else;
pub mod worktree;
pub mod worktree_add;
