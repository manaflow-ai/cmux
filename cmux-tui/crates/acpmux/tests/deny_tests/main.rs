//! The acpmux integration tests whose processes run `daemon_env::Process::deny()`, as one test binary.
//! Each file was its own binary: one link of the whole acpmux library per file, about 15-60 s
//! of CPU each after any acpmux edit, and hundreds of MB of disk each. Their sources stay where
//! they were; a file that needs its own process policy or is run by name stays its own binary.
//! A file that touches process-wide state (environment, cwd, exit, signals) stays its own binary.

#[path = "../support/daemon_env.rs"]
mod daemon_env;
const HERMETIC: daemon_env::Process =
    daemon_env::Process::deny().keep(&["DST_SEED", "DST_HISTORIES"]);

mod app_orphan_exit;
mod binary_build_stamp;
mod build_harness_isolation;
mod chats;
mod chats_deltas;
mod chats_search;
mod chats_settings;
mod chats_window;
mod chats_window_owned;
mod claude_auth_settings;
mod cli_agent;
mod cli_help_reload;
mod client_sender_token;
mod connection_work_limit;
mod daemon_chat_open;
mod daemon_idle;
mod daemon_idle_chat_roots;
mod daemon_idle_chats;
mod daemon_list_guard;
mod daemon_list_order_start;
mod daemon_listener_handover;
mod daemon_log_reads;
mod daemon_restart_close;
mod daemon_single_owner;
mod daemon_start_race;
mod daemon_superseded_exit;
mod daemon_take_over;
mod desktop_sessions;
mod dst_store_chaos;
mod hand_json_cli;
mod harness_enable;
mod harness_list_folder;
mod harness_startup;
mod harnesses_changed;
mod here_transport;
mod host_deadlines;
mod hung_holder;
mod inventory_watch;
mod ls_selection;
mod native_store_move;
mod new_across_restart;
mod new_auto_retry;
mod new_non_tty;
mod pairing_join_stdin;
mod panic_log;
mod parent_deadline;
mod peer_canonical_endpoint;
mod peer_harness_catalog;
mod peer_last_read;
mod peer_origin;
mod peer_queue_approval;
mod peer_restart;
mod peer_state_events;
mod peer_state_origin;
mod peer_token_race;
mod peer_transport;
mod place_mode_migration;
mod process_budget;
mod runtime_wedge;
mod scratch_guard;
mod send_no_wait_old_daemon;
mod slow_notice;
mod socket_owner;
mod socket_ready;
mod ssh_peer_injection;
mod stats;
mod stuck_liveness_peer;
mod stuck_liveness_restore;
mod tailnet_embedded_logout;
mod term_backstop;
mod transfer_limits;
mod trigger_chat_cli;
mod uniichat_agent;
mod vm_host;
mod web_listener_auth;
mod web_listener_network;
mod web_token_exposure;
mod web_token_rotation;
mod windows_daemon;
mod wireguard_ssh_credentials;
