//! The acpmux integration tests whose processes run `daemon_env::Process::stand_in()`, as one test binary.
//! Each file was its own binary: one link of the whole acpmux library per file, about 15-60 s
//! of CPU each after any acpmux edit, and hundreds of MB of disk each. Their sources stay where
//! they were; a file that needs its own process policy or is run by name stays its own binary.
//! A file that touches process-wide state (environment, cwd, exit, signals) stays its own binary.

// Files that were their own binaries each load the shared helpers they use (`support/app_ws.rs`,
// `durable_watch_lifecycle/*.rs`) as their own module, kept so each file still reads alone.
#![allow(clippy::duplicate_mod, clippy::needless_borrow)]

#[path = "../support/daemon_env.rs"]
mod daemon_env;
const HERMETIC: daemon_env::Process = daemon_env::Process::stand_in();

mod additional_directories;
mod admission;
mod agent_channels;
mod agent_launch_deny;
mod bg_resume_blocked;
mod byoh_cli;
mod caller_declared_cli;
mod cancel_list_reply;
mod cancel_owner;
mod cancel_peer_link;
mod cancel_request;
#[cfg(unix)]
mod cancel_trace;
mod carrier_team;
mod catalog_rpc;
mod chats_activity;
mod chats_open;
mod chief_builtin_presets;
mod claude_auth_env;
mod claude_native_messaging;
mod claude_reasoning;
mod claude_stream_budget;
mod claude_stream_timing;
mod cli_disk_writes;
mod cli_ergonomics;
mod cli_parse_errors;
mod cmux_tools_answer;
mod codex_bridge_budget;
mod codex_bridge_config;
mod codex_live_catalog;
mod conn_auth;
mod created_by;
mod cross_host_send_cli;
mod cwd_pin;
mod daemon_log_blocked;
mod daemon_open_file_limit;
mod daemon_page_memory;
mod daemon_unused_exit;
mod disallowed_tools;
mod dispatch_durable;
mod document_prompt;
mod durable_watch_lifecycle;
mod durable_watch_rpc;
mod elevation_leak;
mod ephemeral_run;
mod file_put;
mod folder_harness;
mod follower_once;
mod forum;
mod full_access_children;
mod fuzz_g_prompt_accept_race;
mod gateway_new_wake;
mod generated_titles;
mod harness_breadth_matrix;
mod harness_bun_binding;
mod harness_bytes;
mod harness_fixture;
mod harness_health;
mod harness_helpers;
mod harness_rediscovered_at_start;
mod harness_restart;
mod harness_update_prefix;
mod host_lifetime;
mod host_start_wave;
mod inbox_delivery_settles;
mod inherit_start;
mod lane_reports;
mod launch_roots;
mod launcher_modes;
mod live_models;
mod local_app_origin;
mod local_app_presets;
mod local_app_trust_gate;
mod machine_move_journey;
mod mcp_control_tools;
mod media_read;
mod mesh_control_send;
mod mesh_relay;
mod meta_save_kill_point;
mod meta_save_order;
mod new_relay_cli;
mod no_keychain;
mod one_command;
mod opencode_policy;
mod opencode_task_subagents;
mod owner_phone_deferred;
mod owner_phone_is_the_app;
mod pairing;
mod peer_briefs_origin;
mod peer_computer_use_relay;
mod peer_fork;
mod peer_integration;
mod peer_lease;
mod peer_message_replay;
mod peer_person_stop;
mod peer_prompt_exactly_once;
mod peer_send_filtered_attach;
mod peer_session_resume;
mod peer_warm_copy;
mod permission_json_cli;
mod person_auto_start;
mod person_policy_grant;
mod person_prompt_activity;
mod phone_lane;
mod prefetch;
mod probe_lifetime;
mod process_census_rpc;
mod prompt_images;
mod prompt_local_video_links;
mod prompt_uploads;
mod prompt_uploads_large;
mod question_replies;
mod remote_floor;
mod remote_group_cli;
mod remote_guard;
mod remote_guard_agent_home;
mod remote_guard_codex_bridge;
mod remote_guard_modes;
mod remote_guard_peer;
mod remote_guard_refused_families;
mod remote_guard_roots;
mod remote_local_claude;
mod remote_local_claude_peer;
mod remote_new_hints;
mod remote_peer_scratch_trust;
mod remote_sandbox_canary;
mod review_queue_peers;
mod send_across_restart;
mod send_async;
mod send_attach;
mod send_attach_cli;
mod send_from_agent_harness;
mod send_prompt_file;
mod send_queued_cli;
mod send_relay_cli;
mod send_relay_sender_cli;
mod send_sender_token_cli;
mod send_steer;
mod session_auth;
mod session_delete_disk;
mod session_env;
mod session_pool;
mod session_pool_warm_check;
mod session_pool_warm_home_auth;
mod session_queue_cli;
mod session_resume_cli;
mod ssh_fallback_cli;
mod start_defaults;
mod start_priority;
mod stop_condition;
mod stopped_chats;
mod stuck_liveness_cli;
mod subsession_asks_below;
mod suggestion_gate_per_person;
mod supervisor_faults;
mod time_watch_wake;
mod tools_mcp;
mod trust_set_home_rule;
mod typed_errors;
mod unattended_presets;
mod unseen_page_harness_notes;
mod upload_frames;
mod upload_resume;
mod wait_peer_retry;
mod watch_cli;
mod web_mode_current;
mod web_mode_drift;
mod web_modes_op;
mod web_token_rotation_connections;
mod workspace_roots;

/// `hub` as a server, on each machine: a Mac asks its person about another machine's Trust, and keeps
/// that question in the account's own ~/.acpmux (the Mac's rule: `read_grant/trust_ask_tests.rs`).
fn as_server(hub: std::sync::Arc<acpmux::hub::Hub>) -> std::sync::Arc<acpmux::hub::Hub> {
    hub.set_trust_mac(Some(false));
    hub
}
