//! Stand-in acpmux integration tests for peers, mesh relay, remote guards, SSH fallback, and
//! cross-host flows (`daemon_env::Process::stand_in()`).
//!
//! Split alongside `stand_in_harnesses`, `stand_in_sessions`, and `stand_in_tests` so rustc can
//! compile and link the stand-in suite in parallel across four balanced binaries instead of one
//! single-crate bottleneck.

#[path = "../support/daemon_env.rs"]
mod daemon_env;
#[allow(dead_code)]
const HERMETIC: daemon_env::Process = daemon_env::Process::stand_in();

mod byoh_cli;
mod cancel_peer_link;
mod carrier_team;
mod cross_host_send_cli;
mod machine_move_journey;
mod mesh_control_send;
mod mesh_relay;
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
mod ssh_fallback_cli;
mod wait_peer_retry;
