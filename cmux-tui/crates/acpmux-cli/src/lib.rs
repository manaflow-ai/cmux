//! The `acpmux` command line: `entry` is the program (the `acpmux` binary and `cmux acp` both
//! call it); `command` is the clap argument grammar; `run` dispatches a parsed command.
//!
//! Shared CLI-adjacent library helpers used by the daemon, hub, server, or MCP server live in
//! `acpmux::cli` and are re-exported here so CLI modules keep uniform paths without pulling
//! `clap` into `acpmux`.

#![allow(clippy::too_many_arguments, clippy::type_complexity, clippy::result_large_err)]
#![recursion_limit = "256"]
#![cfg_attr(not(unix), allow(dead_code, unused_imports, unused_variables, unused_mut))]

// Shared non-clap modules from `acpmux::cli` re-exported at the CLI root.
pub use acpmux::cli::{
    bounded_child, cloud_join, consent_grant, daemon_service_spec, errors, harness,
    harness_folder, harness_login, harness_login_cloud, harness_registry, harness_secret,
    host_candidates_core, host_vault, hosts, hub_reply, is_daemon_run, last_reply, list_read,
    ls_far, ls_ssh, machine_auth, machine_consent, mesh_node_key, output, owned_child, place,
    plain_attach, resolve, select, send_relay, sender, session_key, session_move_carry,
    session_move_plan, slow_notice, ssh_join, steer_reply, worktree_add,
};
#[cfg(unix)]
pub use acpmux::cli::{host_broker_forward, process_census, process_owner};

pub mod account;
pub mod app_bridge;
pub mod app_open;
pub(crate) mod archive;
pub(crate) mod audit_export;
pub mod beads;
pub mod bg;
pub mod bridge;
pub mod care;
pub mod care_paused;
pub mod channel;
pub mod chats;
pub mod ci_wait;
pub mod cli_agent;
pub mod cli_wrappers;
pub mod cmux_forward;
pub mod command;
pub mod command_daemon;
pub mod command_harness;
pub mod command_host;
pub mod command_new;
pub mod command_session;
pub(crate) mod consent_admin;
pub(crate) mod consent_grant_cli;
pub mod daemon_felt;
pub mod daemon_heap;
pub mod daemon_placement;
pub mod daemon_service;
pub mod daemon_stats;
pub mod desktop;
pub mod detach;
pub mod entry;
pub mod fetch;
pub mod fork_merge;
pub mod fork_run;
pub mod forum;
pub mod gh_content;
pub mod gh_merged;
pub mod gh_read;
pub mod gh_shim;
pub mod gh_write;
pub mod group;
pub mod handoff;
pub mod harness_cli;
pub mod harness_run;
pub(crate) mod help_examples;
pub(crate) mod hold_line;
pub mod hook_register;
pub mod host_agents;
pub mod host_approvals;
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
pub(crate) mod icon_fit;
pub(crate) mod icon_input;
pub mod join_input;
pub mod ledger;
pub mod ls_table;
pub mod machine_deps;
pub mod machine_hypervisor;
pub mod machine_logout;
pub mod memory;
pub mod mesh_control;
pub(crate) mod new_relay;
pub mod notices;
pub(crate) mod one_shot;
pub mod orchestrate;
pub mod pairing;
pub mod peer_status;
pub mod pr_wait;
pub mod process;
pub mod race;
pub(crate) mod register;
pub(crate) mod reply_address;
pub mod resume_here;
pub mod resume_here_ask;
pub(crate) mod resume_report;
pub mod retry;
pub mod run;
pub mod run_elsewhere_carrier;
pub mod scorecard;
pub mod search_all;
#[path = "send_notice_cli.rs"]
pub(crate) mod send_notice;
pub mod session_folder;
pub mod session_inbox;
pub mod session_limits;
pub mod session_queue;
pub mod session_search;
pub(crate) mod session_tail;
pub mod session_turn_cap;
pub mod shutdown;
#[cfg(test)]
mod skill_coverage_tests;
pub(crate) mod soft_delete;
pub mod standing_grant;
pub mod stdio;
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
pub mod watchdog_hold;
pub mod who_else;
pub mod worktree;

#[cfg(test)]
mod test_exec;
#[cfg(test)]
mod test_stack;

#[cfg(test)]
mod split_contract_tests {
    use clap::Args as _;

    /// Keep `acpmux::server::remote_guard::hint::NEW_FLAG_SPECS` 100% synchronized with clap's
    /// `NewArgs` grammar so `acpmux` never needs `clap` as a dependency.
    #[test]
    fn new_flag_specs_matches_clap_new_args() {
        let cmd = crate::command_new::NewArgs::augment_args(clap::Command::new("new"));
        let mut expected: Vec<(String, Option<String>, Vec<String>, Option<char>, bool)> = cmd
            .get_arguments()
            .filter(|a| a.get_long().is_some() || a.get_short().is_some())
            .map(|a| {
                let mut aliases: Vec<String> = a
                    .get_all_aliases()
                    .into_iter()
                    .flatten()
                    .map(str::to_owned)
                    .collect();
                aliases.sort();
                (
                    a.get_id().as_str().to_owned(),
                    a.get_long().map(str::to_owned),
                    aliases,
                    a.get_short(),
                    a.get_action().takes_values(),
                )
            })
            .collect();
        expected.sort();

        let mut actual: Vec<(String, Option<String>, Vec<String>, Option<char>, bool)> =
            acpmux::server::remote_guard::hint::NEW_FLAG_SPECS
                .iter()
                .map(|s| {
                    let mut aliases: Vec<String> =
                        s.aliases.iter().map(|a| (*a).to_owned()).collect();
                    aliases.sort();
                    (
                        s.id.to_owned(),
                        s.long.map(str::to_owned),
                        aliases,
                        s.short,
                        s.takes_value,
                    )
                })
                .collect();
        actual.sort();

        assert_eq!(actual, expected, "NEW_FLAG_SPECS drifted from command_new::NewArgs");
    }

    #[test]
    fn move_timeout_defaults_to_ten_minutes() {
        use crate::command::{Cli, Command, flatten};
        use clap::Parser as _;
        let parse =
            |argv: &[&str]| match flatten(Cli::try_parse_from(argv).unwrap().command.unwrap()) {
                Command::MoveSessions(a) => a.timeout,
                _ => panic!("not a move"),
            };
        assert_eq!(
            parse(&["acpmux", "session", "move", "a", "--machine", "m", "--after-turn"]),
            600
        );
        assert_eq!(
            parse(&[
                "acpmux",
                "session",
                "move",
                "a",
                "--machine",
                "m",
                "--after-turn",
                "--timeout",
                "30"
            ]),
            30
        );
    }
}
