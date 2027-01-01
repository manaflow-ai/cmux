//! acpmux: tmux for coding-agent harnesses.
//!
//! A daemon keeps ACP agent processes alive as named sessions, records every
//! wire message, and serves the standard ACP protocol plus a small
//! `_acpmux/*` extension to any number of attached clients.

// Imported from manaflow-ai/acpmux with these structural lints already
// violated in many render and RPC signatures. Refactoring them is separate
// work from moving the crate into the cmux-tui workspace.
#![allow(clippy::too_many_arguments, clippy::type_complexity, clippy::result_large_err)]
// The generated initialize capability reply is intentionally explicit; keep json! expansion bounded.
#![recursion_limit = "256"]
// The Windows port lands in steps (src/platform.rs): until the daemon runs
// there, code only its Unix paths reach is unused on Windows.
#![cfg_attr(not(unix), allow(dead_code, unused_imports, unused_variables, unused_mut))]
// A test shard (build.rs `test_shards`) compiles only some test modules: the shared test
// helpers the other shards use are unused there.
#![cfg_attr(acpmux_test_shard, allow(dead_code, unused_imports, unused_variables, unused_mut))]

/// This crate's directory, read when the code runs rather than when it compiles.
///
/// Cargo and nextest set `CARGO_MANIFEST_DIR` for every test, bench and `cargo run`
/// process. Read with `env!` it was baked into the test binary: the build cache
/// (kache) keys `CARGO_MANIFEST_DIR` by its absolute path, by design, because an
/// artifact that embeds it is only right in that one checkout. So the acpmux test
/// binary was never reused from another checkout, and rebuilding it took ~500 s of
/// a ~520 s warm build. Outside Cargo it falls back to the current directory.
#[doc(hidden)]
pub fn manifest_dir() -> &'static str {
    static DIR: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    DIR.get_or_init(|| match std::env::var("CARGO_MANIFEST_DIR") {
        Ok(dir) if !dir.is_empty() => dir,
        _ => std::env::current_dir()
            .map(|dir| dir.to_string_lossy().into_owned())
            .unwrap_or_else(|_| ".".to_owned()),
    })
}

/// `manifest_dir()` joined with `suffix` (which starts with `/`), as the
/// `concat!(env!("CARGO_MANIFEST_DIR"), suffix)` it replaces: one leaked string
/// per distinct suffix.
#[doc(hidden)]
pub fn manifest_path(suffix: &'static str) -> &'static str {
    use std::collections::HashMap;
    use std::sync::{Mutex, OnceLock};
    static PATHS: OnceLock<Mutex<HashMap<&'static str, &'static str>>> = OnceLock::new();
    let mut paths =
        PATHS.get_or_init(Default::default).lock().unwrap_or_else(|poison| poison.into_inner());
    paths
        .entry(suffix)
        .or_insert_with(|| Box::leak(format!("{}{suffix}", manifest_dir()).into_boxed_str()))
}

pub mod abi_compat;
pub mod abi_hello;
pub(crate) mod block_on;
pub(crate) mod fast_mutex;
pub use acpmux_sandbox::accept_errors;
pub mod account_lifecycle;
pub(crate) mod acp_key_auth;
pub mod acpmux_mcp;
pub mod acpmux_mcp_names;
pub mod adopt;
pub mod adopt_antigravity;
pub use acpmux_session::adopt_live;
pub mod adopt_replay;
pub mod adopt_subagents;
pub use acpmux_session::adopt_tools;
pub mod agent;
pub mod agent_card;
pub mod agent_credentials;
pub mod agent_displays;
pub mod agent_env;
pub mod agent_guidance;
pub use acpmux_session::agent_home;
pub mod agent_host;
pub mod agent_launch_choices;
pub mod agent_link;
pub mod agent_login;
pub mod agent_sandbox;
pub mod agent_text;
pub mod agent_tools;
pub mod antigravity_transcript;
pub mod api;
pub use acpmux_session::artifact_store;
mod artifacts_fs;
pub mod artifacts_sync;
pub mod attach;
pub mod author;
pub use acpmux_placement::autocloud_enroll;
/// One budget and background priority for the agent CLIs the daemon starts unasked.
pub mod background_cli;
pub mod beads;
pub use acpmux_placement::bg_exit_masking;
pub mod bg_hook;
pub mod bg_run;
#[cfg(unix)]
pub mod bg_supervisor;
#[path = "cli/bounded_child.rs"]
pub(crate) mod bounded_child;
pub mod build_info;
pub mod byo_endpoint;
pub(crate) mod cache_rebuild;
pub use acpmux_session::caller_stats;
pub mod capabilities;
pub mod catalog;
pub mod chat_fork;
pub mod chat_place;
pub use acpmux_session::chat_size_fixture;
pub mod chatgpt;
pub mod chats;
pub mod ci_log_cache;
pub mod cited_memory;
pub mod class;
pub mod claude_auth;
mod claude_cloud_auth;
pub mod claude_inbox_relay;
pub mod claude_peers;
pub mod claude_stdio;
pub mod claude_token;
pub mod cli;
#[path = "cli/cloud_join.rs"]
pub mod cloud_join;
#[path = "cli/consent_grant.rs"]
pub mod consent_grant;
#[path = "cli/daemon_service.rs"]
pub mod daemon_service;
#[path = "cli/errors.rs"]
pub mod errors;
pub mod gh_shim_path;
#[path = "cli/harness_login.rs"]
pub mod harness_login;
#[path = "cli/harness_registry.rs"]
pub mod harness_registry;
#[path = "cli/host_candidates.rs"]
pub mod host_candidates;
#[path = "cli/host_enroll.rs"]
pub mod host_enroll;
#[path = "cli/host_join_doctor.rs"]
pub mod host_join_doctor;
#[path = "cli/host_peering.rs"]
pub mod host_peering;
#[path = "cli/hub_reply.rs"]
pub mod hub_reply;
#[path = "cli/join_input.rs"]
pub mod join_input;
#[path = "cli/last_reply.rs"]
pub mod last_reply;
#[path = "cli/list_read.rs"]
pub(crate) mod list_read;
#[path = "cli/ls_far.rs"]
pub mod ls_far;
#[path = "cli/ls_ssh.rs"]
pub mod ls_ssh;
#[path = "cli/ls_table.rs"]
pub mod ls_table;
#[path = "cli/machine_auth.rs"]
pub mod machine_auth;
#[path = "cli/output.rs"]
pub mod output;
#[path = "cli/owned_child.rs"]
pub(crate) mod owned_child;
#[path = "cli/place.rs"]
pub mod place;
#[cfg(unix)]
#[path = "cli/process_census.rs"]
pub mod process_census;
#[path = "cli/resolve.rs"]
pub mod resolve;
#[path = "cli/send_relay.rs"]
pub mod send_relay;
#[path = "cli/sender.rs"]
pub mod sender;
#[path = "cli/session_move_plan.rs"]
pub mod session_move_plan;
#[path = "cli/session_tail.rs"]
pub mod session_tail;
#[path = "cli/ssh_join.rs"]
pub mod ssh_join;
#[path = "cli/steer_reply.rs"]
pub mod steer_reply;
/// Whether `argv` runs `daemon run` (the acpmux daemon).
pub(crate) fn is_daemon_run(argv: &[String]) -> bool {
    argv.windows(2).any(|w| matches!(w, [a, b] if a == "daemon" && b == "run"))
}
pub mod cli_caller;
pub mod client;
pub(crate) mod client_deadline;
pub mod clock;
pub(crate) use acpmux_placement::clock_text;
pub mod close_why;
pub use acpmux_placement::cloud_host;
pub mod cloud_model_plane;
pub mod cloud_readme;
pub mod cloud_repo_mcp;
/// The pinned cmux-rd a joined Linux machine installs, and its `linux-host enable` (`cmux_rd.rs`).
pub mod cmux_rd;
/// The cmux-tui remote daemon this machine serves to its other machines (`cmux_tui_service.rs`).
#[cfg(feature = "hub-carrier")]
pub mod cmux_tui_service;
pub mod codex_app_server;
#[cfg(unix)]
mod codex_auth_file;
/// The opt-in bundled Codex app-server (Labs, off by default).
pub mod codex_bundle;
mod codex_cloud_auth;
pub mod codex_cmux_entry;
pub mod codex_dedupe;
pub mod codex_desktop;
mod codex_device_sign_in;
/// One shared `codex app-server` per login and launch; each chat a thread on it.
pub mod codex_pool;
pub mod codex_repo_gate;
mod codex_signed_out;
pub mod collate;
pub mod complete;
pub use acpmux_session::compose_wake;
pub mod computer_use;
pub mod config;
pub mod conn_origin;
/// Control and Screen switched from the owner's app on another machine, over the hub carrier
/// (`consent_grant_service.rs`, `cli/consent_grant.rs`).
#[cfg(feature = "hub-carrier")]
pub mod consent_grant_service;
pub mod context_inventory;
pub mod cpu_class;
pub mod customize_run;
pub use acpmux_placement::cwd_pin;
pub mod daemon;
pub(crate) mod daemon_parts;
pub(crate) mod daemon_pause;
pub mod daemon_priority;
pub mod daemon_skew;
mod dead_temps;
pub use acpmux_placement::death_route;
mod default_harness;
pub mod deliver;
pub mod deps;
pub mod desktop_bridge;
pub mod desktop_link;
pub mod directory_input;
pub use acpmux_placement::disk_evict;
pub use acpmux_placement::disk_usage;
pub(crate) mod disk_writer;
pub mod folder_instructions;
pub use acpmux_session::fork_place;
pub mod fork_risky;
pub use acpmux_placement::fork_spec;
#[cfg(all(test, unix))]
use acpmux_session::fork_tests;
pub mod forum;
pub(crate) mod forum_hosted_env;
pub mod forum_mcp;
pub mod frame_compress;
/// The always-on frame tally of the visible chat (`_acpmux/perf {op:"frames"}`).
pub mod frame_tally;
pub mod gauges;
pub use acpmux_session::generic_goal;
pub mod git_state;
pub mod github_app_token;
pub mod github_broker;
pub mod github_budget;
pub mod github_content;
#[cfg(unix)]
pub mod github_lane_mint;
#[cfg(unix)]
pub mod github_mcp;
pub mod github_merged;
pub mod github_pool;
pub mod github_rest_op;
#[cfg(unix)]
pub mod github_session_env;
pub use acpmux_session::god_fixture;
pub mod hook_owned_settings;
pub mod hook_providers;
pub mod hypervisor;
pub mod install_share;
/// Bounded journal reads reduced once into timestamped replay states.
pub use acpmux_session::journal_replay;
pub(crate) mod kept_credential;
#[path = "daemon/vsock_listener.rs"]
pub(crate) mod vsock_listener;
/// A test run's own keyring for kept credentials (`tests/support/daemon_env.rs`).
#[doc(hidden)]
pub use kept_credential::{TEST_KEYRING_ENV, forget_test_keyring};
pub mod key_check;
pub mod memory_follow;
pub mod model_router;
pub mod parked_wait;
pub(crate) mod pause_quiet;
#[cfg(unix)]
#[path = "cli/process_owner.rs"]
pub mod process_owner;
pub(crate) mod program_name;
pub mod spec_exec;
/// A message to a subagent stopped by an agent says the stop was no person's (`stop_note.rs`).
pub use acpmux_session::stop_note;
mod subscription_store;
mod subscriptions;
pub use subscriptions::openrouter::openrouter_login;
/// GitHub's MCP server needs the Cloud agent's unix socket (`github_mcp.rs`): elsewhere it is
/// never offered, and the command says so.
#[cfg(not(unix))]
pub mod github_mcp {
    pub const SERVER_NAME: &str = "github";

    pub fn available() -> bool {
        false
    }

    pub async fn run() -> anyhow::Result<()> {
        anyhow::bail!("acpmux github-mcp runs only on a cmux Cloud machine")
    }
}
/// Machines a Mac lends GitHub are unix machines (`github_session_env.rs`).
#[cfg(not(unix))]
pub mod github_session_env {
    pub fn lent() -> bool {
        false
    }
}
pub(crate) mod antigravity_memory;
pub mod github_status;
pub mod goal;
pub mod hand;
pub mod happy_dial;
pub mod harness_admin;
pub mod harness_config;
/// Shipped harness profile examples (`cmux harness add --example`): base layer, so the hub reads them.
pub mod harness_examples;
pub mod harness_fixture;
pub mod harness_health;
pub mod harness_icon_set;
pub mod harness_install;
pub mod harness_limits;
pub(crate) use acpmux_session::harness_magic_keys;
pub(crate) mod harness_memory;
#[path = "cli/harness_secret.rs"]
pub mod harness_secret;
pub(crate) mod harness_secret_ref;
pub(crate) mod heap_future;
pub mod heap_profile;
pub mod heap_return;
pub use acpmux_placement::heap_sample;
pub use acpmux_placement::heavy_precheck;
pub(crate) mod heavy_tool_env;
pub(crate) mod home_fs;
#[cfg(all(test, acpmux_tests_rest))]
mod home_writers_by_path_tests;
/// The lane-gh broker carried from another machine (`cli/host_broker_forward.rs`). Base layer (RFD 0280):
/// the hub's machine join and an agent's command env use it, and it uses only base modules.
#[cfg(unix)]
#[path = "cli/host_broker_forward.rs"]
pub mod host_broker_forward;
pub(crate) mod host_fingerprint;
pub use acpmux_placement::host_label;
pub mod host_load;
pub use acpmux_placement::host_load_watch;
pub use acpmux_placement::host_pressure;
#[path = "cli/host_vault.rs"]
pub mod host_vault;
pub mod hosted_mcp;
pub mod hosted_mcp_select;
#[path = "cli/hosts.rs"]
pub mod hosts;
pub mod hub;
/// The live stream to one's own machines through the platform's relay (`hub_carrier.rs`).
#[cfg(feature = "hub-carrier")]
pub mod hub_carrier;
/// The process that holds the far end of each held pipe past a daemon restart (`hub_carrier_pipe_host.rs`).
#[cfg(all(unix, feature = "hub-carrier"))]
pub mod hub_carrier_pipe_host;
#[cfg(all(windows, feature = "hub-carrier"))]
mod hub_carrier_session_windows;
pub(crate) mod hub_origin;
pub(crate) mod hub_parts;
pub mod hunk_summary;
pub mod idempotency;
#[cfg(windows)]
mod job;
mod joined_model_plane;
#[path = "server/peer_auth.rs"]
pub mod peer_auth;
pub mod projected_git_env;
mod starter_session_marks;
pub mod terminal_autocompact;
pub mod turns_file;
#[cfg(all(test, acpmux_tests_rest))]
mod unbuffered_json_reads_tests;
pub mod update_pending;
pub use acpmux_session::working_set;
/// `cmux github` and the GitHub MCP bridge on a joined machine ask its hub (`joined_model_plane`).
#[cfg(unix)]
pub use joined_model_plane::install_github_source;
pub mod chat_secrets;
pub mod exit_record;
/// When git on a Cloud machine cannot reach GitHub, told to the agent that starts or arrives there.
pub mod github_arrival;
/// Hot paths for the instruction-count bench (`benches/icount.rs`); not an API.
#[doc(hidden)]
pub mod icount;
pub use acpmux_placement::lane_death_watch;
pub mod launch_credential;
pub mod launch_policy;
pub mod left_on_mac;
pub mod link_v2;
pub(crate) mod machine_env_files;
#[cfg(target_os = "linux")]
pub(crate) use acpmux_sandbox::linux_sandbox;
pub mod list_bytes;
pub mod listener_record;
/// The TCP ports listening here, numbers only, for the person's other machines (`listening_ports.rs`).
pub mod listening_ports;
pub mod live_models;
pub mod local_stream;
pub mod lockdown;
pub mod log_keep;
pub use acpmux_placement::log_repeats;
pub use acpmux_placement::log_sink;
pub mod login_env;
pub mod lossy_lines;
#[cfg(test)]
mod lost_home_race_tests;
pub mod mac_lock;
/// Calls this machine runs for the person's other machines, over the hub carrier
/// (`machine_call_service.rs`).
#[cfg(feature = "hub-carrier")]
pub mod machine_call_service;
#[path = "cli/machine_consent.rs"]
pub(crate) mod machine_consent;
/// File and command actions for another of the person's machines (`machine_call_service.rs`).
pub mod machine_files;
pub(crate) mod machine_info;
/// Read grants: one folder here another of the person's machines may read (`machine_read_grant.rs`).
pub mod machine_read_grant;
pub(crate) mod machine_record;
/// A local route to each of the person's other machines' cmux-tui session (`machine_routes.rs`).
#[cfg(feature = "hub-carrier")]
pub mod machine_routes;
pub mod machine_self;
pub mod machine_tunnel;
pub mod machine_wake;
pub use acpmux_session::mailbox;
pub mod managed_codex;
pub mod mcp_args;
/// Each chat's `cmux` MCP server over loopback HTTP, started on use and stopped when idle.
pub mod mcp_gateway;
pub mod mcp_hint;
#[cfg(unix)]
pub mod mcp_pool;
pub mod memory_mount;
pub mod mesh;
pub mod mesh_control;
pub mod mesh_gate;
pub mod mesh_http;
pub mod mesh_node_key;
pub mod mesh_relay_config;
pub mod mesh_retry;
pub mod meta_fields;
pub mod model_copies;
pub mod model_settings;
pub mod name_match;
#[cfg(target_os = "macos")]
mod named_files_watch;
pub mod native;
pub mod no_panic;
pub mod notice_read;
pub mod offer_mcp;
pub(crate) mod ollama;
pub use acpmux_placement::oom_rank;
pub mod opaque_agent_id;
pub(crate) mod opencode_ask;
#[path = "daemon/owner_exit.rs"]
pub(crate) mod owner_exit;
#[cfg(windows)]
mod owner_only;
pub mod pairing;
pub mod parent_watch;
pub mod parse_budget;
pub mod path_canon;
pub mod peer;
pub(crate) use peer::health as peer_health;
pub mod peer_kept_tokens;
pub mod peer_last_good;
pub mod peer_link;
pub mod peer_verbs;
/// `_acpmux/remote.circuit`, the pipe host's redial of a pipe it holds (`remote_circuit.rs`).
pub mod remote_circuit;
pub(crate) use acpmux_placement::state_read_cache;
// How good a peer's link is (`quality` in `_acpmux/peers`), and RTT-scaled liveness waits.
pub mod peer_link_quality;
pub use acpmux_session::perf_trace;
// One host-wide gate for peer links' dials, so many dropped links do not redial in one instant.
pub mod peer_dial_gate;
pub(crate) mod peer_notice_outbox;
pub mod peer_starved;
// The dialing side of a peer's list stream: the mirror into the index (row 8, part two).
pub mod peer_mirror;
pub mod peer_path_stats;
pub mod peer_paths;
pub(crate) mod peer_row_patch;
pub mod peer_states;
pub mod person_proof;
pub mod person_tokens;
// The model picker's one rule, served as `_acpmux/pick/next` (`hub/pick_view.rs`).
pub mod pick_rule;
pub use acpmux_placement::place_move;
// A new chat's place mode (Auto, Cloud, one machine) and where it starts with it.
pub use acpmux_placement::fleet_elastic;
pub use acpmux_placement::place_mode;
// A chat's stored pin and the one-time migration that pins every older chat to its machine.
pub use acpmux_placement::place_pin;
pub mod placement;
// `acpmux machine cells`: lane hosts against their caps and the registry (RFD 0181 B2).
pub mod care_machine;
pub use acpmux_placement::cell_report;
pub(crate) use acpmux_placement::host_drain;
pub(crate) use acpmux_placement::host_drain_hold;
pub mod plan_build_records;
#[cfg(not(unix))]
mod platform;
pub mod pr_poller;
pub use acpmux_session::pricing;
mod private_file;
pub mod probe_cleanup;
pub mod probe_prompt;
pub use acpmux_session::proc_exit;
use acpmux_session::proc_start;
pub use acpmux_session::prompt_cache_env;
pub use acpmux_session::prompt_class;
pub use acpmux_session::prompt_context;
pub mod prompt_provenance;
pub mod prompt_uploads;
pub use acpmux_placement::protected_folders;
pub use acpmux_session::prompts;
pub mod protocol;
pub mod provenance_keys;
mod provider_cloud_auth;
pub mod provider_settings;
pub mod qos;
pub mod question_answer;
#[cfg(target_os = "linux")]
use acpmux_placement::quiet_dirs;
pub(crate) use acpmux_session::questions;
pub mod race_records;
pub mod range_fetch;
pub(crate) use acpmux_placement::rearm;
pub(crate) use acpmux_placement::rebalance;
pub mod recovery;
pub mod registry;
pub(crate) use acpmux_sandbox::remote_chain_profile;
pub(crate) mod replay_rules;
pub use acpmux_session::reply_to;
pub mod request_cancel;
pub use acpmux_session::resume;
pub mod review_box;
pub mod route_account;
mod route_probe;
pub mod route_shadow;
pub mod routes;
pub mod rows;
pub use acpmux_rpc::rpc;
// `acpmux run-ask`: run an accepted forum `run` ask here or through the scheduler.
/// A long-lived child hands over to the build an update installed (RFD 0224).
#[cfg(unix)]
pub mod exe_handover;
pub mod run_ask;
pub use acpmux_placement::run_elsewhere;
pub mod sccache_env;
pub mod schema;
pub mod secret_mcp;
pub use acpmux_placement::self_command;
pub use cmux_redact::secret_scan;
pub mod send_fanout;
pub(crate) mod sender_env;
pub mod sender_harness;
pub mod sender_program;
pub mod sender_token;
pub mod sent_by;
pub mod server;
mod session_budget;
mod session_disk;
pub mod session_env;
mod session_handle;
pub mod session_icon;
pub use acpmux_session::session_identity;
pub mod session_liveness;
pub mod session_manifest;
pub use acpmux_session::session_name;
pub mod session_order;
mod session_scope;
pub mod session_search;
/// A workspace here for the person's other machines, over the hub carrier (`session_service.rs`).
#[cfg(feature = "hub-carrier")]
pub mod session_service;
pub mod session_status;
use acpmux_session::session_store;
mod session_total;
pub mod sha256;
/// The approval behind Share This Mac confirmed on the owner's other device (`share_approval.rs`).
pub mod share_approval;
/// The share host: a joined Mac's daemon serves screen shares with no app running (`share_host/`).
pub mod share_host;
pub(crate) mod single_flight;
mod stamp_pool;
/// The manifest a move asks its target about before it freezes anything (`transfer_preflight.rs`).
pub mod transfer_preflight;
/// A hub move's pages over the hub carrier (`transfer_service.rs`, `hub/transfer_pull.rs`).
#[cfg(feature = "hub-carrier")]
pub mod transfer_service;
pub mod unattended_credentials;
pub mod usage_limit;
pub(crate) mod worker_lock;
// The shadow admission verdict beside each placement and create (cmuxterm-hq#7342).
pub use acpmux_session::memory_inbox;
pub mod shadow_admission;
pub(crate) mod shell_readonly;
pub use acpmux_placement::shell_words;
pub mod sidecar_census;
#[cfg(feature = "sim")]
pub mod sim_agent;
pub(crate) mod slow_notice;
// The scanner is `test_support`'s, a unix module; the scan reads the same sources anywhere.
pub mod perf_watch;
pub mod scorecard;
pub mod scorecard_replay;
#[cfg(all(test, acpmux_tests_rest, unix))]
mod single_shot_list_tests;
#[cfg(all(test, acpmux_tests_rest))]
mod source_scan_smoke;
pub use acpmux_placement::sr2_cost_labels;
pub mod sr2_priority;
pub mod ssh_config_hosts;
pub(crate) mod ssh_forward;
pub(crate) mod ssh_forward_owners;
pub(crate) mod ssh_master_sockets;
pub use acpmux_session::start_refusals;
pub use acpmux_session::stash;
pub mod stats;
pub(crate) mod stderr;
pub(crate) use acpmux_session::stop_continue;
pub mod store;
#[cfg(all(test, acpmux_tests_rest))]
mod stress;
pub mod subagent_call;
pub mod subagent_notice;
pub use acpmux_session::subagents;
pub mod subrouter_priority;
// fleet-only-ok: re-exports the pre-existing acpmux::subrouter_session module moved verbatim into acpmux-placement
pub use acpmux_placement::subrouter_session;
pub mod subsession_mcp;
pub mod subsession_settings;
pub use acpmux_placement::subsession_worktree;
pub use acpmux_placement::suggestion_gate;
pub(crate) mod supervise;
pub mod supervisor;
pub use acpmux_placement::surge_triage;
pub mod tailnet;
pub mod tailnet_carrier;
#[cfg(unix)]
#[path = "daemon/term_sender.rs"]
pub(crate) mod term_sender;
#[cfg(test)]
mod test_exec;
#[cfg(all(test, acpmux_tests_rest))]
mod test_hooks_tree;
#[cfg(test)]
mod test_stack;
/// Another crate's tests' daemon (`test-support`; row 7c's `cmux-tui-core` gates). Never shipped.
#[cfg(all(unix, any(test, feature = "test-support")))]
pub mod test_support;
pub(crate) mod time_breakdown;
pub use acpmux_session::todo_tools;
pub(crate) mod tool_env;
pub use acpmux_session::tool_mentions;
pub mod tools_mcp;
pub mod touched_files;
pub use acpmux_placement::trust;
pub use acpmux_placement::trust_auto;
pub use acpmux_session::transcript;
/// Where the CLI opens a session in a terminal UI: one the process installed (acpmux-tui, in the
/// `cmux` binary), else a handoff to `cmux` (acpmux itself is headless).
pub mod tui_entry;
pub mod turn_attestation;
pub(crate) mod turn_errors;
pub use turn_errors::failure_cause;
pub(crate) mod uniichat_endpoint;
pub(crate) mod unread_records;
pub(crate) mod update_caller;
pub mod update_inventory;
pub use acpmux_session::update_turns;
pub use acpmux_session::usage_insights;
pub mod usage_stats;
pub use acpmux_placement::user_settings;
pub mod vault;
#[cfg(target_os = "macos")]
mod warm_shell;
pub mod web_modes;
pub mod web_tailnet;
pub use acpmux_rpc::wire_size;
pub mod wireguard;
pub(crate) mod wireguard_config;
pub(crate) mod worker_term;
pub use acpmux_session::workflow_journal;
pub use acpmux_session::workflow_reply;
pub use acpmux_session::workflow_runs;
pub(crate) mod workspace_roster;
pub mod worktree_sessions;
pub use acpmux_session::wrap_up_suggestion;
pub mod write_behind;
pub mod write_journal;
pub mod ws_auth;
pub mod xhost_audit;

pub mod model_catalog;
/// The per-host model-name hot patch (`$ACPMUX_HOME/model-aliases.json`), read by
/// `model_catalog::canonical_model`.
pub mod model_hot_patch;

pub(crate) use cmux_deadline::{timeout, timeout_at};
