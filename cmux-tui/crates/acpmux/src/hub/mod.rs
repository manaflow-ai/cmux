//! The hub owns every session, its agent, event log and client fan-out. Groups: `peers`,
//! `lifecycle`, `permissions`, `turns`, `transfer`, `views`, `handoff`, `adoption`, `models_view`.
//!
//! `mod` lines stay sorted, each with its comment above, so branches rarely conflict
//! (`scripts/merge-insertions.py` re-sorts old branches).

mod account_usage;
mod activity;
pub(crate) mod additional_dirs;
pub(crate) mod admission;
// A create with no room here starts on the peer placement picks.
pub(crate) mod admission_redirect;
#[cfg(test)]
mod admission_restore_tests;
// A create over the cap with nowhere to go asks the fleet for a machine.
pub(crate) mod admission_scale_up;
mod adopt_retry;
mod adopted_fences;
mod adoption;
pub(crate) mod agent_hold;
#[cfg(test)]
mod agent_messaging_tests;
mod agent_pairs;
pub(crate) mod agent_timer;
pub(crate) mod agent_vm;
mod app_exit;
pub(crate) mod approval_review;
#[cfg(test)]
mod approval_review_tests;
pub mod approvers;
mod aside;
pub(crate) mod ask_choices;
mod asks_below;
mod atomic_json;
mod audit_entries;
pub(crate) mod audit_log;
// Shell past 5 min: background (Claude Code).
mod auto_background;
// Idle chats leave while over budget.
pub(crate) mod auto_evacuate;
// Gives a moved chat, stopping its turn.
mod auto_give;
// Auto mode's demands (`auto_session/`).
mod auto_hold;
pub(crate) mod auto_resume;
// Chats settle alone: a merged or closed PR, idle days
pub(crate) mod auto_settle;
mod away_recap;
mod background_cause;
pub mod background_turn;
#[cfg(test)]
mod background_turn_end_tests;
mod bg_folder;
#[cfg(all(test, unix))]
mod bg_folder_bench;
mod bg_handoff;
mod bg_notify;
mod bg_registry;
mod bg_tasks;
pub(crate) mod book_tee;
mod bookmarks;
mod bounded;
mod bridge;
mod btw;
mod caller_registry;
pub(crate) mod cancel;
mod capacity_retry;
/// A chat waiting for capacity: the one calm state every client draws.
pub(crate) mod capacity_wait;
// Late steers carry into the next turn.
mod carried_turn;
mod catalog_reload;
pub mod chat_activity;
mod chat_index;
// A reply's checkable claims against the turn's runs (`claim_checks`).
mod claim_check;
pub(crate) mod clone_boot;
mod closed_rows;
#[cfg(unix)]
mod closed_tmp;
pub(crate) mod cloud_offload;
pub mod cmux_tools_answer;
mod cold_archive;
mod cold_segments;
mod live_rows;
// A wake onto a cold, large chat: one batch on an interval, compacted first.
pub(crate) mod cold_wake;
mod complete;
pub mod composers;
mod control_asks;
pub(crate) mod create_key;
pub mod created_by;
mod credentials;
mod cursor_ext;
pub(crate) mod dead_letters;
pub(crate) mod desktop_bridge;
mod digest;
pub(crate) mod dispatch;
pub(crate) mod draft_attachments;
mod drafts;
// RFD 0002 steps 1 and 2: nothing consumes the rung until step 3's row field.
mod acp_version;
#[cfg_attr(not(test), allow(dead_code))]
mod earned_access;
#[cfg_attr(not(test), allow(dead_code))]
mod earned_events;
mod elevation;
mod ephemeral;
pub(crate) mod evict;
mod exit_reason;
mod fallback_start;
pub(crate) mod file_uploads;
#[cfg(test)]
mod first_work_tests;
mod fork;
mod fork_at;
pub(crate) mod fork_before;
pub(crate) mod fork_cancel;
mod fork_model;
mod fork_own_process;
mod fork_replay;
mod fork_request;
#[cfg(test)]
mod fork_retarget_tests;
mod fork_start;
pub mod fork_subagent;
mod fork_transcript_auth;
mod former_names;
pub mod forum;
#[cfg(test)]
mod forum_held_turn_tests;
pub mod forum_hosted;
mod forward_wait;
/// RFD 0158 §5: fresh diff review.
mod fresh_review;
pub(crate) mod full_access_bound;
pub(crate) mod full_access_children;
mod gemini_plan;
mod git_watch;
// RFD 0158 §1: the cache-read alarm (`cache_alarm.rs`).
mod cache_alarm;
// The dynamic CPU class's controller (`cpu_class/pressure.rs`).
pub(crate) mod cpu_pressure;
pub(crate) mod github_owner;
mod goal_tools;
mod goal_watch;
mod handoff;
mod harness_end_wake;
mod harness_key;
pub(crate) mod harness_magic;
mod harness_sandbox;
mod harness_view;
mod harness_watch;
mod health_view;
// Bench: held-output append cost, `--ignored`.
#[cfg(test)]
mod held_append_bench;
mod held_asks;
mod held_lock;
pub mod here;
pub(crate) mod history_delete;
pub(crate) mod history_search;
mod history_timing;
mod host_level;
#[cfg(test)]
mod host_notice_tests;
mod hosts;
pub(crate) mod transcript_offload;
// Row 3b PR 1: test-driven source; PR 2 (v1 append tee, v2 chat registry) calls it.
pub(crate) mod hub_health;
mod hunk_summary;
mod hybrid_hold;
pub(super) mod idle;
mod idle_census;
pub(super) mod residency;
mod wait_handoff;
pub use residency::IdlePolicyKind;
pub(crate) mod chat_export;
mod idle_digest;
mod idle_governor;
pub(crate) mod image_size;
pub(crate) mod inactive_archive;
pub(crate) mod inbox;
pub(crate) mod inbox_subscription;
pub mod journal_restore;
#[cfg(test)]
mod journal_restore_tests;
pub(crate) mod key_route;
mod key_store;
pub(crate) mod session_lifecycle;
// A dead lane on a peer tells its starter here (`lane_death_watch.rs`).
mod lane_death_watch;
// A closed session's exit record goes to its parent (`exit_notify.rs`).
mod exit_notify;
// The per-lane fan-out cap (`lane_fanout.rs`).
pub(crate) mod lane_fanout;
mod lane_report_reads;
mod lane_report_subagents;
mod lane_report_text;
mod lane_reports;
mod launch_backoff;
mod launch_roots;
mod launchers;
pub mod ledger;
#[cfg(test)]
mod ledger_hub_tests;
mod lifecycle;
pub mod lineage;
pub(crate) mod list_guard;
mod list_order;
pub(crate) mod list_tee;
mod live_ages;
#[cfg(test)]
mod live_ages_tests;
mod live_models;
mod live_name;
mod locate;
pub(crate) mod lock_bridge;
mod log_deferral;
mod log_load;
#[cfg(test)]
mod long_chat_tests;
mod loop_detector;
mod loop_goal;
#[cfg(test)]
mod loop_goal_tests;
pub mod mac_approvers;
mod machine_info;
mod match_cap;
mod mcp_connect;
pub(crate) mod mcp_probe;
pub mod media_handles;
pub mod media_read;
mod memory_inbox;
mod mesh_book;
mod mesh_rows;
mod message_events;
mod meta_save;
mod model_alias;
pub(crate) mod model_availability;
mod model_hint;
mod model_lists;
mod model_options;
mod model_probe;
mod models_view;
pub(crate) mod move_authority;
mod moved_forward;
mod moved_prompt_fence;
pub(crate) mod native_history;
mod native_history_chain;
pub(crate) mod native_messaging;
mod new_request;
pub mod no_session;
mod offer_results;
mod offers;
pub(crate) mod op_once;
pub(crate) mod open_delivery;
mod outage;
pub(crate) mod outbox;
#[cfg(test)]
mod outbox_open_tests;
#[cfg(test)]
pub(crate) mod outbox_oracle;
pub(crate) mod outbox_stats;
mod own_host;
#[cfg(test)]
mod owned_scope_bench_tests;
pub(crate) mod owner_return;
mod page_first;
pub(crate) mod page_replies;
mod paging;
pub(crate) mod pause;
/// Paused (acpmux continues it) or stranded (nothing will): a row's reading.
pub(crate) mod pause_state;
mod paused_fs;
mod peer_cache;
pub(crate) mod peer_cache_disk;
#[cfg(test)]
mod peer_cache_disk_tests;
mod peer_closed_bound;
#[cfg(all(test, target_os = "linux"))]
mod peer_flap_soak;
mod peer_grace;
#[cfg(test)]
mod peer_grace_tests;
mod peer_idle;
mod peer_lease;
#[cfg(test)]
mod peer_list_slot_tests;
#[cfg(test)]
mod peer_notice_cost_tests;
#[cfg(test)]
mod peer_refresh_cost_tests;
mod peer_row;
pub(crate) mod peer_snapshot;
mod peer_table;
mod peers;
mod permission_groups;
pub(crate) mod permission_modes;
mod permissions;
pub mod person;
pub(crate) mod reply_slot;
/// Four session states, never unknown (`hub/session_state.rs`).
pub(crate) mod session_state;
#[cfg(any(test, feature = "test-support"))]
mod test_sessions;
mod wait_edges;
// Held chat: prompts batch up.
mod person_hold;
mod person_prompt_at;
mod personal_stats;
#[cfg(test)]
mod phone_floor_tests;
mod place_migrate;
pub mod plan_build;
mod policy_gate;
mod policy_mode;
mod policy_source;
mod pool;
pub(crate) mod pool_pressure;
// Files a prompt names, read into it as the turn starts (harness magic).
mod move_interrupts;
pub(crate) mod plan_first;
pub(crate) mod prefetch;
pub mod presence;
/// `presence.live` (RFD 0141; off).
pub(crate) mod presence_setting;
mod processes;
mod profile_respawn;
#[cfg(test)]
mod prompt_accept_tests;
// The account's rate limit holds every turn of a chat until its reset.
pub(crate) mod prompt_admission;
mod prompt_attribution;
mod prompt_coach;
pub(crate) mod prompt_images;
mod prompt_ledger;
mod prompt_line;
#[cfg(test)]
mod prompt_line_tests;
mod prompt_sender;
mod protected_hold;
pub(crate) mod pull_requests;
pub(crate) mod purge_tombstones;
mod question_replies;
mod queue;
mod queue_admission;
mod queue_edit;
pub(crate) mod queue_origin;
mod queued_turn;
pub mod races;
pub(crate) mod rate_hold;
mod recent_creates;
mod rediscover;
#[cfg(test)]
mod refused_append_tests;
pub(crate) mod register;
pub(crate) mod release_to_watch;
mod remote_cwd;
mod remote_floor;
mod remote_rows;
pub(crate) mod remote_sandbox;
mod remote_start_bound;
mod remote_table;
#[cfg(test)]
mod remote_table_bench;
pub(crate) mod reply_fit;
#[cfg(test)]
mod reply_segment_tests;
mod repo_sync;
pub(crate) mod require_asking;
mod resolve;
mod restore_point;
mod restore_writer;
pub(crate) mod restricted;
mod resume;
mod retention;
mod review_brief;
pub(crate) mod review_queue;
#[cfg(test)]
mod review_queue_tests;
mod route_switch;
pub(crate) mod row_log;
mod rows_source;
pub mod rules;
mod secrets;
mod seen;
#[cfg(test)]
mod sender_claim_tests;
mod session;
pub(crate) mod session_auth;
pub(crate) mod session_budget_watch;
pub(crate) mod session_hold;
pub(crate) mod session_pages;
mod session_usage;
mod settings_watch;
pub(crate) mod settled_view;
mod shared;
mod turns_file;
pub use shared::Shared;
#[cfg(test)]
mod shared_row_tests;
mod shutdown;
#[cfg(test)]
mod shutdown_scan_tests;
#[cfg(test)]
mod shutdown_tests;
mod silent_listing;
mod silent_turn;
#[cfg(feature = "sim")]
mod sim_startup;
pub(crate) mod soft_delete;
mod spawn;
mod spoken_handles;
mod stale_host_respawn;
mod stalled_turn;
mod start_defaults;
mod start_gate;
pub(crate) mod start_mode;
mod start_mode_state;
mod start_retry;
mod start_watch;
mod startup;
#[cfg(test)]
mod startup_wait_tests;
mod steer_end;
#[cfg(test)]
mod steer_on_start_tests;
pub(crate) mod stop_condition;
pub(crate) mod stop_if_idle;
#[cfg(test)]
mod stop_settles_tests;
mod store_load;
mod store_pressure;
mod stream;
mod subagent_expiry;
pub(crate) mod subagent_list;
pub(crate) mod subagent_resume;
pub(crate) mod subagent_retry;
pub(crate) mod subagent_transcript;
mod subsession_answer;
mod subsession_guard;
mod subsession_results;
mod subsession_resume;
mod subsession_runs;
mod subsession_send;
pub mod subsessions;
mod successors;
mod surge_triage;
mod urgent_steer;
// A task's spend burn-rate warnings during its turn.
mod spend_burn;
// Mask old tool output instead of summarizing it.
pub(crate) mod surgery;
mod surgery_codex;
pub mod synced;
mod tags;
mod tailnet_controller;
mod taint;
mod tap;
mod task_names;
pub(crate) mod tasks;
mod team_directory;
pub use team_directory::{TeamView, view_of_book};
mod best_of_n;
pub(crate) mod cache_rebuild;
mod team_information;
mod team_sent;
mod team_settings;
mod terminal_input;
#[cfg(test)]
mod time_breakdown_restore_tests;
mod title_log;
#[cfg(test)]
mod title_log_tests;
mod titles;
mod tool_installs;
mod tool_output_cut;
mod tool_paths;
mod tool_read_images;
mod tool_shell;
mod tool_start;
mod tools;
mod touched;
mod transcript;
#[cfg(test)]
mod transcript_seq_tests;
mod transfer;
mod transfer_agent_files;
mod transfer_authority;
mod transfer_guard;
mod transfer_hub_precopy;
mod transfer_in;
mod transfer_out;
pub mod transfer_park;
pub mod transfer_pull;
mod transfer_secrets;
mod transfer_watch;
#[cfg(test)]
mod translator_queue_tests;
#[cfg(all(test, unix))]
mod trigger_quiet_tests;
mod trust_wait;
mod turn_artifacts;
mod turn_attestation;
pub(crate) mod turn_cap;
mod turn_checkpoint;
pub(crate) mod turn_cost;
pub(crate) mod turn_frames;
pub(crate) mod turn_frames_native;
mod turn_git;
mod turn_retry;
mod turn_rules;
// RFD 0158 §2: tokenless steer rules.
mod sidecars_turn;
pub(crate) mod turn_shots;
mod turn_usage;
mod turns;
#[cfg(test)]
mod turns_copy_stop_tests;
mod unattended_ask;
pub(crate) mod unattended_presets;
mod unread_steer;
// Bench: update cost at 3,000 sessions.
#[cfg(test)]
#[path = "update_cost_bench.rs"]
mod update_cost_bench;
mod update_repeats;
mod usage_answer;
// Opt-in team usage sharing: one record per turn (`cmux-usage-share`).
mod sidecars;
mod speculative;
mod usage_share;
mod usage_view;
pub(crate) mod usage_warnings;
#[cfg(test)]
mod usage_warnings_tests;
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) mod v1_source;
mod verify;
pub(crate) mod views;
pub mod vm_boundary;
pub mod vm_host;
#[cfg(test)]
mod wait_reason_tests;
pub(crate) mod wake_place;
mod warm;
mod watch;
pub(crate) mod watch_events;
pub(crate) mod watches;
mod web_control;
mod web_token;
mod wip_ref;
mod work_below;
#[cfg(test)]
mod worker_lock_tests;
mod workflow_activity;
pub(crate) mod workflow_ci;
pub(crate) mod workflow_index;
mod workflow_runs;
pub(crate) mod worktree_care;
mod wrap_up_offer;
mod xai;

pub use crate::build_info::{build, install_build, version_line};
pub(crate) use crate::turn_errors;
pub use agent_pairs::PairGuard;
pub use auto_background::AUTO_BACKGROUND_ENV;
pub(crate) use auto_give::TurnStop;
pub(crate) use auto_hold::{AUTO_AWAY, AUTO_CLIENT};
pub use bg_tasks::{BgScope, bg_owner_words};
pub use cloud_offload::HistoryOffloadRequest;
pub(crate) use cold_archive::COLD_CHANGED;
pub use file_uploads::FEATURE as FILE_PUT_FEATURE;
/// The windowed upload sender (`file_uploads/window.rs`), for the upload bench.
pub use file_uploads::window as file_put_window;
pub use fork::Retarget;
pub(crate) use fork::offers_fork;
pub use handoff::{HANDOFF_OPERATIONS, MAX_CAPSULE_BYTES};
pub use history_delete::HistoryDeleteRequest;
pub(crate) use idle::SessionAtWork;
pub(crate) use idle_census::LaunchServers;
pub use idle_census::{Sidecar, StoredLaunch};
pub(crate) use lane_reports::TAG as REPORTS_TO_TAG;
pub use list_guard::{RequestHold, RequestStage};
pub(crate) use log_load::AdoptionReady;
#[cfg(debug_assertions)]
pub(crate) use log_load::test_hold;
#[cfg(test)]
pub(crate) use log_load::{NOTE_BEFORE_CATCH_UP_LOCK, NOTE_BEFORE_REPLAY_SCAN, NOTE_IN_CATCH_UP};
pub use media_read::FEATURE as MEDIA_READ_FEATURE;
pub use model_options::{
    current_effort, current_model, current_option, resolve_config_id, spawn_effort, web_url,
    web_url_for_session,
};
pub use native_history::FEATURE as NATIVE_HISTORY_FEATURE;
pub use peer_row::PeerRow;
pub use person_hold::PromptTriager;
pub(crate) use policy_mode::SetRequest;
pub(crate) use pool::{SESSION_NEW_BUDGET, breaker_status_line};
pub use prompt_coach::CoachRewriter;
pub use retention::RetentionRequest;
pub(crate) use route_switch::is_chief;
pub use session_lifecycle::LifecycleRequest;
pub use subagent_transcript::FEATURE as SUBAGENT_TRANSCRIPT_FEATURE;
pub use tool_start::{ToolStart, tool_start};
pub use transcript_offload::TranscriptOffloadRequest;
/// Is `block` acpmux's author lead mark?
pub fn prompt_attribution_lead(block: &Value) -> bool {
    prompt_attribution::is_lead(block)
}
/// Adds acpmux's author marks to `params`, for reader tests.
#[cfg(test)]
pub(crate) fn prompt_attribution_mark(
    params: &mut Value,
    sender: Option<&str>,
    provenance: Option<&Value>,
) {
    prompt_attribution::mark(params, sender, provenance);
}
/// Auto-resume's read of a failed turn: why it continues (`capacity`, `transport`), its
/// `retry after`.
pub use auto_resume::reset_hint::retry_after_ms;
pub use digest::{MAX_FROM_AGENT_CHARS, declared_sender, on_peer_host};
pub use key_store::{CliKeyStore, KeepAsk, KeyStore};
pub use pool::{
    PrewarmRequest, PrewarmShape, RssProbe, parse_home_shapes, person_spare_shapes, tree_rss_bytes,
};
pub(crate) use queue::approved_prompts_error;
pub use queue::{Approver, QueuedPrompt, Withdrawn, supersede::key as supersede_key};
pub use route_switch::HarnessRestarts;
pub(crate) use route_switch::route_error;
pub(crate) use seen::{Look, reader_of};
pub use session::{Session, live_tags};
pub(crate) use transfer_out::TOOL_IN_FLIGHT;
pub(crate) use turn_errors::is_limit_error;
pub use turn_errors::transient_cause;

/// Answers for [`Hub::withdraws`].
type WithdrawsInFlight =
    HashMap<(String, String), tokio::sync::watch::Receiver<Option<Result<Value, RpcError>>>>;
pub(crate) use crate::shell_readonly;
pub(crate) use crate::time_breakdown;
pub use new_request::{
    NewRequest, SUFFIX_TAKEN_NAME, declared_model_json, profile_takes_model_at_spawn,
    suffixed_name, terminal_harness_refusal,
};
pub use paging::{
    DEFAULT_PAGE_BYTES, EventFilter, EventPage, MAX_PAGE_BYTES, fit_reply, page_bytes,
};
pub use peer_lease::PeerLease;
pub(super) use session::{newest_first, prompt_text, short_text};
pub use shutdown::SHUTTING_DOWN;
pub(crate) use shutdown::{
    AGENT_END_BUDGET, CREATED as REFUSED_CREATED, shutting_down_before_create,
};
pub use spawn::expand_env_value;
/// Debug: fail `peer`'s next `n` copy-ahead reads (`peer_snapshot/restore.rs`).
#[cfg(debug_assertions)]
#[doc(hidden)]
pub fn peer_snapshot_reads_fail(peer: &str, n: u32) {
    peer_snapshot::reads_fail(peer, n);
}

/// Debug: cap each copy at `n` records (0: built bound) (`peer_snapshot.rs` `bound`).
#[cfg(debug_assertions)]
#[doc(hidden)]
pub fn peer_snapshot_bound(n: usize) {
    peer_snapshot::BOUND_EVENTS.store(n, std::sync::atomic::Ordering::SeqCst);
}
pub(crate) use crate::questions;
pub use moved_forward::{MAX_MOVES_FOLLOWED, MOVED_HOPS_FIELD};
pub(crate) use peers::{
    PEER_LAGGED, PEER_PERMISSION_PENDING, PEER_ROWS_CHANGED, PEER_SETTLE_BUDGET, is_permission_ask,
};
pub use permission_groups::PERMISSION_GROUP_OPERATIONS;
pub(crate) use permissions::drop_display_lines;
pub(crate) use start_gate::host_label;
pub use subsession_send::Delivery;
pub use vm_boundary::vm_boundary_peer_approves;

pub(crate) use match_cap::cap_match;
pub use match_cap::{MAX_MATCH_BYTES, validate_match};

impl Hub {
    /// Starts the watch reconcile loop and `REMOTE_WORKERS`; daemon once, tests on demand.
    pub fn start_watches(self: &Arc<Self>) {
        watches::Watches::start(self);
    }
}
pub use web_control::Control;
pub(crate) use web_control::ModeWrite;
pub use web_token::WebToken;

use crate::agent::{ChildAgent, Direction, Inbound};
use crate::config::{Config, HarnessProfile, PermissionPolicy};
use crate::mailbox::Mailbox;
use crate::no_panic::LockExt as _;
use crate::rpc::{Id, Message, RpcError, method};
use crate::session_identity::{LOCAL_HOST_ID, SessionReceipt};
use crate::store::{
    EventRecord, META_SCHEMA, SessionMeta, SessionStatus, Store, WaitReason, now_ms,
};
use anyhow::Result;
use cmux_json::JsonSet as _;
use serde_json::{Value, json};

/// Non-Waiting statuses; Waiting needs [`Hub::set_waiting`] and a [`WaitReason`]
/// (cloud-chat-waiting-always-explained).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum NotWaiting {
    Idle,
    Ready,
    Running,
    Disconnected,
    Closed,
}

impl From<NotWaiting> for SessionStatus {
    fn from(s: NotWaiting) -> Self {
        match s {
            NotWaiting::Idle => Self::Idle,
            NotWaiting::Ready => Self::Ready,
            NotWaiting::Running => Self::Running,
            NotWaiting::Disconnected => Self::Disconnected,
            NotWaiting::Closed => Self::Closed,
        }
    }
}

impl NotWaiting {
    /// `status` as one [`Hub::set_status`] writes; None for Waiting.
    pub(crate) fn of(status: SessionStatus) -> Option<Self> {
        Some(match status {
            SessionStatus::Idle => Self::Idle,
            SessionStatus::Ready => Self::Ready,
            SessionStatus::Running => Self::Running,
            SessionStatus::Disconnected => Self::Disconnected,
            SessionStatus::Closed => Self::Closed,
            SessionStatus::Waiting => return None,
        })
    }
}

impl WaitReason {
    /// A question if `request` carries one, else a permission.
    pub(crate) fn of_request(request: &Value) -> Self {
        if is_question(request) { Self::Question } else { Self::Permission }
    }
}

/// Agent question (`questions.rs`): told as asking, not as needing permission.
pub(crate) fn is_question(request: &Value) -> bool {
    questions::needs_person(request)
}

pub(crate) use questions::question_prompt;

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex as StdMutex};
use tokio::sync::{Mutex, Notify, RwLock, broadcast, mpsc, oneshot};

pub use crate::build_info::VERSION;

/// Unused time (no turn, queue, question or activity) before a harness hibernates (`idle.rs`).
pub const IDLE_CHILD: std::time::Duration = std::time::Duration::from_secs(2 * 60);

/// Ring events readers missed ([`Hub::lagged_reader`]) since start.
pub(crate) static READER_LAGS: AtomicU64 = AtomicU64::new(0);

/// One record for one session, shared by all receivers. `remote`: peer name and summary.
#[derive(Debug, Clone)]
pub struct HubEvent {
    pub session_id: String,
    pub record: Arc<EventRecord>,
    pub remote: Option<RemoteRef>,
    /// Raw `session/update` line (non-peer origins), built once and shared (`server::deliver`;
    /// HOT PATH AUDIT F, A4): one encode per token, not per connection.
    pub update_line: Arc<Shared<String>>,
    /// `_acpmux/event` params (`server::event_value`) for own-chat streams, built once and shared
    /// (`server::deliver`); compact-chunk clients read it in place.
    pub event_params: Arc<Shared<serde_json::Value>>,
    /// The `_acpmux/session_changed` row, with and without tools, built once per record and
    /// shared (`server::deliver`); dropped once sent ([`SharedRow`]). Holds `gauges.fanout`.
    pub row: Arc<EventRow>,
    /// List position of its row change (`row_log.rs`); 0: none.
    pub list_seq: u64,
    /// Part of a peer burst (`Events::send_remote_batch`): `peerRowBatches` watchers get one
    /// `_acpmux/peer_rows_changed` after it.
    pub peer_batch: bool,
}

/// Shared cells: row bare, tooled, tooled without time breakdown (`omitTimeBreakdown`);
/// peer rows ([`EventRow::peer_cell`]); fan-out clock (`gauges::FanoutClock`).
#[derive(Debug, Default)]
pub struct EventRow {
    pub cells: [SharedRow; 3],
    /// Peer row, parsed once: ± tools, ± time breakdown.
    pub peers: [SharedRow; 4],
    pub fanout: crate::gauges::FanoutClock,
}

impl EventRow {
    /// Peer cell; `lean` drops the time breakdown.
    pub fn peer_cell(&self, tools: bool, lean: bool) -> &SharedRow {
        let [full, full_lean, tooled, tooled_lean] = &self.peers;
        match (tools, lean) {
            (false, false) => full,
            (false, true) => full_lean,
            (true, false) => tooled,
            (true, true) => tooled_lean,
        }
    }

    /// The last receiver took the event: every row held for the others goes now.
    pub fn release(&self) {
        for cell in self.cells.iter().chain(&self.peers) {
            cell.release();
        }
    }
}

/// Global cap on held rows; a row can carry 512 time spans, so bound by count. Past it, rows
/// aren't held.
pub(crate) const MAX_HELD_ROWS: usize = 256;

static HELD_ROWS: AtomicUsize = AtomicUsize::new(0);

/// Rows held now, over every event (a gauge for the tests).
pub(crate) fn held_rows() -> usize {
    HELD_ROWS.load(Ordering::Acquire)
}

/// One record's row, held until the event's last receiver takes it (`EventRow::release`), so
/// one build serves all connections. Unbounded, rows lived across the 8,192-event ring:
/// huge-blue grew 1.1 GB/h to 17 GB (cmuxterm-hq#14649); a lane VM held 1.6M spans in 6.4 GB.
/// So hold only for 2+ owed connections, under [`MAX_HELD_ROWS`], dropped on last take or
/// event drop; a lagged receiver keeps it only until the ring lets go.
#[derive(Debug, Default)]
pub struct SharedRow(std::sync::Mutex<Slot>);

#[derive(Debug, Default)]
struct Slot {
    /// The row while a receiver still holds it, held or not.
    seen: std::sync::Weak<Value>,
    /// The row kept for the receivers to come (counted in [`HELD_ROWS`]).
    held: Option<Arc<Value>>,
}

impl Slot {
    fn release(&mut self) {
        if self.held.take().is_some() {
            HELD_ROWS.fetch_sub(1, Ordering::AcqRel);
        }
    }
}

impl Drop for SharedRow {
    fn drop(&mut self) {
        self.0.get_mut().unwrap_or_else(|e| e.into_inner()).release();
    }
}

impl SharedRow {
    /// The row in flight, else `build`'s for the next to share.
    pub(crate) fn get_or_build(&self, build: impl FnOnce() -> Option<Value>) -> Option<Arc<Value>> {
        self.get_or_build_for(0, build)
    }

    /// Holds the row for `owed` receivers (`FanoutClock::owed`) if 2+ and under the cap.
    pub(crate) fn get_or_build_for(
        &self,
        owed: usize,
        build: impl FnOnce() -> Option<Value>,
    ) -> Option<Arc<Value>> {
        let mut slot = self.0.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(row) = slot.seen.upgrade() {
            return Some(row);
        }
        let row = Arc::new(build()?);
        slot.seen = Arc::downgrade(&row);
        // Nothing held yet: claim a slot or none.
        if owed > 1 {
            if HELD_ROWS.fetch_add(1, Ordering::AcqRel) < MAX_HELD_ROWS {
                slot.held = Some(row.clone());
            } else {
                HELD_ROWS.fetch_sub(1, Ordering::AcqRel);
            }
        }
        Some(row)
    }

    /// Lets go of the row kept for later receivers.
    pub(crate) fn release(&self) {
        self.0.lock().unwrap_or_else(|e| e.into_inner()).release();
    }
}

/// Journal key: id, plus a sender copy's target and peer.
fn message_key(id: &str, target: Option<&str>, peer: Option<&str>) -> String {
    match (target, peer) {
        (None, _) => id.to_owned(),
        (Some(target), None) => format!("{target}\0{id}"),
        (Some(target), Some(peer)) => format!("{peer}\u{1}{target}\0{id}"),
    }
}

#[derive(Debug, Clone)]
pub struct RemoteRef {
    pub peer: String,
    /// Packed peer row (`peer_row.rs`) sharing the table's text: a peer outage fills the
    /// 8,192-event ring, and as `Value`s ~100 sessions grew 55 MB/min. Parsed on send.
    pub summary: PeerRow,
}

impl RemoteRef {
    /// `mux_id`'s `qualifiedSessionId` (`Hub::remote_summary`): the key clients match notices by.
    pub fn qualified_id(&self, mux_id: &str) -> String {
        SessionReceipt::new(self.peer.as_str(), mux_id, None, 0).qualified_id()
    }
}

/// A session that lives on a peer daemon.
#[derive(Debug, Clone)]
pub struct RemoteSession {
    pub peer: String,
    /// Its row, packed (`peer_row.rs`).
    pub summary: PeerRow,
    pub receipt: SessionReceipt,
}

#[derive(Debug)]
pub(super) struct PendingPermission {
    pub(super) request: Value,
    pub(super) reply: oneshot::Sender<Value>,
    /// Pending prompt's allow-proof nonce (`person.rs`, cx-0q7o).
    pub(super) decision_nonce: String,
    /// Fixed: `questions::ancestor_answerable`.
    pub(super) ancestor_may_answer: bool,
    /// Status before Waiting.
    pub(super) prev_status: SessionStatus,
    /// Agent's request id; `$/cancel_request` withdraws it.
    pub(super) agent_request: Option<Id>,
    /// The hosted child generation that owns `agent_request`.
    pub(super) agent_host_incarnation: Option<String>,
}

#[derive(Debug, Clone)]
pub struct TurnInfo {
    /// Admitted Cloud trigger provenance, never client supplied metadata.
    pub trigger: bool,
    pub started_at: u64,
    pub client: String,
    pub prompt_preview: String,
    /// `turn.prompt` line: an agent message as "name: first line" without envelope
    /// (`prompt_line.rs`), masked before cut. `prompt_preview` is the raw prompt.
    pub masked_preview: String,
    /// On `queued`, `user_message`, `turn_started`, `turn_result`.
    pub turn_id: String,
    /// The client's `_meta.acpmux.promptId`, or one acpmux generated.
    pub prompt_id: String,
    /// Sequence of this turn's `turn_started` record.
    pub turn_seq: u64,
    /// Who prompted; a Web turn always asks permission.
    pub control: Control,
    /// Latest tool title and plan step, masked (`activity.rs`).
    pub doing: activity::TurnActivity,
    /// An acpmux inbox notice or digest (`prompt_line::is_notice`): `turn.notice`.
    pub notice: bool,
    /// Person-started ([`inbox::persons_prompt`]): no agent notice or steer.
    pub persons: bool,
    /// `prompt_accepted` sent (queued or past `run_prompt` checks); then a duplicate hears
    /// this turn (`turns.rs` `pending_turn`).
    pub accepted: bool,
    /// The one device that sent this Web turn (`Hub::owner_phone_full_access`); None if Local,
    /// mixed or recovered. Narrowed with `control` (cmux#43251, P1-F1).
    pub device: Option<String>,
}

/// Options for `Hub::prompt_with`.
#[derive(Default)]
pub struct PromptOptions {
    /// Re-checked just before acceptance. Public only for `..Default::default()`; can only refuse.
    #[doc(hidden)]
    pub race_guard: Option<Arc<dyn Fn() -> Result<(), RpcError> + Send + Sync>>,
    /// Admission taken before upload resolve (`prompt_admission.rs`).
    #[doc(hidden)]
    pub admission: Option<Arc<prompt_admission::Admission>>,
    /// Cloud turn capability; memory only.
    pub cloud_turn: Option<crate::cloud_rewind::CloudTurnEnvelope>,
    /// Client-chosen id (`_meta.acpmux.promptId`); generated when absent.
    pub prompt_id: Option<String>,
    /// `_acpmux/send_queue` delivery id; direct prompts use the prompt id.
    pub message_id: Option<String>,
    /// Once on record with `{sessionId, promptId, turnId, queued, position?, steer?}`, or
    /// `duplicate: true`.
    pub on_accepted: Option<Box<dyn FnOnce(Value) + Send>>,
    /// A resend (`_meta.acpmux.resend`): also check the session log, which survives restarts.
    pub resend: bool,
    /// The rules the prompt runs under, checked again at dispatch.
    pub control: Control,
    /// Cloud mobile prompt: phone asking-mode, queued too.
    pub cloud_mobile: bool,
    /// Gated app/Web prompt: re-checked at queued dispatch.
    pub trust_gate: bool,
    /// `_meta.acpmux.steerOnly`: never queued; `steer.unavailable` when no running turn or the
    /// agent can't steer.
    pub steer_only: bool,
    /// `_meta.acpmux.interrupt`: a non-steering agent stops its turn to run this next.
    pub interrupt: bool,
    /// `_meta.acpmux.steerNow`: stops the current step, as `queue_edit.rs` `step_now`; the turn
    /// runs on (Lawrence: "interrupt by default"). Spares subagents and shells.
    pub steer_now: bool,
    /// `interrupt` stops only this turn; a newer one runs on (Leo: "that might have
    /// accidentally swallowed up a queued message"). `steer_only` fences the steer to it.
    pub interrupt_turn: Option<String>,
    /// Who sent the prompt, when not the person (`prompt_provenance.rs`).
    pub provenance: Option<Value>,
    /// Connection-proved person author; a `person_message` kind alone is spoofable locally.
    pub human_authenticated: bool,
    /// Owner terminal send (`owner_terminal`): the person's prompt, unproven, so it lifts no
    /// protected hold (#37497).
    pub unproven_owner: bool,
    /// Proved person prompt text for `prompt_coach.rs`, keyed by prompt id so its turn end
    /// settles it.
    pub coach: Option<String>,
    /// Sender identity across a peer link, where provenance is stripped.
    pub message_sender: Option<Value>,
    /// No-provenance agent sender: proved session or `fromAgent` (`digest.rs`).
    pub agent: Option<String>,
    /// `_meta.acpmux.class`, agent messages only; none means `result`.
    pub class: Option<crate::prompt_class::PromptClass>,
    /// Auto-resume: runs only while the chat ends on this turn, else refused unrecorded.
    pub after_turn: Option<String>,
    /// Fired generation (`Pending::generation`): void after any later Stop.
    pub fired: Option<u64>,
    /// `supersede.rs`: replaces this sender's queued prompts with this key.
    pub supersede: Option<String>,
    /// Composer display data: in the mux record, never sent to the agent.
    pub display_parts: Option<Value>,
    /// Sender (`sending_device`); grants nothing, rules re-read pairing at dispatch
    /// (`Hub::full_access_hold`; D13 `Hub::local_claude_refusal`).
    pub full_access_device: Option<String>,
    /// Subagent retry: `retry.busy` instead of waiting or queuing.
    pub no_queue: bool,
    /// Re-queued after admission (Send now, late steer): skips the room check (`queue_admission.rs`).
    pub admitted: bool,
    /// Queued prompt sent now: steers past `turn_cap.rs`'s cap.
    pub send_now: bool,
    /// Agent message thread: `pr:N` or `topic:T`; `None` derives.
    pub thread: Option<String>,
    /// Another agent's plain send (local, peer or mesh, `inbox::plain_send`): goes to the inbox;
    /// other prompts keep the queue.
    pub inbox: bool,
    /// `_meta.acpmux.wakeOrFail`: a held message an idle chat won't wake is refused at once
    /// (`inbox.rs` `not_woken`).
    pub wake_or_fail: bool,
    /// `true` once the waiting sender (`readsReply`) left: "waiting" shows only before; then
    /// the reply is sent back (`hub/question_replies.rs`).
    pub reply_reader: Option<tokio::sync::watch::Receiver<bool>>,
}

/// The outcome of one client prompt id, shared with a resend of it.
pub(super) type PromptOutcome = Arc<tokio::sync::watch::Sender<Option<Result<Value, RpcError>>>>;

/// Stream state for `message_superseded` and `turn_result`'s error text.
#[derive(Debug, Default)]
pub(super) struct StreamState {
    capacity_retries: capacity_retry::Retries,
    /// `messageId` of the assistant message streaming now.
    pub(super) open_message: Option<String>,
    /// Retry during `open_message`: (abandoned id, notice).
    pub(super) retry_from: Option<(String, String)>,
    /// A terminal error the harness reported in-band during this turn.
    pub(super) harness_error: Option<Value>,
    /// Trailing `agent_message_chunk`s, matched to a failed turn's error.
    pub(super) trailing_text: String,
    pub(super) trailing_seqs: Vec<u64>,
    pub(super) trailing_overflow: bool,
    /// Streaming segment's id (`stream.rs` `reply_segment`); a new message or steer ends it.
    pub(super) reply_segment: Option<String>,
    /// Reply segments started in this turn, which numbers the next one.
    pub(super) reply_segments: u32,
    /// Out-of-turn segments (`reply_segment_for`); never reset, ids stay unique.
    pub(super) loose_segments: u32,
    /// The counted turn; live `messageId`.
    pub(super) segment_turn: Option<String>,
    pub(super) segment_message: Option<String>,
    /// Thought/tool use and reply chars this turn, for `unstored_turn_worked`.
    pub(super) agent_worked: bool,
    pub(super) reply_chars: usize,
}

/// Inline `/btw` owner: family, parent env.
pub(super) type InlineBtwOwner = (String, std::collections::BTreeMap<String, String>);

pub struct Hub {
    pub(super) hub_ref: std::sync::OnceLock<std::sync::Weak<Hub>>,
    pub(crate) workflow_runs: crate::workflow_runs::Service,
    pub config: RwLock<Config>,
    /// `autoResumeDelaysMs: []` snapshot, so idle checks never read a half-updated config.
    pub(super) auto_resume_disabled: AtomicBool,
    pub(crate) wireguard: Option<Arc<crate::wireguard::Transport>>,
    /// Peers' shared `hub_carrier.rs` slot.
    #[cfg(feature = "hub-carrier")]
    pub hub_carrier: crate::hub_carrier::HubCarrierSlot,
    /// From `hub_carrier::start_kept`; a sign-out's leave drops it to unregister.
    #[cfg(feature = "hub-carrier")]
    pub(crate) hub_carrier_serve: std::sync::Mutex<Option<crate::hub_carrier::HubServe>>,
    /// Loopback WS addr for restart on re-enroll (`server/machine_enroll.rs`).
    #[cfg(feature = "hub-carrier")]
    pub(crate) hub_carrier_websocket: std::sync::OnceLock<std::net::SocketAddr>,
    /// Own machines' routes (`machine_routes.rs`).
    #[cfg(feature = "hub-carrier")]
    pub(crate) machine_routes: crate::machine_routes::Routes,
    /// Peer paths (`peer_last_good.rs`).
    pub(crate) peer_paths: Arc<crate::peer_last_good::LastGood>,
    /// Read per fork (`store/fork_view.rs`).
    pub(super) store: Box<dyn Store>,
    pub(super) mailbox: Mailbox,
    /// The forum log (`forum.rs`, `hub/forum.rs`).
    pub(super) forum: std::sync::OnceLock<crate::forum::Forum>,
    /// Lazily from env (`hub/forum_hosted.rs`).
    pub(super) forum_hosted: std::sync::OnceLock<forum_hosted::Slot>,
    pub(super) sessions: StdMutex<HashMap<String, Arc<Session>>>,
    /// The chats that left memory, each a compact row (`evict.rs`).
    pub(crate) evicted: evict::Tier,
    /// The deleted chats inside their grace, out of the map (`soft_delete.rs`).
    pub(crate) deleted: soft_delete::Deleted,
    spoken_handle_renames: StdMutex<()>,
    /// Live sessions only; closed ones stay in `sessions`, off list/peer hot paths.
    pub(super) live_session_ids: StdMutex<std::collections::HashSet<String>>,
    /// Closed rows' bytes (`closed_rows.rs`), replaced on commit; a list copies them unparsed.
    pub(super) closed_summary_cache: StdMutex<closed_rows::ClosedRows>,
    /// Reused while inputs match (`live_rows.rs`).
    pub(super) live_row_cache: StdMutex<live_rows::LiveRows>,
    /// Shared, built once (`chat_activity.rs`).
    pub(crate) chat_activity_cache: chat_activity::ActivityCache,
    /// v2 book tee (`book_tee.rs`); none: v1 unchanged.
    pub(super) book_tee: std::sync::OnceLock<Arc<book_tee::BookTee>>,
    /// The transcript rows of the chats a client reads rows of (`rows/serve.rs`).
    pub(crate) rows: crate::rows::RowsCache,
    /// Rebuilt closed rows (no fresh cache).
    #[cfg(test)]
    pub(super) closed_summary_builds: AtomicU64,
    /// Closed rows parsed back from their cached bytes (tests).
    #[cfg(test)]
    pub(super) closed_summary_parses: AtomicU64,
    /// Live rows rendered because their inputs moved or none were kept (tests).
    #[cfg(test)]
    pub(super) live_row_renders: AtomicU64,
    /// Session summaries built, live or closed, with tools or without (tests).
    #[cfg(test)]
    pub(crate) summaries_built: AtomicU64,
    /// Projection repairs in flight; no resends, bounded (`message_events.rs`).
    pub(super) message_repairs: StdMutex<std::collections::HashSet<(String, String)>>,
    #[cfg(test)]
    pub(super) message_projection_failures: StdMutex<std::collections::HashSet<String>>,
    /// Where adopt looks for harness sessions.
    pub(super) harness_homes: StdMutex<crate::adopt::HarnessHomes>,
    /// `/btw` sessions in creation, for cleanup (`btw.rs` `InlineOwned`): a failed
    /// `new_session` or `fork` removes its transcript too.
    pub(super) inline_btw: StdMutex<HashMap<String, InlineBtwOwner>>,
    /// Events: `list_guard.rs`, `row_log.rs`.
    pub(super) events: list_guard::Events,
    /// v2 peer list stream and counters (`link_v2.rs`).
    pub(crate) link_v2: Arc<crate::link_v2::Shared>,
    /// A test's hold on list requests (`list_guard.rs`).
    pub(crate) list_guard: list_guard::ListGuard,
    /// `_acpmux/archive` and `_acpmux/rename` run once per `opId` (`op_once.rs`).
    pub(crate) op_once: op_once::OpOnce,
    /// This daemon's rows in list order, kept as they change (`list_order.rs`).
    pub(super) list_order: list_order::ListOrder,
    /// Requests now served (`server/in_flight.rs`).
    pub(crate) requests_in_flight: Arc<std::sync::atomic::AtomicUsize>,
    /// Spend, context (`usage_view.rs`).
    pub(crate) usage_stats: usage_view::UsageCache,
    /// By position (`usage_answer.rs`).
    pub(crate) usage_answers: usage_answer::UsageAnswers,
    /// Costs by day, session (`hub/ledger`).
    pub(crate) ledger: ledger::Ledger,
    /// Running fanouts (`server/models_fanout.rs`); remote askers get ours: no ping-pong.
    pub models_fanouts: std::sync::atomic::AtomicUsize,
    /// Ask and PR sessions (`review_queue.rs`).
    pub(crate) review_index: review_queue::Index,
    /// The approvals audit trail (`audit_log.rs`).
    pub(crate) audit: audit_log::AuditLog,
    pub shutdown: Notify,
    /// Owns every hub task (`cmux_scope`), never a bare `tokio::spawn`: shutdown cancels and
    /// joins them by a deadline (`Hub::close_owned_tasks`, after agents), naming stragglers.
    /// Connection scopes are children; the spawn-owner ratchet counts bare spawns left.
    pub(crate) scope: cmux_scope::Scope,
    /// Shared by TCP and tailnet listeners.
    pub(crate) ws_shutdown: crate::server::WsShutdown,
    /// Only restart/update handoffs; else clients close and don't reconnect.
    pub(crate) restart_requested: std::sync::atomic::AtomicBool,
    /// Task failure: restart (`crate::supervise`).
    pub(crate) fatal: crate::supervise::Fatal,
    pub started_at: u64,
    /// Lock-free snapshot (`peer_table.rs`).
    pub(super) peers: peer_table::PeerTable,
    /// Lock-free snapshot (`remote_table.rs`); writers (notices, purges) take turns.
    pub(super) remote_sessions: remote_table::RemoteTable,
    pending_peer_routes: StdMutex<peer_idle::PendingRoutes>,
    /// The same person's machines and sessions the mesh hub lists (`mesh_book.rs`).
    pub(super) mesh_book: StdMutex<mesh_book::MeshBook>,
    /// RFD 0170 directory (`team_directory.rs`).
    pub(super) team_directory: team_directory::TeamDirectoryCell,
    /// RFD 0170 phase 4's customization and Slack bindings (`team_settings.rs`).
    pub(super) team_settings: team_settings::TeamSettingsCell,
    /// Hub-only machines' health (`hub_health.rs`).
    pub(crate) hub_health: Arc<StdMutex<hub_health::HubHealth>>,
    /// Oversize answers (`mesh_read_parts.rs`).
    pub(crate) mesh_read_parts: crate::server::mesh_relay::read::parts::ReadParts,
    /// Coalesced hub-routed session reads.
    pub(crate) mesh_read_flights: crate::single_flight::SingleFlight<
        crate::server::mesh_relay::read::ReadKey,
        Result<Value, crate::rpc::RpcError>,
    >,
    /// Card labels (`permissions/display.rs`).
    pub(super) child_tags: permissions::ChildTags,
    /// By name, with generation (`peer_lease.rs`); unsaved. Drop it and `peers` before
    /// `remote_sessions` or a writer gate.
    pub(super) peer_leases: StdMutex<HashMap<String, PeerLease>>,
    /// Held through writes so stale snapshots can't land after removal; saves diffs
    /// (`peer_cache_disk.rs`).
    pub(super) peer_cache_writers:
        StdMutex<HashMap<String, Arc<StdMutex<peer_cache_disk::OnDisk>>>>,
    /// Bounds cache writes; notices never wait.
    pub(super) cache_write_gate: Arc<StdMutex<()>>,
    #[cfg(test)]
    pub(super) cache_test_writes: AtomicU64,
    /// Peer rows `visit_remote_sessions` copied out (`peer_notice_cost_tests.rs`).
    #[cfg(test)]
    pub(super) remote_rows_copied: AtomicU64,
    /// Bytes the peer cache saves wrote, both files (`peer_cache_disk_tests.rs`).
    #[cfg(test)]
    pub(super) cache_test_bytes: AtomicU64,
    #[cfg(test)]
    pub(super) cache_test_write_delay_ms: AtomicU64,
    #[cfg(test)]
    pub(super) cache_test_write_started: AtomicBool,
    #[cfg(test)]
    pub(super) cache_test_delay_peer: StdMutex<Option<String>>,
    #[cfg(test)]
    pub(super) cache_test_flush_pause:
        StdMutex<Option<(std::sync::mpsc::Sender<()>, std::sync::mpsc::Receiver<()>)>>,
    #[cfg(test)]
    pub(super) peer_notice_projection_hook: StdMutex<Option<Arc<peers::PeerNoticeProjectionHook>>>,
    /// Bumped per `peer_add`: an older reload keeps its boundaries and GitHub lending.
    pub(super) peer_config_gen: std::sync::atomic::AtomicU64,
    /// `usageWarnings` copy (`catalog_reload.rs`): a locked config never means defaults
    /// (`usage_warnings.rs`).
    pub(super) usage_limits: StdMutex<crate::config::UsageLimits>,
    /// Inbox reads these during config writes.
    page_rule_sessions: StdMutex<HashSet<String>>,
    /// GitHub lenders (`github_owner.rs`).
    pub(super) github_owners: github_owner::Owners,
    /// Agent byte channels: listeners and open channels (`server/channels.rs`).
    pub(crate) channels: crate::server::channels::Channels,
    /// The cmux sign-in the app lends for App tokens (`github_app_token.rs`).
    pub(crate) github_app: Arc<crate::github_app_token::AppLease>,
    /// Set by `auto_session::spawn_holder`; Auto methods and foreign-held prompts use it.
    pub(crate) auto_holder: std::sync::OnceLock<crate::auto_session::HolderHandle>,
    /// Git turns (`auto_session/turns.rs`).
    pub(crate) auto_turns: crate::auto_session::turns::Turns,
    /// On-disk peer events (`peer_snapshot.rs`); paints offline chats.
    pub(super) peer_snapshots: peer_snapshot::PeerSnapshots,
    pub(super) peer_notices: mpsc::Sender<(String, u64, crate::peer::PeerNotice)>,
    /// `peerWake` argv (`Peer::wake`), swapped on reload.
    pub(super) peer_wake: crate::peer::WakeHook,
    pub(super) peer_notices_rx:
        Mutex<Option<mpsc::Receiver<(String, u64, crate::peer::PeerNotice)>>>,
    pub(super) peer_notices_stop: tokio::sync::watch::Sender<bool>,
    pub(super) peer_notices_finished: AtomicBool,
    pub(super) peer_notices_done: Arc<Notify>,
    /// Put-off save: arm the one deadline, else no timer (`peer_grace.rs`).
    pub(super) peer_cache_kick: Notify,
    /// `SAVE_EVERY_MS` in tests that wait for a put-off save (`peer_cache.rs`).
    #[cfg(test)]
    pub(super) cache_test_save_every_ms: AtomicU64,
    /// ACP and live CLI lists (`hub/live_models.rs`: efforts, fast) in one cache. A refresh,
    /// profile change or CLI update marks stale; stale serves until its probe answers.
    pub(super) model_lists: model_lists::ModelLists,
    /// Disk ACP lists (`live_models::AcpCache`): harness → (profile key, list). Seed stale
    /// `model_lists` for that key until probed (`model_probe.rs`).
    pub(super) acp_cached: StdMutex<HashMap<String, (String, Vec<(String, String)>)>>,
    /// Startup probe's `session/new` `modes`, `configOptions` per profile: the `_acpmux/harnesses`
    /// `reported` fallback (`start_mode.rs`).
    pub(super) probed_choices: StdMutex<HashMap<String, (Option<Value>, Option<Value>)>>,
    /// Model efforts per agent (`model_catalog::variant_efforts`), for `_acpmux/models`.
    pub(super) known_efforts: StdMutex<HashMap<String, HashMap<String, Vec<String>>>>,
    /// Codex ids absent from lists, reprobed once (`recheck_live_models`).
    pub(super) live_rechecks: StdMutex<HashMap<String, std::collections::HashSet<String>>>,
    /// Probe start times (`hub/live_ages.rs`).
    pub(super) live_ages: StdMutex<live_ages::LiveAges>,
    /// One `revalidate_live_models` at a time.
    pub(super) live_binary_check: std::sync::atomic::AtomicBool,
    /// Refusals (model_availability.rs).
    pub(super) refused_models: StdMutex<HashMap<(String, String), String>>,
    /// False during startup work (login env, launchers); only creates and spawns wait.
    pub(super) startup_ready: tokio::sync::watch::Sender<bool>,
    /// Kept-list probes wait until a first read or `KEPT_LIST_PROBE_DEFER` (`model_probe.rs`).
    pub(super) kept_list_probes: tokio::sync::watch::Sender<bool>,
    /// First local client in; deferred peer dials wait so first paint isn't starved.
    pub(super) local_ready: tokio::sync::watch::Sender<bool>,
    /// Login env, catalog, launchers, vault ready (`startup.rs` `prepare_spawns`); a chat
    /// waits on it and its own adoption, not others' (`daemon.rs`).
    pub(super) spawn_ready: tokio::sync::watch::Sender<bool>,
    /// Startup task done (`daemon.rs`); `_acpmux/status` `loading.startupDone`.
    pub(super) startup_work_done: tokio::sync::watch::Sender<bool>,
    store_load: store_load::StoreLoad,
    /// `Hub::new_deferred` until `load_logs` ends; one chat waits on its own log.
    pub(super) logs_ready: tokio::sync::watch::Sender<bool>,
    /// Chats with live hosts or pending permissions (`log_load.rs`).
    pub(super) load_plan: StdMutex<log_load::LoadPlan>,
    /// `resume_queues` done; late logs self-resume.
    pub(super) queues_resumed: AtomicBool,
    /// Cloned-from machine (`clone_boot.rs`).
    pub(super) clone_boot: std::sync::OnceLock<String>,
    /// A chat closed: wakes the log retention worker (`retention.rs`).
    pub(super) retention_wake: Arc<Notify>,
    /// Chat closed (`session_lifecycle.rs`).
    pub(super) lifecycle_wake: Arc<Notify>,
    /// Rehydrated chats awaiting preview drop, and wake (`cold_archive.rs`).
    pub(super) cold_rehydrated: Arc<StdMutex<std::collections::BTreeSet<String>>>,
    pub(super) cold_wake: Arc<Notify>,
    /// Recent rehydrations auto passes skip (`cold_archive.rs` `Recent`); bounded, FIFO.
    pub(super) cold_recent: Arc<StdMutex<cold_archive::Recent>>,
    /// Newly sealed chats and wake (`cold_segments.rs`).
    pub(super) cold_sealed: Arc<StdMutex<std::collections::BTreeSet<String>>>,
    pub(super) cold_sealed_wake: Arc<Notify>,
    /// Chats grown another 4 MiB, wake, and last-checked stamps (`pack_as_it_grows.rs`).
    pub(super) pack_grown: Arc<StdMutex<std::collections::BTreeSet<String>>>,
    pub(super) pack_grown_wake: Arc<Notify>,
    pub(super) pack_checked: StdMutex<HashMap<String, u64>>,
    /// Tests: cold segments' level override.
    #[cfg(test)]
    pub(super) cold_segments_level: StdMutex<Option<Option<i32>>>,
    /// Prompts to adopting chats wait (`log_load.rs` `wait_adopted`).
    pub(crate) adoption_ready: tokio::sync::watch::Sender<bool>,
    /// Wakes prompts waiting on `chat_adopted`.
    pub(crate) chat_adopted_wake: Notify,
    /// Startup has read the login environment: the catalog sees its PATH.
    pub(super) catalog_ready: tokio::sync::watch::Sender<bool>,
    /// `_acpmux/models` waits for disk lists.
    pub(super) model_caches_ready: tokio::sync::watch::Sender<bool>,
    pub(super) login_env_requested: AtomicBool,
    /// Session ids an `import` is writing right now.
    pub(super) importing: StdMutex<std::collections::HashSet<String>>,
    /// Forks being made under a caller's cancel token (`fork_cancel.rs`).
    pub(super) pending_forks: fork_cancel::PendingForks,
    /// A log retention pass runs (`hub/retention.rs`): one at a time per hub.
    pub(super) retention_running: Arc<AtomicBool>,
    pub(super) handoffs: handoff::Handoffs,
    /// New agents run under agent hosts (`enable_agent_hosts`).
    pub(super) agent_hosts: AtomicBool,
    /// Shutdown's agent plan; set by `endAgents`, taken once.
    pub(super) shutdown_plan: StdMutex<shutdown::ShutdownPlan>,
    /// Turns cancelled (`endAgents`) or handed on: no result written.
    pub(super) settled_by_shutdown: StdMutex<std::collections::HashSet<String>>,
    /// A `Session::ending` moved; shutdown rechecks (`settle_ends`).
    pub(super) ends_moved: Notify,
    /// `npx -y PACKAGE` launches resolved to their bin: (npx, package) to path.
    pub(super) launchers: StdMutex<HashMap<(String, String), String>>,
    /// Failed probes' reasons (`probeError`).
    pub probe_errors: StdMutex<HashMap<String, String>>,
    /// Lifecycle timers (the idle harness exit) run on this clock.
    pub(super) clock: StdMutex<Arc<dyn crate::clock::Clock>>,
    /// A session harness unused for this long exits (`idle.rs`); None: never.
    pub(super) idle_child: StdMutex<Option<std::time::Duration>>,
    /// `residency.rs`, `ACPMUX_IDLE_POLICY`.
    pub(super) idle_policy: std::sync::atomic::AtomicU8,
    /// Idle limit for a starting harness (`START_HUNG`).
    pub(super) start_hung: StdMutex<std::time::Duration>,
    /// Test-set runner, spool (`bg_tasks.rs`).
    pub(super) bg_runner: StdMutex<Option<(crate::self_command::SelfCommand, u64)>>,
    /// Background-task starts, one at a time (`bg_tasks.rs`).
    pub(super) bg_starts: tokio::sync::Mutex<()>,
    /// The chats' task folders at their last look (`bg_folder.rs`).
    pub(super) bg_folders: bg_folder::BgFolders,
    /// `ACPMUX_PROBE_HARNESSES`; None: all.
    pub(super) probe_only: StdMutex<Option<std::collections::BTreeSet<String>>>,
    pub(super) idle_wake: Arc<Notify>,
    /// Paces (`auto_resume/capacity_gate.rs`).
    pub(super) capacity_gate: auto_resume::CapacityGate,
    pub(super) idle_reaper: AtomicBool,
    /// The clocks at the last gap check, and how many gaps were seen (`resume.rs`).
    pub(super) resume_watch: Arc<resume::ResumeState>,
    pub(super) resumes: tokio::sync::watch::Sender<u64>,
    /// Last person prompt, Unix ms; 0 never.
    pub(super) person_prompts: tokio::sync::watch::Sender<u64>,
    /// Tool calls whose wait is handed to the platform (`parked_wait.rs`).
    pub parked: crate::parked_wait::Parked,
    /// Paused replicas, journals (`paused_fs.rs`).
    pub(super) paused_fs: Option<Arc<crate::write_journal::paused::PausedFs>>,
    /// Set when `shutdown_all` starts: the idle reaper stops for good.
    pub(super) stopping: AtomicBool,
    /// Held by one idle reaper pass; shutdown waits for it after `stopping`.
    pub(super) idle_pass: Mutex<()>,
    /// Hidden pre-created sessions for instant harness switches (`pool/`).
    pub(super) pool: Arc<pool::PoolState>,
    /// The merged asking-mode table for Web connections (`web_control.rs`).
    pub(super) web_modes: StdMutex<web_control::WebModeCache>,
    /// Where the folder-trust gate reads (`server/trust_gate.rs`); None: no gate.
    pub(super) trust_gate: StdMutex<Option<crate::trust::Paths>>,
    /// Remote chains' (`remote_sandbox.rs`).
    pub(super) remote_sandbox_exec: StdMutex<PathBuf>,
    /// Test fault; never the pinned bwrap.
    #[cfg(target_os = "linux")]
    pub(super) linux_bwrap_probe: StdMutex<Option<PathBuf>>,
    /// Where `vm_host.rs` reads the creation marker (`/`; a folder in tests).
    pub(super) vm_marker_root: StdMutex<PathBuf>,
    /// The device-wide chat index, once started (`chats/`).
    pub(crate) chats: std::sync::OnceLock<Arc<crate::chats::ChatService>>,
    /// Work that waits for the chat index to start (`Hub::when_chats_ready`).
    pub(crate) chats_waiters: StdMutex<Vec<crate::chats::ChatsWaiter>>,
    /// App `sessionRecap` (`away_recap.rs`).
    pub(super) session_recap: AtomicBool,
    /// App `terminalChatWritable` (`release_to_watch.rs`): terminal chats writable.
    pub(super) terminal_chat_writable: AtomicBool,
    /// Recap times, nanos (`away_recap.rs`).
    pub(super) recap_due: StdMutex<HashMap<String, u64>>,
    /// Host moves done or skipped (`host_level.rs`).
    pub(super) host_moved: StdMutex<HashSet<String>>,
    /// Wakes the recap loop when `recap_due` changes.
    pub(super) recap_wake: Arc<Notify>,
    /// Test coach rewriter (`prompt_coach.rs`).
    pub(super) coach_rewriter: StdMutex<Option<prompt_coach::CoachRewriter>>,
    /// Triage due/running; true: rerun (`surge_triage.rs`).
    pub(super) surge_triage_due: StdMutex<HashMap<String, bool>>,
    /// Test surge triager (`surge_triage.rs`).
    pub(super) surge_triager: StdMutex<Option<surge_triage::SurgeTriager>>,
    /// Test override; `None` reads Show Preview Features (`surge_inbox_on`).
    pub(super) surge_inbox: StdMutex<Option<bool>>,
    /// The fleet hold as its file last read (`session_hold.rs`).
    pub(crate) fleet_hold: StdMutex<session_hold::FleetHoldCache>,
    /// Wakes `start_fleet_thaw`.
    pub(crate) fleet_thaw: Notify,
    /// Each chat's surge triage state between passes (`surge_triage.rs` `Journal`).
    pub(super) surge_triage_journals: StdMutex<HashMap<String, surge_triage::Journal>>,
    /// The thread owners every chat subscribed itself to (`surge_triage.rs`).
    pub(super) surge_subscribers: StdMutex<surge_triage::Subscribers>,
    /// Digest turn, reply period (`surge_triage.rs` `DigestPace`).
    pub(super) surge_digest_pace: StdMutex<HashMap<String, surge_triage::DigestPace>>,
    /// Test prompt triager (`person_hold.rs`).
    pub(super) prompt_triager: StdMutex<Option<person_hold::PromptTriager>>,
    /// Forced start mode, change count.
    pub(super) start_mode_state: start_mode_state::StartModeCell,
    /// Prior runs' caller tokens, by session.
    pub(super) caller_registry: caller_registry::CallerRegistry,
    /// Serializes `allowFullAccess` pushes.
    pub(super) full_access_pushes: tokio::sync::Mutex<()>,
    /// Read: family message/answer, check to write. Write: stored MDM off (`full_access_bound.rs`).
    pub(super) family_gate: Arc<tokio::sync::RwLock<()>>,
    /// Bumped on gate timeout: holders cut.
    pub(super) family_cut: tokio::sync::watch::Sender<u64>,
    /// By permission id (`subsession_answer.rs`).
    pub(super) answer_fences: StdMutex<HashMap<String, crate::agent::Fence>>,
    /// Pending retractions: repeats answer as the first (`withdraw.rs`).
    pub(super) withdraws: StdMutex<WithdrawsInFlight>,
    /// Tests: pause before a family write.
    #[cfg(test)]
    pub(super) family_write_seam: full_access_bound::WriteSeam,
    /// Tests: pause during `turns::agent_blocks`.
    #[cfg(test)]
    pub(super) copy_seam: full_access_bound::WriteSeam,
    /// Tests: fork paused pre-cut (`fork.rs`).
    #[cfg(test)]
    pub(super) fork_seam: full_access_bound::WriteSeam,
    /// Tests only: pause an admitted prompt before its logical turn is installed.
    #[cfg(test)]
    pub(super) prompt_start_seam: full_access_bound::WriteSeam,
    /// Tests only: pause a prompt before it reaches queue admission.
    #[cfg(test)]
    pub(super) prompt_admission_seam: full_access_bound::WriteSeam,
    /// Tests: pause shown turn pre-accept.
    #[cfg(test)]
    pub(super) turn_shown_seam: full_access_bound::WriteSeam,
    /// Tests: pause first work (`inbox.rs`).
    #[cfg(test)]
    pub(super) first_work_seam: full_access_bound::WriteSeam,
    /// Tests: pause `finish_turn` pre-write.
    #[cfg(test)]
    pub(super) finish_seam: full_access_bound::WriteSeam,
    /// Tests only: pause purge after store deletion, before ID-keyed cleanup.
    #[cfg(test)]
    pub(super) purge_seam: full_access_bound::WriteSeam,
    /// Old rules: `journal_restore::AT_91B`.
    #[cfg(test)]
    pub(super) old_rules: std::sync::atomic::AtomicU8,
    /// Tests only: pause a retry's task before it sets its wait (`auto_resume.rs`).
    #[cfg(test)]
    pub(super) retry_seam: full_access_bound::WriteSeam,
    /// Tests: blocking pause before write (`fail_unless_shutdown_settles`).
    #[cfg(test)]
    pub(super) settle_seam: full_access_bound::WriteSeam,
    /// Tests: blocking pause before `prompt_refused` write (`check_dispatch`).
    #[cfg(test)]
    pub(super) refuse_seam: full_access_bound::WriteSeam,
    /// Tests only: delay a Stop before its notification reaches the child writer.
    #[cfg(test)]
    pub(super) cancel_write_seam: Arc<full_access_bound::WriteSeam>,
    /// Tests: runs before `queued` is logged.
    #[cfg(test)]
    pub(super) queued_log_seam: StdMutex<Option<Box<dyn FnOnce() + Send>>>,
    /// Tests: act as a build without queue approval (`transfer_in.rs`).
    #[cfg(test)]
    pub(super) queue_approval_off: AtomicBool,
    pub(super) harness_watch: harness_watch::HarnessWatchState,
    /// The one check of every watched transcript (`watch_tick.rs`).
    pub(super) watch_ticker: watch::WatchTicker,
    /// The settings file watched for start-mode changes (`settings_watch.rs`).
    pub(super) settings_watch: settings_watch::SettingsWatchState,
    /// Bumped on each settings file change; timerless waiters subscribe (`desktop_bridge.rs`).
    pub(super) settings_changes: tokio::sync::watch::Sender<u64>,
    /// Session folders' HEADs (`git_watch.rs`).
    pub(super) git_watch: git_watch::GitWatchState,
    /// Whether `dynamic` sessions yield the CPU now (`cpu_pressure.rs`).
    pub(super) cpu_pressure: StdMutex<crate::cpu_class::pressure::Controller>,
    pub catalog: Arc<crate::catalog::CatalogService>,
    /// ChatGPT sign-in and refresh locks.
    pub(crate) subscriptions: Arc<crate::subscriptions::Service>,
    pub chatgpt: Arc<crate::chatgpt::Service>,
    /// One-click Claude Code tokens (`claude setup-token` in the daemon's own pty).
    pub claude_token: Arc<crate::claude_token::Service>,
    /// Agent CLI health (`harness_health`, `hub/health_view.rs`).
    pub health: Arc<crate::harness_health::HealthService>,
    /// The token the web listener checks now (`web_token.rs`).
    pub web_token: WebToken,
    /// This launch's person key (`person.rs`): who may allow and grant.
    pub person: person::PersonGate,
    /// Who has each chat open and who types in it, in memory only (`presence.rs`).
    pub presence: presence::Presence,
    /// Who is on this machine now, across devices, in memory only (`here.rs`).
    pub here: here::HereTable,
    /// Titles, read marks (`synced.rs`).
    pub synced: std::sync::OnceLock<synced::Synced>,
    /// How long a move may go without its client (`transfer_watch.rs`).
    pub(super) transfer_lease: StdMutex<std::time::Duration>,
    /// Watched moves (`transfer_watch.rs`).
    pub(super) watched_moves: StdMutex<HashSet<String>>,
    /// A move's source dial (`transfer_pull.rs`): `TransferSource` or a test's.
    pub(super) transfer_dial: StdMutex<Option<Arc<dyn transfer_pull::TransferDial>>>,
    /// Parked circuits (`transfer_park.rs`).
    pub(super) parked_moves: StdMutex<transfer_park::Parked>,
    /// How long Ctrl-B waits for Claude Code's answer (`processes.rs`).
    pub(super) background_timeout: StdMutex<std::time::Duration>,
    /// Shell auto-background delay; None: never.
    pub(super) auto_background_after: StdMutex<Option<std::time::Duration>>,
    /// The `<session>/<tool call>` shells a timer of `auto_background.rs` watches.
    pub(super) auto_background_armed: StdMutex<std::collections::HashSet<String>>,
    /// Delay before a waiting message backgrounds a call; None: never.
    pub(super) message_background_after: StdMutex<Option<std::time::Duration>>,
    /// Chats agents offered the person, still open (`offers.rs`).
    pub(super) offers: offers::Offers,
    /// Which session each lane reports its turns to (`lane_reports.rs`).
    pub(super) lane_reports: lane_reports::LaneReports,
    /// Authenticated parents already receiving a lane result through wait/history.
    lane_report_reads: lane_report_reads::LaneReportReads,
    /// Who waits on whom now, for class inheritance (`wait_edges.rs`).
    wait_edges: wait_edges::WaitEdges,
    /// Open sub-sessions per parent and starts in flight (`subsessions.rs`).
    pub(super) subsessions: subsessions::Index,
    pub(super) races_running: StdMutex<std::collections::HashSet<String>>,
    /// Creates admitted and still starting (`admission.rs`).
    pub(super) admitting: admission::Admitting,
    /// Run slots of each session's sub-sessions (`subsession_runs.rs`).
    pub(super) subsession_runs: Arc<subsession_runs::Runs>,
    /// Open `_acpmux/wait`s, shown as `openWaits`.
    pub(crate) open_waits: std::sync::atomic::AtomicUsize,
    /// `session/update` encodes: once per record, not per connection (HOT PATH AUDIT F, A4).
    pub(crate) session_update_encodes: std::sync::atomic::AtomicU64,
    /// Watcher row builds: one per record, not N.
    pub(crate) watcher_row_builds: std::sync::atomic::AtomicU64,
    /// `_acpmux/wait` row evaluations; a streamed token costs none (HOT PATH AUDIT F, A1).
    pub(crate) wait_evaluations: std::sync::atomic::AtomicU64,
    /// Failed subagents waiting to be resumed, by chat (`subagent_retry.rs`).
    pub(super) subagent_retries: subagent_retry::Retries,
    /// Subagent briefs (`subagent_resume.rs`).
    pub(super) subagent_resumes: subagent_resume::Resumes,
    /// Fired by `set_transfer_lease`: each move's watch reads the new lease now.
    pub(super) transfer_lease_changed: Notify,
    /// Secrets agents asked the person for, and their one-use refs (`secrets.rs`).
    pub(super) secrets: secrets::Secrets,
    pub(super) mcp_connects: mcp_connect::McpConnects,
    /// Trust-card waits (`trust_wait.rs`).
    pub(super) trust_waits: trust_wait::Waits,
    /// `send --no-wait` messages, unaccepted forwards.
    pub(crate) outbox: outbox::Outbox,
    /// Shared outbox attempt budget; waiters park before the journal lock or SSH.
    pub(crate) outbox_attempts: tokio::sync::Semaphore,
    /// Per-host ssh carry cooldown, per daemon so hubs never share it.
    pub(crate) ssh_carry_cooldown: std::sync::Mutex<crate::server::ssh_carry::Cooldown>,
    /// Team hub relaying sends to unknown names (`server/mesh_relay.rs`); sign-out clears,
    /// enroll sets it.
    pub mesh: crate::mesh::MeshSlot,
    /// Mesh relay loops (startup or live enroll); stopped at shutdown.
    pub mesh_relay: tokio::sync::Mutex<Option<crate::server::mesh_relay::MeshRelay>>,
    /// On-demand relay heartbeat so a moved chat is listed first (`list_on_mesh_now`).
    pub(crate) mesh_beat: StdMutex<std::sync::Weak<crate::server::mesh_relay::Beat>>,
    /// Serializes join changes (`server/machine_enroll.rs`): start, enroll, leave, shutdown.
    /// Each reads disk state under it.
    pub join_transition: Arc<tokio::sync::Mutex<()>>,
    /// Startup join task (stale leave, then relay); shutdown ends it first.
    pub join_start: std::sync::Mutex<Option<tokio::task::JoinHandle<()>>>,
    pub(crate) watches: watches::Watches,
    pub(crate) peer_accepts: outbox::PeerAccepts,
    /// A peer's live asks for sessions it has not listed yet (`held_asks.rs`).
    pub(crate) held_peer_asks: held_asks::HeldAsks,
    /// Sessions just created on another machine (`recent_creates.rs`).
    pub(crate) recent_creates: recent_creates::RecentCreates,
    /// Agent message pairs and their runaway guard (`agent_pairs.rs`).
    pub(super) agent_pairs: agent_pairs::AgentPairs,
    /// Pairing tickets and paired machines (`crate::pairing`).
    pub pairing: Arc<crate::pairing::Pairing>,
    /// Embedded tailnet node, lazy: never started unasked.
    #[cfg(all(unix, feature = "tailnet"))]
    pub(crate) tailnet_controller: std::sync::OnceLock<Arc<crate::tailnet::embedded::Controller>>,
    /// Placements, set by `_acpmux/tailnet/placement`.
    pub(crate) tailnet_placements: Arc<cmux_tailnet_front::PlacementTable>,
    /// Brief identities shared by dispatch, report and MCP clients.
    pub(crate) briefs: dispatch::Briefs,
    /// Every Claude workflow of this daemon's chats (`workflow_index.rs`).
    pub(crate) workflow_index: workflow_index::WorkflowIndex,
    /// Gate for predicted prompts, own and relayed (`suggestion_gate.rs`).
    pub(crate) suggestion_gate: StdMutex<crate::suggestion_gate::Gate>,
    /// `_acpmux/events` replies cached till a log changes.
    pub(crate) page_replies: page_replies::PageReplies,
    /// Machines that refused a forwarded start; auto pick puts them last.
    pub(crate) start_refusals: crate::start_refusals::StartRefusals,
}

/// Generations a cached closed row saw: all, own, open children. One row's change
/// moves its own only, so other rows keep their bytes.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(super) struct SummaryStamp {
    all: u64,
    own: u64,
    children: u64,
}

impl Hub {
    pub fn run_id(&self) -> String {
        self.person.instance().to_owned()
    }

    pub fn new(config: Config, store: Box<dyn Store>) -> Arc<Self> {
        Self::new_with_mailbox(config, store, Mailbox::memory())
    }

    /// Logs load in `load_logs` after ready, not before (3.9 GB took 26.8 s, 2026-10-20).
    pub fn new_deferred(config: Config, store: Box<dyn Store>, mailbox: Mailbox) -> Arc<Self> {
        Self::build(config, store, mailbox, true, false, None, true)
    }

    pub fn new_with_mailbox(config: Config, store: Box<dyn Store>, mailbox: Mailbox) -> Arc<Self> {
        Self::build(config, store, mailbox, false, false, None, true)
    }

    /// A daemon serves immediately; metadata is read after its ready line.
    pub fn new_loading(config: Config, store: Box<dyn Store>, mailbox: Mailbox) -> Arc<Self> {
        Self::build(config, store, mailbox, true, true, None, true)
    }

    /// Peers dial `wireguard` first, as a daemon's; for `tests/carrier_faults.rs`.
    #[doc(hidden)]
    pub fn new_with_wireguard(
        config: Config,
        store: Box<dyn Store>,
        wireguard: Arc<crate::wireguard::Transport>,
    ) -> Arc<Self> {
        Self::build(config, store, Mailbox::memory(), false, false, Some(wireguard), true)
    }

    pub(crate) fn new_loading_with_wireguard(
        config: Config,
        store: Box<dyn Store>,
        mailbox: Mailbox,
        wireguard: Option<Arc<crate::wireguard::Transport>>,
    ) -> Arc<Self> {
        Self::build(config, store, mailbox, true, true, wireguard, false)
    }

    fn build(
        config: Config,
        store: Box<dyn Store>,
        mailbox: Mailbox,
        deferred: bool,
        loading: bool,
        wireguard: Option<Arc<crate::wireguard::Transport>>,
        start_peers: bool,
    ) -> Arc<Self> {
        let events = list_guard::Events::new(8192);
        let (peer_notices, peer_notices_rx) = mpsc::channel(4096);
        let peers_cfg = config.peers.clone();
        let handoffs = handoff::Handoffs::open(store.handoff_dir());
        // Loaded now: forced `sessions.allowFullAccess` off holds after restart.
        let start_mode_state =
            start_mode_state::StartModeCell::load(start_mode_state::state_file(&config).as_deref());
        // Loaded first so a surviving agent's caller token is known at once.
        let caller_registry =
            caller_registry::CallerRegistry::load(caller_registry::state_file(&config));
        // Beside peer caches; none in memory.
        let home = store.peer_cache_dir().and_then(|p| p.parent().map(Path::to_path_buf));
        let peer_paths = Arc::new(crate::peer_last_good::LastGood::open(home.as_deref()));
        // `writeJournal.enabled` (`paused_fs.rs`).
        let paused_fs = paused_fs::open(&config, home.as_deref());
        // A removed peer's kept remote tokens go with it (`peer_kept_tokens.rs`).
        peer_paths
            .tokens
            .retain(peers_cfg.iter().map(|(name, pc)| (name.as_str(), pc.url.as_str())));
        let suggestion_gate = StdMutex::new(crate::suggestion_gate::Gate::open(home.as_deref()));
        // Beside the session store in its home; a memory store keeps it in memory only.
        let ledger = ledger::Ledger::open(home.as_ref().map(|h| h.join("ledger")));
        let team_settings_path = home.as_ref().map(|h| h.join(team_settings::FILE));
        let peer_snapshots = peer_snapshot::PeerSnapshots::open(home);
        let briefs = dispatch::Briefs::open(store.briefs_path());
        let audit = audit_log::AuditLog::open(store.audit_dir());
        let usage_stats = usage_view::UsageCache::saved_in(store.usage_tracker_dir());
        let page_rule_sessions =
            StdMutex::new(inbox::page_rule::session_names(config.page_rule.as_ref()));
        let usage_limits = StdMutex::new(config.usage_warnings.limits());
        let peer_wake = Arc::new(StdMutex::new(config.peer_wake.as_ref().map(|w| w.argv.clone())));
        #[cfg(feature = "hub-carrier")]
        let hub_carrier =
            crate::hub_carrier::HubCarrierSlot::for_daemon(&config, wireguard.as_ref());
        let auto_resume_disabled =
            config.auto_resume_delays_ms.as_deref().is_some_and(<[_]>::is_empty);
        let hub = Arc::new(Self {
            hub_ref: std::sync::OnceLock::new(),
            config: RwLock::new(config),
            auto_resume_disabled: AtomicBool::new(auto_resume_disabled),
            usage_limits,
            page_rule_sessions,
            wireguard,
            #[cfg(feature = "hub-carrier")]
            hub_carrier,
            #[cfg(feature = "hub-carrier")]
            hub_carrier_serve: Default::default(),
            #[cfg(feature = "hub-carrier")]
            hub_carrier_websocket: std::sync::OnceLock::new(),
            #[cfg(feature = "hub-carrier")]
            machine_routes: Default::default(),
            peer_paths,
            store: Box::new(crate::store::ForkView::new(store)),
            mailbox,
            forum: std::sync::OnceLock::new(),
            forum_hosted: std::sync::OnceLock::new(),
            sessions: StdMutex::new(HashMap::new()),
            evicted: Default::default(),
            deleted: Default::default(),
            spoken_handle_renames: StdMutex::new(()),
            live_session_ids: StdMutex::new(std::collections::HashSet::new()),
            closed_summary_cache: StdMutex::new(Default::default()),
            live_row_cache: StdMutex::new(Default::default()),
            chat_activity_cache: Default::default(),
            book_tee: std::sync::OnceLock::new(),
            rows: Default::default(),
            #[cfg(test)]
            closed_summary_builds: AtomicU64::new(0),
            #[cfg(test)]
            closed_summary_parses: AtomicU64::new(0),
            #[cfg(test)]
            live_row_renders: AtomicU64::new(0),
            #[cfg(test)]
            summaries_built: AtomicU64::new(0),
            message_repairs: StdMutex::new(std::collections::HashSet::new()),
            #[cfg(test)]
            message_projection_failures: StdMutex::new(std::collections::HashSet::new()),
            harness_homes: StdMutex::new(crate::adopt::HarnessHomes::from_env()),
            inline_btw: StdMutex::new(HashMap::new()),
            events,
            link_v2: Arc::default(),
            list_guard: Default::default(),
            op_once: Default::default(),
            list_order: Default::default(),
            requests_in_flight: Default::default(),
            usage_stats,
            usage_answers: Default::default(),
            ledger,
            models_fanouts: std::sync::atomic::AtomicUsize::new(0),
            review_index: Default::default(),
            audit,
            shutdown: Notify::new(),
            scope: cmux_scope::Scope::new("acpmux hub"),
            ws_shutdown: Default::default(),
            restart_requested: std::sync::atomic::AtomicBool::new(false),
            fatal: crate::supervise::Fatal::default(),
            started_at: now_ms(),
            peers: Default::default(),
            remote_sessions: Default::default(),
            pending_peer_routes: Default::default(),
            mesh_book: Default::default(),
            team_directory: Default::default(),
            team_settings: team_settings::TeamSettingsCell::new(team_settings_path),
            hub_health: Default::default(),
            mesh_read_parts: Default::default(),
            mesh_read_flights: Default::default(),
            child_tags: Default::default(),
            peer_leases: StdMutex::new(HashMap::new()),
            peer_cache_writers: StdMutex::new(HashMap::new()),
            cache_write_gate: Arc::new(StdMutex::new(())),
            #[cfg(test)]
            cache_test_writes: AtomicU64::new(0),
            #[cfg(test)]
            remote_rows_copied: AtomicU64::new(0),
            #[cfg(test)]
            cache_test_bytes: AtomicU64::new(0),
            #[cfg(test)]
            cache_test_write_delay_ms: AtomicU64::new(0),
            #[cfg(test)]
            cache_test_write_started: AtomicBool::new(false),
            #[cfg(test)]
            cache_test_delay_peer: StdMutex::new(None),
            #[cfg(test)]
            cache_test_flush_pause: StdMutex::new(None),
            #[cfg(test)]
            peer_notice_projection_hook: StdMutex::new(None),
            peer_config_gen: std::sync::atomic::AtomicU64::new(0),
            github_owners: Default::default(),
            channels: Default::default(),
            github_app: Default::default(),
            auto_holder: std::sync::OnceLock::new(),
            auto_turns: Default::default(),
            peer_snapshots,
            peer_notices,
            peer_wake,
            peer_notices_rx: Mutex::new(Some(peer_notices_rx)),
            peer_notices_stop: tokio::sync::watch::channel(false).0,
            peer_notices_finished: AtomicBool::new(false),
            peer_notices_done: Arc::new(Notify::new()),
            peer_cache_kick: Notify::new(),
            #[cfg(test)]
            cache_test_save_every_ms: AtomicU64::new(peer_cache::SAVE_EVERY_MS),
            model_lists: model_lists::ModelLists::default(),
            acp_cached: StdMutex::new(HashMap::new()),
            probed_choices: StdMutex::new(HashMap::new()),
            known_efforts: StdMutex::new(HashMap::new()),
            live_rechecks: StdMutex::new(HashMap::new()),
            live_ages: StdMutex::new(live_ages::LiveAges::default()),
            live_binary_check: std::sync::atomic::AtomicBool::new(false),
            refused_models: StdMutex::new(HashMap::new()),
            startup_ready: tokio::sync::watch::channel(true).0,
            kept_list_probes: tokio::sync::watch::channel(true).0,
            local_ready: tokio::sync::watch::channel(start_peers).0,
            spawn_ready: tokio::sync::watch::channel(true).0,
            startup_work_done: tokio::sync::watch::channel(true).0,
            store_load: store_load::StoreLoad::new(loading),
            logs_ready: tokio::sync::watch::channel(true).0,
            load_plan: Default::default(),
            queues_resumed: AtomicBool::new(false),
            clone_boot: std::sync::OnceLock::new(),
            retention_wake: Arc::new(Notify::new()),
            lifecycle_wake: Arc::new(Notify::new()),
            cold_rehydrated: Default::default(),
            cold_wake: Arc::new(Notify::new()),
            cold_recent: Default::default(),
            cold_sealed: Default::default(),
            cold_sealed_wake: Arc::new(Notify::new()),
            pack_grown: Default::default(),
            pack_grown_wake: Arc::new(Notify::new()),
            pack_checked: Default::default(),
            #[cfg(test)]
            cold_segments_level: Default::default(),
            adoption_ready: tokio::sync::watch::channel(true).0,
            chat_adopted_wake: Notify::new(),
            catalog_ready: tokio::sync::watch::channel(true).0,
            model_caches_ready: tokio::sync::watch::channel(true).0,
            login_env_requested: AtomicBool::new(false),
            importing: StdMutex::new(std::collections::HashSet::new()),
            pending_forks: Default::default(),
            retention_running: Arc::new(AtomicBool::new(false)),
            handoffs,
            agent_hosts: AtomicBool::new(false),
            shutdown_plan: StdMutex::new(shutdown::ShutdownPlan::default()),
            settled_by_shutdown: StdMutex::new(Default::default()),
            ends_moved: Notify::new(),
            launchers: StdMutex::new(HashMap::new()),
            probe_errors: StdMutex::new(HashMap::new()),
            clock: StdMutex::new(crate::clock::TokioClock::new()),
            idle_child: StdMutex::new(Some(IDLE_CHILD)),
            idle_policy: std::sync::atomic::AtomicU8::new(IdlePolicyKind::Static as u8),
            start_hung: StdMutex::new(start_watch::START_HUNG),
            workflow_runs: crate::workflow_runs::Service::default(),
            bg_runner: StdMutex::new(None),
            bg_starts: tokio::sync::Mutex::new(()),
            bg_folders: bg_folder::BgFolders::default(),
            probe_only: StdMutex::new(None),
            idle_wake: Arc::new(Notify::new()),
            capacity_gate: auto_resume::CapacityGate::default(),
            idle_reaper: AtomicBool::new(false),
            resume_watch: resume::new_watch(),
            resumes: tokio::sync::watch::channel(0).0,
            person_prompts: tokio::sync::watch::channel(0).0,
            parked: crate::parked_wait::Parked::default(),
            paused_fs,
            stopping: AtomicBool::new(false),
            idle_pass: Mutex::new(()),
            pool: Arc::new(pool::PoolState::new()),
            web_modes: StdMutex::new(Default::default()),
            trust_gate: StdMutex::new(None),
            remote_sandbox_exec: StdMutex::new(PathBuf::from(remote_sandbox::SANDBOX_EXEC)),
            #[cfg(target_os = "linux")]
            linux_bwrap_probe: StdMutex::new(None),
            vm_marker_root: StdMutex::new(PathBuf::from("/")),
            chats: std::sync::OnceLock::new(),
            chats_waiters: StdMutex::new(Vec::new()),
            session_recap: AtomicBool::new(away_recap::saved_setting()),
            terminal_chat_writable: AtomicBool::new(release_to_watch::saved_setting()),
            recap_due: StdMutex::new(HashMap::new()),
            host_moved: StdMutex::new(HashSet::new()),
            recap_wake: Arc::new(Notify::new()),
            coach_rewriter: StdMutex::new(None),
            surge_triage_due: StdMutex::new(HashMap::new()),
            surge_triager: StdMutex::new(None),
            surge_inbox: StdMutex::new(None),
            fleet_hold: StdMutex::new(session_hold::FleetHoldCache::default()),
            fleet_thaw: Notify::new(),
            surge_triage_journals: StdMutex::new(HashMap::new()),
            surge_subscribers: Default::default(),
            surge_digest_pace: StdMutex::new(HashMap::new()),
            prompt_triager: StdMutex::new(None),
            start_mode_state,
            caller_registry,
            full_access_pushes: tokio::sync::Mutex::new(()),
            family_gate: Arc::new(tokio::sync::RwLock::new(())),
            family_cut: tokio::sync::watch::channel(0).0,
            answer_fences: StdMutex::new(HashMap::new()),
            withdraws: StdMutex::new(HashMap::new()),
            #[cfg(test)]
            family_write_seam: Default::default(),
            #[cfg(test)]
            copy_seam: Default::default(),
            #[cfg(test)]
            fork_seam: Default::default(),
            #[cfg(test)]
            cancel_write_seam: Arc::new(Default::default()),
            #[cfg(test)]
            queued_log_seam: Default::default(),
            #[cfg(test)]
            queue_approval_off: AtomicBool::new(false),
            #[cfg(test)]
            prompt_start_seam: Default::default(),
            #[cfg(test)]
            prompt_admission_seam: Default::default(),
            #[cfg(test)]
            turn_shown_seam: Default::default(),
            #[cfg(test)]
            first_work_seam: Default::default(),
            #[cfg(test)]
            finish_seam: Default::default(),
            #[cfg(test)]
            purge_seam: Default::default(),
            #[cfg(test)]
            old_rules: std::sync::atomic::AtomicU8::new(0),
            #[cfg(test)]
            retry_seam: Default::default(),
            #[cfg(test)]
            settle_seam: Default::default(),
            #[cfg(test)]
            refuse_seam: Default::default(),
            harness_watch: Default::default(),
            watch_ticker: Default::default(),
            settings_watch: Default::default(),
            settings_changes: tokio::sync::watch::channel(0).0,
            git_watch: Default::default(),
            cpu_pressure: Default::default(),
            catalog: Arc::new(crate::catalog::CatalogService::new()),
            subscriptions: Arc::default(),
            chatgpt: Arc::new(crate::chatgpt::Service::default()),
            claude_token: Arc::new(crate::claude_token::Service::default()),
            health: Arc::new(crate::harness_health::HealthService::new()),
            web_token: WebToken::new(String::new()),
            person: Default::default(),
            presence: Default::default(),
            here: Default::default(),
            synced: std::sync::OnceLock::new(),
            workflow_index: Default::default(),
            suggestion_gate,
            page_replies: Default::default(),
            start_refusals: Default::default(),
            transfer_lease: StdMutex::new(transfer_watch::TRANSFER_LEASE),
            watched_moves: Default::default(),
            transfer_dial: StdMutex::new(None),
            parked_moves: Default::default(),
            background_timeout: StdMutex::new(processes::STOP_TIMEOUT),
            auto_background_after: StdMutex::new(auto_background::auto_background_from_env()),
            auto_background_armed: Default::default(),
            message_background_after: StdMutex::new(Some(
                auto_background::MESSAGE_BACKGROUND_AFTER,
            )),
            offers: Default::default(),
            lane_reports: Default::default(),
            lane_report_reads: Default::default(),
            wait_edges: Default::default(),
            subsessions: Default::default(),
            races_running: Default::default(),
            admitting: Default::default(),
            subsession_runs: Default::default(),
            open_waits: Default::default(),
            session_update_encodes: Default::default(),
            watcher_row_builds: Default::default(),
            wait_evaluations: Default::default(),
            subagent_retries: Default::default(),
            subagent_resumes: Default::default(),
            transfer_lease_changed: Notify::new(),
            secrets: Default::default(),
            mcp_connects: Default::default(),
            trust_waits: Default::default(),
            outbox: Default::default(),
            outbox_attempts: tokio::sync::Semaphore::new(8),
            ssh_carry_cooldown: Default::default(),
            mesh: Default::default(),
            mesh_relay: Default::default(),
            mesh_beat: Default::default(),
            join_transition: Default::default(),
            join_start: Default::default(),
            watches: Default::default(),
            peer_accepts: Default::default(),
            held_peer_asks: Default::default(),
            recent_creates: Default::default(),
            agent_pairs: Default::default(),
            pairing: Default::default(),
            #[cfg(all(unix, feature = "tailnet"))]
            tailnet_controller: std::sync::OnceLock::new(),
            tailnet_placements: Default::default(),
            briefs,
        });
        if let Ok(c) = hub.config.try_read() {
            hub.refresh_web_modes(&c);
        }
        hub.recover_staged_replacements();
        hub.watch_rehydrates();
        if loading {
            hub.logs_ready.send_replace(false);
            hub.adoption_ready.send_replace(false);
        } else {
            hub.load_from_store(deferred);
        }
        if !deferred {
            hub.load_logs();
        }
        if tokio::runtime::Handle::try_current().is_ok() {
            // Self-weak so workers don't own the hub; runtime hubs only, so tests can set fields.
            let _ = hub.hub_ref.set(Arc::downgrade(&hub));
            // Chats read at start get the synced winners kept for them (`synced.rs`).
            if !loading {
                hub.synced_after_start();
            }
            // Older chats read inboxes through it.
            for session in hub.sessions.lock().unwrap_or_else(|e| e.into_inner()).values() {
                let _ = session.hub_ref.set(Arc::downgrade(&hub));
            }
            // A copy's write reports prompts it saved, kept as delivery proof (`open_delivery.rs`).
            // Runtime hubs only.
            let weak = Arc::downgrade(&hub);
            let written: peer_snapshot::Written =
                Arc::new(move |key, generation, link, records, since| {
                    weak.upgrade().is_none_or(|hub| {
                        hub.proof_written(&key.0, &key.1, (generation, link), &records, since)
                    })
                });
            *hub.peer_snapshots.written.lock().unwrap_or_else(|e| e.into_inner()) = Some(written);
            // It takes the notices' receiver: it cannot run twice.
            crate::supervise::once("peer notice", &hub.fatal, hub.clone().peer_notice_loop());
            hub.rehydrate_worker();
            if !loading {
                hub.watch_orphans();
                hub.bg_notify_resume_in_background();
            }
            hub.watch_titles();
            hub.watch_recaps();
            if start_peers {
                for (name, pc) in peers_cfg {
                    hub.start_peer(&name, &pc);
                }
            }
        }
        hub
    }

    /// Drive lifecycle timers from `clock` (tests pass a `ManualClock`).
    pub fn set_clock(&self, clock: Arc<dyn crate::clock::Clock>) {
        *self.clock.lock().unwrap() = clock;
        self.idle_wake.notify_one();
    }

    /// Idle limit for a harness-waiting start before it ends (`start_watch.rs`).
    pub fn set_start_hung(&self, hung: std::time::Duration) {
        *self.start_hung.lock().unwrap_or_else(|e| e.into_inner()) = hung;
    }

    /// How long an unused session harness lives; None keeps it forever.
    pub fn set_idle_child(&self, idle: Option<std::time::Duration>) {
        *self.idle_child.lock().unwrap() = idle;
        self.idle_wake.notify_one();
    }

    /// Folder-trust gate for the agent pane, reading `paths`; None: off.
    pub fn set_trust_gate(&self, paths: Option<crate::trust::Paths>) {
        *self.trust_gate.lock_or_recover() = paths;
    }

    /// The gate's paths, while the gate is on.
    pub fn trust_gate(&self) -> Option<crate::trust::Paths> {
        self.trust_gate.lock_or_recover().clone()
    }

    /// Where adopt looks for harness sessions by default.
    pub fn harness_homes(&self) -> crate::adopt::HarnessHomes {
        self.harness_homes.lock_or_recover().clone()
    }

    /// Points adopt at other harness stores (tests use fixture stores).
    pub fn set_harness_homes(&self, homes: crate::adopt::HarnessHomes) {
        *self.harness_homes.lock_or_recover() = homes;
    }

    /// How many outbox deliveries are not settled yet (`outbox.rs`).
    pub fn outbox_unsettled(&self) -> usize {
        self.outbox.unsettled()
    }

    /// A [`Hub::subscribe`] reader lagged `missed` (E4): count, log, recheck idle chats.
    pub(super) fn lagged_reader(&self, reader: &'static str, missed: u64) -> Vec<Arc<Session>> {
        READER_LAGS.fetch_add(missed, Ordering::Relaxed);
        tracing::warn!(
            reader,
            missed,
            "a background event reader fell behind: it reads its chats again"
        );
        let sessions = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
        sessions.values().filter(|s| s.turn().is_none()).cloned().collect()
    }

    /// Tests only: `session`'s record of `kind`, heard as the hub's own event.
    #[cfg(test)]
    pub(crate) fn emit_for_test(&self, session: &str, kind: &str, msg: Value) {
        let record = EventRecord {
            seq: 1,
            at: 0,
            dir: "mux".into(),
            kind: kind.into(),
            msg,
            host_seq: None,
        };
        let _ = self.events.send(HubEvent {
            session_id: session.into(),
            record: Arc::new(record),
            remote: None,
            update_line: Default::default(),
            event_params: Default::default(),
            row: Default::default(),
            list_seq: 0,
            peer_batch: false,
        });
    }

    pub fn subscribe(&self) -> broadcast::Receiver<HubEvent> {
        self.events.subscribe()
    }

    /// Per-event connection wakes (`server/interest.rs`).
    pub(crate) fn fanout_router(&self) -> &Arc<crate::server::interest::Router> {
        self.events.router()
    }

    pub fn mailbox(&self) -> &Mailbox {
        &self.mailbox
    }

    pub(super) fn install_stored_session(
        &self,
        meta: SessionMeta,
        deferred: bool,
        hosted: bool,
        saved: bool,
    ) {
        if let Some(session) = self.install_stored(meta, deferred, hosted, saved) {
            // It may parent any row: one barrier rebuilds closed rows (`Events::changed`), no walk.
            self.events.changed(Some(&session));
        }
    }

    /// Reinstall an evicted chat (`evict.rs`); only its own row changes.
    pub(super) fn install_stored_session_quiet(&self, meta: SessionMeta) {
        if let Some(session) = self.install_stored(meta, false, false, true) {
            self.events.row_changed(&session);
        }
    }

    fn install_stored(
        &self,
        meta: SessionMeta,
        deferred: bool,
        hosted: bool,
        saved: bool,
    ) -> Option<Arc<Session>> {
        // Never replace an on-demand read's newer copy.
        let mut sessions = self.sessions.lock_or_recover();
        if sessions.contains_key(&meta.id) {
            return None;
        }
        let saved_meta = saved.then(|| meta.clone());
        let mut meta = meta;
        // An agent whose host still runs keeps its saved status until adoption reaches it:
        // it works on meanwhile, never shown idle (claude-sr2, 2026-10-26).
        let kept = deferred
            && hosted
            && matches!(
                meta.status,
                SessionStatus::Running | SessionStatus::Waiting | SessionStatus::Ready
            );
        if meta.status != SessionStatus::Closed && !kept {
            meta.status = SessionStatus::Idle;
        }
        // Kept Waiting loads Running: the host re-asks on adoption (`Hub::set_waiting`);
        // a reasonless Waiting never shows (goal cloud-chat-waiting-always-explained).
        if kept && meta.status == SessionStatus::Waiting {
            meta.status = SessionStatus::Running;
        }
        // Every child's short name stays taken (`subsessions.rs`).
        if let Some(link) = &meta.subsession {
            self.subsessions.note_name(&link.started_by, &link.short_name);
        }
        // Only a live sub-session holds a parent slot (`subsessions.rs`).
        if let Some(link) = meta.subsession.as_ref() {
            self.subsessions.note_status(&link.started_by, &meta.id, meta.status);
        }
        let cut_off = fork_start::close_cut_off(&mut meta);
        let session = self.make_session(meta);
        if let Some(meta) = saved_meta {
            session.meta_writer.note_saved(&meta, self.store.digest(&meta));
        }
        session.caught_up.store(false, Ordering::SeqCst);
        *session.transfer_authority.lock().unwrap_or_else(|e| e.into_inner()) = None;
        // Its log is read after the ready line (`log_load.rs`).
        *session.log_load.lock_or_recover() = false;
        session.log_loaded.store(false, Ordering::SeqCst);
        sessions.insert(session.id.clone(), session.clone());
        drop(sessions);
        // Closed for good: the next start finds it closed and says nothing again.
        if cut_off {
            self.save_meta(&session);
        }
        self.update_live_session_index(&session);
        Some(session)
    }

    /// Wait for all chat logs (or failure); one chat waits on its own (`session_log`).
    pub(crate) async fn wait_logs(&self) {
        let mut rx = self.logs_ready.subscribe();
        let _ = rx.wait_for(|ready| *ready).await;
    }

    /// After a hard stop the log may outrun meta: count its tail once so no seq repeats.
    pub(super) fn catch_up(&self, session: &Session) {
        #[cfg(test)]
        log_load::catch_up_note(&log_load::NOTE_BEFORE_CATCH_UP_LOCK, "takes the append lock");
        let _order = session.append_lock.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        self.catch_up_locked(session, false);
    }

    fn catch_up_locked(&self, session: &Session, checked: bool) {
        // Mark after counting; `scan_events` reads it unlocked (#36022 review, F1).
        if session.caught_up.load(Ordering::SeqCst) {
            return;
        }
        #[cfg(test)]
        log_load::catch_up_note(&log_load::NOTE_IN_CATCH_UP, "counts the tail");
        let after =
            session.meta.lock().unwrap_or_else(|e| e.into_inner()).harness_failures.through_seq;
        let mut results = Vec::new();
        // Append lock held; `turn_result` indexed.
        let restored = self.store.scan_back_read(
            checked,
            &session.id,
            after,
            u64::MAX,
            &|dir, kind| dir != b"mux" || kind != b"turn_result",
            &mut |record| {
                let success =
                    record.msg["status"] == "completed" && record.msg["stopReason"] != "cancelled";
                results.push(record);
                // A success settles earlier ones; the window bounds older streaks.
                !success && results.len() < crate::session_liveness::RESTORE_RESULTS
            },
        );
        let rebuilt = restored.is_ok() && !results.is_empty();
        if rebuilt {
            let mut meta = session.meta.lock().unwrap_or_else(|e| e.into_inner());
            // A result newer than meta (kill lost the save) becomes the last turn before any read (`log_load.rs`).
            if let Some(newest) = results.first() {
                Self::correct_last_turn(&mut meta, newest);
            }
            for record in results.into_iter().rev() {
                meta.harness_failures.observe(&record.msg, record.seq, record.at);
            }
        }
        let last_seq = session.meta.lock().unwrap().last_seq;
        self.catch_up_harness_sandbox(session, last_seq);
        if let Ok((extra, last)) = self.store.tail_after(&session.id, last_seq)
            && extra > 0
        {
            // Recovery start read from the log, not saved meta (#37284 at 8b5f3063, F2); none: `lastSeq`.
            let recovered = self.recovery_tail(session, last).ok().flatten();
            let mut meta = session.meta.lock().unwrap();
            meta.recovered_after = recovered;
            meta.event_count += extra;
            meta.last_seq = last;
            // Whether the tail held a transcript record is not read here: say it may have.
            meta.transcript_seq = last;
            // Log ahead of meta (hard stop): clients read commands from the log.
            meta.available_commands = None;
            session.seq.fetch_max(last, Ordering::SeqCst);
        }
        // Re-keep a restore's unstored keeps (#37284, F1); until read, not caught up and no log
        // read, so no queue loses its edits (F2). Then store a killed run's held tool output
        // first (`store/deferred.rs`).
        if !self.take_back_kept(session) || !self.take_back_held(session) {
            if rebuilt {
                self.save_meta(session);
            }
            return;
        }
        session.caught_up.store(true, Ordering::SeqCst);
        // Kept, so the next start scans only past what this one read.
        if rebuilt {
            self.save_meta(session);
        }
    }

    /// Runs `work` for each session on up to 8 threads (sessions are independent).
    pub(super) fn on_every_core(
        &self,
        sessions: &[Arc<Session>],
        work: impl Fn(&Arc<Session>) + Sync,
    ) {
        let workers = std::thread::available_parallelism().map_or(4, |n| n.get()).clamp(1, 8);
        let next = std::sync::atomic::AtomicUsize::new(0);
        std::thread::scope(|scope| {
            for _ in 0..workers.min(sessions.len()) {
                scope.spawn(|| {
                    while let Some(session) = sessions.get(next.fetch_add(1, Ordering::Relaxed)) {
                        work(session);
                    }
                });
            }
        });
    }

    pub(super) fn make_session(&self, mut meta: SessionMeta) -> Arc<Session> {
        // Re-hibernated; a turn wakes (`wake_for`).
        let hibernated_at = if meta.hibernated_ms != 0 { self.clock_now().max(1) } else { 0 };
        // Its gaps between turns, kept across the restart (`residency.rs` `Rhythm`).
        let idle_rhythm = self.restored_rhythm(&meta);
        // Older builds lacked `steering`.
        meta.steering |= crate::claude_stdio::steers_by_info(meta.agent_info.as_ref());
        let steering = meta.steering;
        // Unstarted, an adopted chat goes by its saved `agentInfo`.
        let backgrounds_work = crate::claude_stdio::steers_by_info(meta.agent_info.as_ref());
        // A moved-away chat stays frozen after restart (`queue::moving_error`).
        let moving =
            meta.moved_to.as_ref().map(|_| transfer_out::MOVED_AWAY.to_owned()).or_else(|| {
                // A saved Auto chat starts frozen; the holder loop frees it
                // (`auto_session/runtime/run.rs` `resume`).
                meta.auto_session
                    .as_ref()
                    .filter(|record| record.auto)
                    .map(|_| AUTO_AWAY.to_owned())
            });
        // May wait on harness (`wait_start`).
        let wait_start = meta.wait_start;
        let parent_print = views::parent_print_of(&meta);
        // A fork not started at a restart starts as the first daemon would.
        let (fork_from, rehydrate, rehydrate_note) = fork_start::restored(&meta);
        let session = Arc::new(Session {
            id: meta.id.clone(),
            seq: AtomicU64::new(meta.last_seq),
            book_hint: Arc::new(AtomicU64::new(meta.last_seq)),
            found_at_start: meta.last_seq,
            book_opened: Arc::default(),
            meta: StdMutex::new(meta),
            child: Mutex::new(None),
            spawn_lock: Arc::new(Mutex::new(())),
            fork_lock: Mutex::new(()),
            close_lock: Mutex::new(()),
            harness_use: Arc::new(RwLock::new(())),
            idle_refusal_logged: AtomicU64::new(0),
            append_lock: Default::default(),
            time_breakdown: StdMutex::new(Default::default()),
            meta_writer: Default::default(),
            message_ids: StdMutex::new(None),
            log_deferral: StdMutex::new(Default::default()),
            reply_slot: Default::default(),
            loading: AtomicBool::new(false),
            replaying: StdMutex::new(Vec::new()),
            caught_up: AtomicBool::new(true),
            log_load: StdMutex::new(true),
            log_loaded: AtomicBool::new(true),
            log_skipped: AtomicBool::new(false),
            auto_resume_restored: AtomicBool::new(false),
            protected_hold: AtomicBool::new(false),
            auto_resume: Default::default(),
            rate_hold: Default::default(),
            rate_note: Default::default(),
            turn_lock: Mutex::new(()),
            releasing: AtomicBool::new(false),
            turn_claimed: AtomicBool::new(false),
            admit: StdMutex::new(()),
            prompt_admission: Arc::new(tokio::sync::Mutex::new(())),
            restoring: AtomicBool::new(false),
            restore_done: tokio::sync::Notify::new(),
            recovery_pending: AtomicBool::new(false),
            parked: StdMutex::new(None),
            unparked: StdMutex::new(Vec::new()),
            unflushed: StdMutex::new(Vec::new()),
            kept_read: AtomicBool::new(false),
            held_read: AtomicBool::new(false),
            restore_token: AtomicU64::new(0),
            restore_lease: StdMutex::new(None),
            input_handoff: std::sync::Arc::new(Mutex::new(())),
            #[cfg(test)]
            sent_seam: Default::default(),
            turn: StdMutex::new(None),
            away: StdMutex::new(Default::default()),
            coach: Default::default(),
            queued: AtomicU64::new(0),
            queue: StdMutex::new(Vec::new()),
            prepared: StdMutex::new(std::collections::VecDeque::new()),
            prepared_done: StdMutex::new(std::collections::VecDeque::new()),
            cloud_generation: AtomicU64::new(
                std::env::var("CMUX_CLOUD_GENERATION")
                    .ok()
                    .and_then(|v| v.parse().ok())
                    .unwrap_or(0),
            ),
            team_information: Default::default(),
            queue_moved: Notify::new(),
            moving: StdMutex::new(moving),
            ownership_epoch: AtomicU64::new(0),
            ownership_epoch_valid: AtomicBool::new(true),
            transfer_authority: StdMutex::new(Some((0, false))),
            restored: StdMutex::new(Vec::new()),
            inbox_digests: StdMutex::new(HashMap::new()),
            digest_bytes: AtomicU64::new(0),
            stream: Default::default(),
            permissions: Default::default(),
            permission_epoch: AtomicU64::new(0),
            input_since: AtomicU64::new(0),
            wait_reason: StdMutex::new(None),
            work_below_since: StdMutex::new(0),
            loop_timers: StdMutex::new(None),
            asks_below: StdMutex::new((0, 0)),
            held_messages: StdMutex::new(std::collections::VecDeque::new()),
            unread_after_work: AtomicBool::new(false),
            asks_in_flight: std::sync::atomic::AtomicUsize::new(0),
            asks_landed: Notify::new(),
            rehydrate: AtomicBool::new(rehydrate),
            resume_cut_ask: AtomicBool::new(false),
            resumed_cut: AtomicBool::new(false),
            rehydrate_note: StdMutex::new(rehydrate_note),
            forum_retell: AtomicBool::new(false),
            forum_retold: std::sync::Mutex::default(),
            forum_telling: std::sync::Mutex::default(),
            launched_with_tools: std::sync::atomic::AtomicU8::new(0),
            codex_answer: StdMutex::default(),
            codex_answer_asked: StdMutex::default(),
            launch_env: StdMutex::new(None),
            credential: StdMutex::new(None),
            credential_set: Notify::new(),
            route_switch: AtomicBool::new(false),
            profile_respawn: AtomicBool::new(false),
            respawn_when_quiet: AtomicBool::new(false),
            respawn_required: AtomicBool::new(false),
            ending: StdMutex::new(None),
            detaching: AtomicBool::new(false),
            inbound: std::sync::OnceLock::new(),
            closed: tokio::sync::watch::channel(false).0,
            steering: AtomicBool::new(steering),
            backgrounds_work: AtomicBool::new(backgrounds_work),
            person: AtomicBool::new(false),
            wait_start: AtomicBool::new(wait_start),
            steer_now: Default::default(),
            steer_end: tokio::sync::watch::channel(None).0,
            fork_from: StdMutex::new(fork_from),
            agent_fork: StdMutex::new(None),
            applied: Default::default(),
            purged: Arc::new(AtomicBool::new(false)),
            replaced: AtomicBool::new(false),
            purging: AtomicBool::new(false),
            closing: AtomicBool::new(false),
            stops: AtomicU64::new(0),
            cancels: AtomicU64::new(0),
            claim_runs: StdMutex::new(Default::default()),
            prefetch: StdMutex::new(None),
            start_retry_wake: Notify::new(),
            start_retry_waits: AtomicBool::new(false),
            start_retry_cancels: AtomicU64::new(start_retry::NO_RETRY),
            cancel_forced_turn: StdMutex::new(None),
            unwritten_prompt: StdMutex::new(None),
            gathering: StdMutex::new(None),
            cold_batch: StdMutex::new(None),
            cold_batch_turn: AtomicBool::new(false),
            person_hold: StdMutex::new(None),
            cancel_forced_result_turn: StdMutex::new(None),
            stopping: StdMutex::new(None),
            stop_restart: StdMutex::new(None),
            stopped_agent: AtomicU64::new(0),
            stop_respawn: AtomicU64::new(0),
            taps: AtomicU64::new(0),
            raw_line_tap: AtomicU64::new(0),
            muted_taps: AtomicU64::new(0),
            stop_hold: AtomicU64::new(0),
            turn_hold: AtomicU64::new(0),
            compacting: AtomicBool::new(false),
            compaction_metadata_fenced: AtomicBool::new(false),
            status_writes: AtomicU64::new(0),
            status_changes: AtomicU64::new(0),
            state_seq: AtomicU64::new(0),
            summary_gen: AtomicU64::new(0),
            parent_print: AtomicU64::new(parent_print),
            attached: std::sync::atomic::AtomicUsize::new(0),
            hidden: std::sync::atomic::AtomicUsize::new(0),
            idle: std::sync::atomic::AtomicUsize::new(0),
            turn_ended_seq: AtomicU64::new(0),
            stderr_tail: StdMutex::new(std::collections::VecDeque::new()),
            exit_line: StdMutex::new(Default::default()),
            stderr_stream: StdMutex::new(session::SessionStderr::default()),
            prompts: StdMutex::new(std::collections::VecDeque::new()),
            kept_messages: StdMutex::new(std::collections::VecDeque::new()),
            accepted_prompts: StdMutex::new(std::collections::VecDeque::new()),
            pending_acceptances: StdMutex::new(std::collections::HashMap::new()),
            accepted_seq: tokio::sync::watch::channel(0).0,
            append_errors: AtomicU64::new(0),
            last_progress: AtomicU64::new(0),
            heard: AtomicU64::new(0),
            prompt_heard: AtomicU64::new(0),
            goal_watch: StdMutex::new(Default::default()),
            heard_at: std::sync::atomic::AtomicI64::new(0),
            stalled_recheck: AtomicU64::new(0),
            open_tools: StdMutex::new(Default::default()),
            unclosed_tools: StdMutex::new(Default::default()),
            loop_detector: Default::default(),
            harness_sandbox_calls: StdMutex::new(Default::default()),
            stalled_counted: StdMutex::new(None),
            stalled_gen: AtomicU64::new(0),
            sign_in_refused_turn: StdMutex::new(None),
            queued_prompt: StdMutex::new(Default::default()),
            last_model_at: AtomicU64::new(0),
            silent_turn: StdMutex::new(None),
            turn_cap_timer: StdMutex::new(None),
            last_wchan: StdMutex::new(None),
            inbox_state: Default::default(),
            inbox_loaded: AtomicBool::new(false),
            inbox_load: StdMutex::new(()),
            hub_ref: std::sync::OnceLock::new(),
            last_active: AtomicU64::new(self.clock_now()),
            evict_tried_at: AtomicU64::new(0),
            start_for: std::sync::atomic::AtomicU8::new(0),
            hibernated_at: AtomicU64::new(hibernated_at),
            idle_rhythm: StdMutex::new(idle_rhythm),
            wake_cause: StdMutex::new(None),
            policy_refusal: Default::default(),
            launch_backoff: Default::default(),
            agent_requests: std::sync::atomic::AtomicUsize::new(0),
            web_control_ended: AtomicBool::new(false),
            floor: Default::default(),
            subagents: Default::default(),
            fork_replay: Default::default(),
            harness_turn: AtomicBool::new(false),
            awaiting_reply: AtomicBool::new(false),
            logged_init: StdMutex::new(Default::default()),
            update_repeats: StdMutex::new(Default::default()),
            background_turns: Default::default(),
            processes: Default::default(),
            pr_creates: StdMutex::new(Default::default()),
            pr_closes: StdMutex::new(Default::default()),
            touch_queue: StdMutex::new(Default::default()),
            overlaps_told: StdMutex::new(Default::default()),
            start_calls: StdMutex::new(Default::default()),
            composers: StdMutex::new(Default::default()),
        });
        if let Some(hub) = self.hub_ref.get() {
            let _ = session.hub_ref.set(hub.clone());
        }
        // Found by its tags from now on (`permissions/display.rs`).
        self.child_tags.note(&session);
        // Its pull requests wait for a review verdict (`review_queue.rs`).
        self.note_session_prs(&session);
        self.restore_kept_credential(&session, hibernated_at);
        session
    }

    /// Sync the hot-path live index; the full map keeps closed chats for restore.
    pub(super) fn update_live_session_index(&self, session: &Session) {
        let mut live = self.live_session_ids.lock().unwrap_or_else(|e| e.into_inner());
        if session.status() == SessionStatus::Closed {
            live.remove(&session.id);
        } else {
            live.insert(session.id.clone());
        }
    }

    pub(super) fn remove_live_session_index(&self, id: &str) {
        self.live_session_ids.lock().unwrap_or_else(|e| e.into_inner()).remove(id);
        // A purged session leaves the map; a replacement may take its id.
        self.chat_activity_cache.invalidate();
    }

    /// Live sessions for hot paths; closed ones load by explicit id/name.
    pub(super) fn indexed_live_sessions(&self) -> Vec<Arc<Session>> {
        newest_first(self.live_session_handles())
    }

    /// Non-closed sessions (unordered, meta unread), which alone may hold an agent or turn.
    pub(super) fn live_session_handles(&self) -> Vec<Arc<Session>> {
        // Copy ids and drop that lock before taking `sessions`, so a purge can't deadlock.
        let ids: Vec<String> = self
            .live_session_ids
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .cloned()
            .collect();
        let sessions = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
        ids.into_iter().filter_map(|id| sessions.get(&id).cloned()).collect()
    }

    /// (all, live) counts, each under its own lock: not one snapshot.
    pub(super) fn session_counts(&self) -> (usize, usize) {
        let live = self.live_session_ids.lock().unwrap_or_else(|e| e.into_inner()).len();
        let all = self.sessions.lock().unwrap_or_else(|e| e.into_inner()).len();
        // An evicted chat counts as it did in memory: live unless closed (`evict.rs`).
        (all + self.evicted.len(), live + self.evicted.live_len())
    }

    // ------------------------------------------------------------ lookup

    pub fn sessions(&self) -> Vec<Arc<Session>> {
        newest_first(self.session_handles())
    }

    /// Every session, in no order and with no metadata read.
    pub(crate) fn session_handles(&self) -> Vec<Arc<Session>> {
        self.sessions.lock().unwrap_or_else(|e| e.into_inner()).values().cloned().collect()
    }

    /// Install the optional v2 tee; none (empty `acpmux.v2`) leaves v1 as is.
    pub(crate) fn install_v2_tee(&self, tee: Arc<list_tee::TeeHandle>) {
        self.events.install_tee(tee);
    }

    /// v2 lists hub rows ([`list_tee::HUB_ROWS_FEATURE`]).
    pub(crate) fn v2_lists_hub_rows(&self) -> bool {
        self.events.tee_lists_hub_rows()
    }

    /// Every chat this daemon has, in memory or evicted (`evict.rs`).
    pub(crate) fn session_count(&self) -> usize {
        self.sessions.lock().unwrap_or_else(|e| e.into_inner()).len() + self.evicted.len()
    }

    /// This daemon's own session `key` names: its id, its whole name, then a unique prefix of
    /// either. Only when none of those finds a session here and no peer lists one `key` names
    /// (by id, id prefix, whole name or `PEER/NAME`, `Hub::remote_strict_matches`), a bare key
    /// (no `/`) that is a sub-session's last name segment (`mac-ci-3` for `claude-sr2/mac-ci-3`,
    /// `session_name::ends_with_segments`) names it: so no key that found a session before
    /// short names, or was refused, finds another now. A short name only a peer's session has
    /// is the peer route's (`Hub::resolve_remote`); one several sessions share, here or on
    /// peers, is refused with their names. A miss is the plain `no session matches`
    /// (`Hub::unknown_session` adds the close names where a caller is told). A key with a `/`
    /// never matches by short name here: `HOST/NAME` stays a host's (`own_host.rs`).
    pub(super) fn resolve_here(&self, key: &str) -> Result<Arc<Session>, RpcError> {
        // The chats `key` may name that left memory come back first (`evict.rs`).
        self.rehydrate_named(key);
        let sessions = self.sessions.lock().unwrap();
        // Qualified ids route first; bare forms stay compatible.
        if let Some((host, mux_id)) = SessionReceipt::split_qualified_id(key)
            && host == LOCAL_HOST_ID
            && let Some(s) = sessions.get(mux_id)
        {
            return Ok(s.clone());
        }
        if let Some(s) = sessions.get(key) {
            return Ok(s.clone());
        }
        // Names read under meta locks, not cloned (cloning 2,500 took ~45 ms per call); one pass.
        let bare = !key.contains('/');
        let (mut by_name, mut by_segment, mut by_prefix) = (Vec::new(), Vec::new(), Vec::new());
        for s in sessions.values() {
            let meta = s.meta.lock_or_recover();
            let alias = meta.tags.get("session.alias").map(|tag| tag.value.as_str());
            if meta.name == key || alias == Some(key) {
                by_name.push(s.clone());
            }
            if bare && crate::session_name::ends_with_segments(&meta.name, key) {
                by_segment.push((s.clone(), meta.status == SessionStatus::Closed));
            }
            if s.id.starts_with(key)
                || meta.name.starts_with(key)
                || alias.is_some_and(|alias| alias.starts_with(key))
            {
                by_prefix.push(s.clone());
            }
        }
        drop(sessions);
        if by_name.len() == 1 {
            return Ok(by_name.remove(0));
        }
        // `session_handle.rs` (Leo, 2026-11-23: "the renaming paradigm still hasn't hit yet").
        if by_name.is_empty()
            && let Some(found) = self.resolve_handle_here(key)
        {
            return found;
        }
        // Former names (`former_names.rs`) next, unless a peer has it now (`resolve_remote`).
        if by_name.is_empty()
            && let Some(found) = self.resolve_former_here(key)
            && self.remote_strict_matches(key) == 0
        {
            return found;
        }
        let named = |matched: &[Arc<Session>]| -> Vec<String> {
            matched
                .iter()
                .map(|s| {
                    format!("{} ({})", s.meta.lock().unwrap_or_else(|e| e.into_inner()).name, s.id)
                })
                .collect()
        };
        let tied = |mut names: Vec<String>| {
            names.sort();
            names.dedup();
            crate::session_name::ambiguous(key, &names)
        };
        // Short names only when nothing above matches here and no peer lists `key`. Peer rows are
        // read only with a local candidate, sessions unlocked. Peer-only: `resolve_remote`'s.
        if by_name.is_empty()
            && by_prefix.is_empty()
            && !by_segment.is_empty()
            && self.remote_strict_matches(key) == 0
        {
            // Closed count only if no live match anywhere, as `hub/key_route.rs`.
            let remote = self.remote_segment_names(key);
            let live = by_segment.iter().any(|(_, closed)| !closed)
                || remote.iter().any(|(_, closed)| !closed);
            let here: Vec<Arc<Session>> = by_segment
                .into_iter()
                .filter(|(_, closed)| !live || !closed)
                .map(|(s, _)| s)
                .collect();
            let there: Vec<String> =
                remote.into_iter().filter(|(_, closed)| !live || !closed).map(|(n, _)| n).collect();
            match (here.as_slice(), there.len()) {
                ([one], 0) => return Ok(one.clone()),
                // The one a peer has is `resolve_remote`'s.
                ([], 1) => return Err(crate::session_name::not_found(key, &[])),
                // Several, here or on peers: a tie, refused with every name.
                _ => {
                    let mut names = named(&here);
                    names.extend(there);
                    return Err(tied(names));
                }
            }
        }
        match by_prefix.len() {
            1 => Ok(by_prefix.remove(0)),
            0 => Err(crate::session_name::not_found(key, &[])),
            _ => Err(tied(named(&by_prefix))),
        }
    }

    /// [id/name/prefix, live short, closed short] counts; peers yield per `Hub::resolve_remote`.
    pub(super) fn local_match_counts(&self, key: &str) -> [usize; 3] {
        self.rehydrate_named(key);
        let bare = !key.contains('/');
        let sessions = self.sessions.lock_or_recover();
        let mut counts = [0_usize; 3];
        for s in sessions.values() {
            let meta = s.meta.lock_or_recover();
            let alias = meta.tags.get("session.alias").map(|tag| tag.value.as_str());
            if s.id.starts_with(key)
                || meta.name.starts_with(key)
                || alias.is_some_and(|alias| alias.starts_with(key))
            {
                counts[0] = counts[0].saturating_add(1);
            } else if bare && crate::session_name::ends_with_segments(&meta.name, key) {
                let slot = if meta.status == SessionStatus::Closed { 2 } else { 1 };
                if let Some(count) = counts.get_mut(slot) {
                    *count = count.saturating_add(1);
                }
            }
        }
        counts
    }

    /// The one session whose last segment is bare `key` (`own_host.rs`); refused if several,
    /// closed only when none live.
    pub(super) fn resolve_short_here(&self, key: &str) -> Option<Result<Arc<Session>, RpcError>> {
        if key.contains('/') {
            return None;
        }
        self.rehydrate_named(key);
        let sessions = self.sessions.lock_or_recover();
        let (live, closed): (Vec<_>, Vec<_>) = sessions
            .values()
            .filter_map(|s| {
                let meta = s.meta.lock_or_recover();
                crate::session_name::ends_with_segments(&meta.name, key)
                    .then(|| (s.clone(), meta.name.clone(), meta.status == SessionStatus::Closed))
            })
            .partition(|(_, _, closed)| !closed);
        drop(sessions);
        let found = if live.is_empty() { closed } else { live };
        match found.as_slice() {
            [] => None,
            [(s, _, _)] => Some(Ok(s.clone())),
            many => Some(Err(crate::session_name::ambiguous(
                key,
                &many.iter().map(|(s, n, _)| format!("{n} ({})", s.id)).collect::<Vec<_>>(),
            ))),
        }
    }

    /// Refusal for an unknown key, with near names (`session_name::candidates`); reads all
    /// names, so caller-facing only.
    pub fn unknown_session(&self, key: &str) -> RpcError {
        let lower = key.to_ascii_lowercase();
        let mut names: Vec<String> = self
            .sessions
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .values()
            .filter_map(|s| {
                let name = s.meta.lock().unwrap_or_else(|e| e.into_inner()).name.clone();
                name.to_ascii_lowercase().contains(&lower).then_some(name)
            })
            .collect();
        names.extend(
            self.evicted.names().into_iter().filter(|n| n.to_ascii_lowercase().contains(&lower)),
        );
        names.extend(self.remote_names_containing(&lower));
        let close = crate::session_name::candidates(names.iter().map(String::as_str), key);
        crate::session_name::not_found(key, &close)
    }

    // ------------------------------------------------------------ logging

    pub(crate) fn append(
        &self,
        session: &Session,
        dir: &str,
        kind: &str,
        msg: Value,
    ) -> EventRecord {
        self.append_with_host_seq(session, dir, kind, msg, None)
    }

    /// Persist a message copy in `session`'s journal; the payload keeps the id for replay.
    #[cfg(test)]
    pub(super) fn append_message_event(
        &self,
        session: &Session,
        sender: Value,
        text: String,
        message_id: String,
        at: u64,
    ) -> bool {
        self.append_message_event_scoped(session, sender, text, message_id, at, None, None)
    }

    /// Receiving chat and its peer of a sender's copy: imports keep ids, so each is its own copy.
    #[allow(clippy::too_many_arguments)] // One copy's fields, each its own value.
    pub(super) fn append_message_event_scoped(
        &self,
        session: &Session,
        sender: Value,
        text: String,
        message_id: String,
        at: u64,
        target_scope: Option<&str>,
        target_peer: Option<&str>,
    ) -> bool {
        #[cfg(test)]
        if self
            .message_projection_failures
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&session.id)
        {
            return false;
        }
        let mut msg = json!({
            "sessionId": session.id.clone(),
            "sender": sender,
            "text": text,
            "at": at,
            "messageId": message_id,
        });
        if let Some(target) = target_scope {
            msg.set("_acpmuxTarget", json!(target));
            if let Some(peer) = target_peer {
                msg.set("_acpmuxTargetPeer", json!(peer));
            }
        }
        tool_paths::add_canonical_paths(session, "_acpmux/message", &mut msg);
        let _order = session.append_lock.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        self.catch_up_locked(session, false);
        // Retries re-accept an id: one journal projection per id, across restarts.
        // Index loads once; the append lock serializes check and append.
        let mut index = session.message_ids.lock().unwrap_or_else(|e| e.into_inner());
        if index.is_none() {
            let mut ids = std::collections::HashSet::new();
            if let Err(error) =
                self.store.scan_kinds(&session.id, &["_acpmux/message"], &mut |record| {
                    if let Some(id) = record.msg.get("messageId").and_then(Value::as_str) {
                        let target = record.msg.get("_acpmuxTarget").and_then(Value::as_str);
                        let peer = record.msg.get("_acpmuxTargetPeer").and_then(Value::as_str);
                        ids.insert(message_key(id, target, peer));
                    }
                    true
                })
            {
                tracing::warn!(session = %session.id, %error, "cannot read message projection ids");
                return false;
            }
            *index = Some(ids);
        }
        let Some(ids) = index.as_mut() else { return false };
        let key = message_key(&message_id, target_scope, target_peer);
        if ids.contains(&key) {
            return true;
        }
        // Journal time is append time: recovery can't regress activity. Published
        // once stored; a failed copy is repaired (`message_events.rs`).
        if self.append_at_locked(session, "mux", "_acpmux/message", msg, None, None, true, true).1 {
            ids.insert(key);
            true
        } else {
            false
        }
    }

    /// Sender copy of a prompt `target_peer` accepted.
    #[allow(clippy::too_many_arguments)] // One copy's fields, each its own value.
    pub(super) fn append_sender_message_event(
        &self,
        sender_session: &str,
        sender: Value,
        text: String,
        message_id: String,
        at: u64,
        target_peer: &str,
        target_session: &str,
    ) -> bool {
        if let Ok(session) = self.resolve(sender_session)
            && session.id == sender_session
        {
            self.append_message_event_scoped(
                &session,
                sender,
                text,
                message_id,
                at,
                Some(target_session),
                Some(target_peer),
            )
        } else {
            false
        }
    }

    pub(crate) fn append_stored(
        &self,
        session: &Session,
        dir: &str,
        kind: &str,
        msg: Value,
    ) -> bool {
        self.append_logged(session, dir, kind, msg, None).1
    }

    /// Append one record; `host_seq` names the agent host entry it logs.
    pub(super) fn append_with_host_seq(
        &self,
        session: &Session,
        dir: &str,
        kind: &str,
        msg: Value,
        host_seq: Option<u64>,
    ) -> EventRecord {
        self.append_logged(session, dir, kind, msg, host_seq).0
    }

    /// [`Hub::append_with_host_seq`] + stored? (purged: yes); the tap acks on it.
    pub(super) fn append_logged(
        &self,
        session: &Session,
        dir: &str,
        kind: &str,
        msg: Value,
        host_seq: Option<u64>,
    ) -> (EventRecord, bool) {
        self.append_at(session, dir, kind, msg, host_seq, None)
    }

    /// Persist, no broadcast: the state event after it is the first watchers see.
    pub(super) fn append_quiet(
        &self,
        session: &Session,
        dir: &str,
        kind: &str,
        msg: Value,
    ) -> EventRecord {
        let mut msg = msg;
        tool_paths::add_canonical_paths(session, kind, &mut msg);
        let _order = session.append_lock.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        self.catch_up_locked(session, false);
        self.append_at_locked(session, dir, kind, msg, None, None, false, false).0
    }

    /// [`Hub::append_logged`] dated `at` (Unix ms, None: now).
    pub(super) fn append_at(
        &self,
        session: &Session,
        dir: &str,
        kind: &str,
        msg: Value,
        host_seq: Option<u64>,
        at: Option<u64>,
    ) -> (EventRecord, bool) {
        let mut msg = msg;
        // Off the append lock: it reads the disk.
        tool_paths::add_canonical_paths(session, kind, &mut msg);
        // Frames finished UI edits, shell calls.
        turn_frames::record(&session.id, kind, &msg);
        // Check red twice: best-of-N (RFD 0158 §3).
        best_of_n::record(&session.id, kind, &msg);
        // Artifact card: edits, tests, PRs.
        turn_artifacts::record(&session.id, kind, &msg);
        let _order = session.append_lock.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        self.catch_up_locked(session, false);
        self.append_at_locked(session, dir, kind, msg, host_seq, at, false, true)
    }

    /// One [`Hub::append_at_locked`] record; refused: not counted or published.
    /// `stored_only`: caller re-appends (`restore_writer.rs`). `kept`: log's copy.
    #[allow(clippy::too_many_arguments)]
    fn append_record_locked(
        &self,
        session: &Session,
        dir: &str,
        kind: &str,
        msg: Value,
        host_seq: Option<u64>,
        at: Option<u64>,
        stored_only: bool,
        kept: log_deferral::Kept,
        notify: bool,
    ) -> (EventRecord, bool) {
        let msg = restore_writer::marked(msg);
        // Restore owns the chat: record waits.
        let (msg, kept) = match self.parked_write(
            session,
            dir,
            kind,
            msg,
            host_seq,
            at,
            stored_only,
            kept,
            notify,
        ) {
            Ok(parked) => return parked,
            Err(back) => back,
        };
        // Restore's backlog goes in first.
        let (msg, kept) = match self.behind_unparked(
            session,
            dir,
            kind,
            msg,
            host_seq,
            at,
            stored_only,
            kept,
            notify,
        ) {
            Ok(behind) => return behind,
            Err(back) => back,
        };
        self.write_record_locked(session, dir, kind, msg, host_seq, at, kept, notify)
    }

    /// [`Hub::append_record_locked`]'s write, once nothing holds the record back.
    #[allow(clippy::too_many_arguments)]
    fn write_record_locked(
        &self,
        session: &Session,
        dir: &str,
        kind: &str,
        msg: Value,
        host_seq: Option<u64>,
        at: Option<u64>,
        kept: log_deferral::Kept,
        notify: bool,
    ) -> (EventRecord, bool) {
        let started = std::time::Instant::now();
        let seq = session.seq.fetch_add(1, Ordering::SeqCst) + 1;
        let at = at.unwrap_or_else(now_ms);
        // Log a harmless receipt; dropping it loses host_seq and replays on reconnect.
        let fenced = dir == "in"
            && msg.pointer("/params/update").is_some_and(|u| session.fences_compaction_update(u));
        let record = if fenced {
            EventRecord {
                seq,
                at,
                dir: "mux".into(),
                kind: "compaction_metadata_fenced".into(),
                msg: json!({"sourceKind": kind}),
                host_seq,
            }
        } else {
            EventRecord { seq, at, dir: dir.into(), kind: kind.into(), msg, host_seq }
        };
        // The agent message runaway guard reads progress from here, not the store.
        if agent_pairs::progress_record(&record) {
            session.last_progress.store(seq, Ordering::SeqCst);
        }
        if session.purged.load(Ordering::SeqCst) {
            return (record, true);
        }
        // Bookkeeping keeps no agent awake (`idle.rs`): usage (`usage_view.rs`),
        // host takeback, marks (`seen.rs`).
        if !idle::bookkeeping(&record.dir, &record.kind, &record.msg) {
            self.touch(session);
        }
        // A stub goes in without the record's recovery mark (`restore_writer.rs`).
        let stub = matches!(kept, log_deferral::Kept::Stub(_)) && !fenced;
        let appending = std::time::Instant::now();
        let appended = match kept {
            // A fenced record keeps its receipt.
            log_deferral::Kept::Stub(msg) if !fenced => self.store.append(
                &session.id,
                &EventRecord { msg, dir: record.dir.clone(), kind: record.kind.clone(), ..record },
            ),
            _ => self.store.append(&session.id, &record),
        };
        let store_time = appending.elapsed();
        let stored = match appended {
            Ok(()) => true,
            Err(e) => {
                session.append_errors.fetch_add(1, Ordering::SeqCst);
                tracing::warn!(session = %session.id, "append failed: {e}");
                false
            }
        };
        if stored {
            session.note_transfer_event(&record);
            let (save, backfill) = {
                let mut breakdown =
                    session.time_breakdown.lock().unwrap_or_else(|e| e.into_inner());
                if breakdown.initialized {
                    breakdown.record(&record);
                    // Bound restart folding to `SAVE_EVERY` records.
                    let due =
                        breakdown.last_seq() >= breakdown.saved_seq + time_breakdown::SAVE_EVERY;
                    let save = due.then(|| breakdown.save()).flatten();
                    if let Some((_, seq)) = &save {
                        breakdown.saved_seq = *seq;
                    }
                    (save, false)
                } else {
                    // A chat with no saved copy is folded once, here, never by an open.
                    (None, record.kind == "turn_result")
                }
            };
            if let Some((bytes, seq)) = save
                && let Some(dir) = self.store.session_path(&session.id)
            {
                self.write_time_breakdown(session, &dir.join(time_breakdown::FILE), &bytes, seq);
            }
            if backfill {
                self.start_time_breakdown_backfill(session);
            }
            // Review index + audit: O(1), no wait.
            self.observe_for_review(session, &record);
        }
        // Closed: `status`/`stopped` each reclose the log (`store.rs`).
        if session.status() == SessionStatus::Closed {
            self.store.close_log(&session.id);
        }
        // Refused (backlog full, write failed): not counted or published, so no viewer
        // sees what no log holds (rework stage 3, C3). Readers skip the gap.
        if !stored {
            return (record, false);
        }
        // Stored: v2's book tee marks the chat regardless of `notify` (no I/O, no wait).
        if let Some(tee) = self.book_tee.get() {
            #[cfg(test)]
            let started = std::time::Instant::now();
            tee.mark(session, seq);
            #[cfg(test)]
            book_tee::note_hook(started.elapsed());
        }
        {
            let mut m = session.meta.lock().unwrap();
            m.last_seq = seq;
            m.event_count += 1;
            m.updated_at = record.at;
            if paging::is_transcript(&record) {
                m.transcript_seq = seq;
            }
            if record.dir == "mux" && record.kind == "turn_result" {
                m.harness_failures.observe(&record.msg, record.seq, record.at);
            }
            // Where the journal's own recovery at its end begins, as the list names it.
            if stub {
                m.recovered_after = None;
            } else {
                restore_writer::note_recovery(&mut m, &record);
            }
            if record.dir == "mux" {
                m.harness_sandbox.observe(&record.kind, &record.msg, record.at);
            }
        }
        // Its last replies: O(1), once a read seeded them (`reply_slot.rs`).
        reply_slot::observe(session, &record);
        // The cost ledger's index: O(1), no IO (its writer thread writes the file).
        self.ledger.observe(session, &record);
        // Seq and date moved: cached row stale.
        session.summary_gen.fetch_add(1, Ordering::SeqCst);
        if matches!(
            kind,
            "status"
                | "permission_request"
                | "permission_decision"
                | "permission_auto"
                | "permission_group"
                | "permission_chat_allowance"
                | "turn_started"
                | "turn_result"
                | "turn_end"
                | "turn_error"
                | "stopping"
                | "unstuck"
                | "loop_detected"
                | "loop_cleared"
                | harness_sandbox::RECORD_KIND
                | "harness_sandbox_recovered"
                | work_below::RECORD_KIND
                | asks_below::RECORD_KIND
                | "queued"
                | "dequeued"
                | "queue_removed"
                | "queue_order"
                | "queue_restored"
                | "queue_paused"
                | "queue_resumed"
                | "created"
                | "tags"
                | "rules"
                | profile_respawn::RECORD_KIND
        ) {
            session.state_seq.fetch_add(1, Ordering::SeqCst);
        }
        let closed = session.status() == SessionStatus::Closed;
        self.chat_activity_cache.note(&session.id, &record.kind, closed);
        if notify {
            let event = HubEvent {
                session_id: session.id.clone(),
                record: Arc::new(record.clone()),
                remote: None,
                update_line: Default::default(),
                event_params: Default::default(),
                row: Default::default(),
                list_seq: 0,
                peer_batch: false,
            };
            // Streaming changes only a live chat's uncached row; a later close's
            // `status` marks closed rows stale.
            let _ = if list_guard::streamed_chunk(&record.dir, &record.kind)
                && session.status() != SessionStatus::Closed
            {
                self.events.send_live_stream(event)
            } else if list_guard::reaches_other_rows(&record.dir, &record.kind) {
                let sent = self.events.send(event);
                self.note_rows_reading(session);
                sent
            } else {
                // Else only this chat's row changes.
                self.events.send_row(session, event)
            };
        }
        crate::gauges::record_writes().note(store_time, started.elapsed());
        (record, stored)
    }

    pub fn set_rules(&self, session: &Session, rules: Option<Value>) {
        // A failed save is logged there; no request waits for this one.
        let _ = self.set_rules_answered(session, rules);
    }

    /// [`Hub::set_rules`]; answers once saved.
    pub(crate) fn set_rules_answered(
        &self,
        session: &Session,
        rules: Option<Value>,
    ) -> Result<(), RpcError> {
        self.permission_policy_changed(session, |m| m.permission_rules = rules.clone());
        // The line first, then the metadata (R-DURABILITY S3b, as `set_tags_answered`).
        self.append(session, "mux", "rules", json!({"rules": rules}));
        self.save_meta_answered(session)
    }

    /// Composer draft, off-transcript; whitespace-only clears, else kept as typed.
    pub fn set_composer_draft(
        &self,
        session: &Session,
        text: &str,
    ) -> Result<Option<String>, RpcError> {
        if session.moving().is_some() {
            return Err(RpcError::invalid_params(queue::moving_error(session).message));
        }
        let draft = (!text.trim().is_empty()).then(|| text.to_owned());
        {
            let mut meta = session.meta.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
            meta.composer_draft = draft.clone();
            meta.updated_at = now_ms();
        }
        // No record: tell peers now, re-sort (`list_order.rs`).
        self.events.row_changed_told(session);
        self.chat_activity_cache.note(
            &session.id,
            "composer_draft",
            session.status() == SessionStatus::Closed,
        );
        // Answered once saved: "the one durable shared draft" (`meta_save.rs`).
        self.save_meta_kept(session)?;
        // Synced-draft edit; a remote winner's value is no edit.
        self.synced_record(
            synced::draft_key(&session.id),
            draft.clone().map_or(serde_json::Value::Null, serde_json::Value::String),
        );
        Ok(draft)
    }

    /// Matching messages, newest first.
    pub fn session_search(
        &self,
        id: &str,
        query: &crate::session_search::Query,
    ) -> Result<Value, RpcError> {
        crate::session_search::search(self.store.as_ref(), id, query)
            .map_err(|e| RpcError::internal(format!("the session's log could not be read: {e}")))
    }

    /// Turn-by-turn summary from the event log.
    pub fn history(&self, session: &Session, limit: usize) -> Vec<Value> {
        // Summary kinds only, streamed: full parse was +347 MB for a 70 MB log.
        const KINDS: &[&str] = &[
            "user_message",
            "tool_call",
            "permission_request",
            "permission_auto",
            "usage_update",
            "turn_result",
            "turn_end",
            "turn_error",
        ];
        let kinds: Vec<&str> = KINDS.iter().chain(history_timing::KINDS).copied().collect();
        let mut timing = history_timing::Timing::default();
        let mut turns: Vec<Value> = Vec::new();
        let mut cur: Option<serde_json::Map<String, Value>> = None;
        let _ = self.scan_kinds_off(&session.id, &kinds, &mut |e: EventRecord| {
            let mut opened = false;
            match e.kind.as_str() {
                "user_message" if e.msg.get("steer").and_then(Value::as_bool) != Some(true) => {
                    if let Some(t) = cur.take() {
                        turns.push(Value::Object(t));
                    }
                    let mut t = serde_json::Map::new();
                    t.insert("seq".into(), json!(e.seq));
                    t.insert("startedAt".into(), json!(e.at));
                    t.insert(
                        "prompt".into(),
                        json!(short_text(
                            e.msg.get("text").and_then(Value::as_str).unwrap_or(""),
                            120
                        )),
                    );
                    t.insert("toolCalls".into(), json!(0));
                    t.insert("permissions".into(), json!(0));
                    t.insert("status".into(), json!("running"));
                    cur = Some(t);
                    opened = true;
                }
                "tool_call" => {
                    if let Some(t) = cur.as_mut() {
                        let n = t.get("toolCalls").and_then(Value::as_u64).unwrap_or(0);
                        t.insert("toolCalls".into(), json!(n + 1));
                    }
                }
                "permission_request" | "permission_auto" => {
                    if let Some(t) = cur.as_mut() {
                        let n = t.get("permissions").and_then(Value::as_u64).unwrap_or(0);
                        t.insert("permissions".into(), json!(n + 1));
                    }
                }
                "usage_update" => {
                    if let Some(t) = cur.as_mut()
                        && let Some(u) =
                            e.msg.pointer("/params/update/used").and_then(Value::as_u64)
                    {
                        t.insert("tokens".into(), json!(u));
                    }
                }
                "turn_result" => {
                    if let Some(t) = cur.as_mut() {
                        if let Some(id) = e.msg.get("turnId") {
                            t.insert("turnId".into(), id.clone());
                        }
                        t.insert(
                            "status".into(),
                            e.msg.get("status").cloned().unwrap_or(json!("completed")),
                        );
                        t.insert(
                            "stopReason".into(),
                            e.msg.get("stopReason").cloned().unwrap_or(Value::Null),
                        );
                        t.insert("endedAt".into(), json!(e.at));
                        let started = t.get("startedAt").and_then(Value::as_u64).unwrap_or(e.at);
                        t.insert("wallMs".into(), json!(e.at.saturating_sub(started)));
                        if let Some(err) = e.msg.get("error") {
                            t.insert("error".into(), err.clone());
                        }
                        // `outcome_unknown` (restart cut it) vs an agent error.
                        if let Some(detail) = e.msg.get("detail") {
                            t.insert("detail".into(), detail.clone());
                        }
                    }
                }
                "turn_end" | "turn_error" => {
                    // Older logs without turn_result.
                    if let Some(t) = cur.as_mut()
                        && t.get("endedAt").is_none()
                    {
                        let failed = e.kind == "turn_error";
                        t.insert(
                            "status".into(),
                            json!(if failed { "failed" } else { "completed" }),
                        );
                        t.insert(
                            "stopReason".into(),
                            e.msg.get("stopReason").cloned().unwrap_or(Value::Null),
                        );
                        t.insert("endedAt".into(), json!(e.at));
                        let started = t.get("startedAt").and_then(Value::as_u64).unwrap_or(e.at);
                        t.insert("wallMs".into(), json!(e.at.saturating_sub(started)));
                    }
                }
                _ => {}
            }
            timing.note(&e, cur.as_mut(), opened);
            true
        });
        if let Some(t) = cur.take() {
            turns.push(Value::Object(t));
        }
        let n = turns.len();
        turns.into_iter().skip(n.saturating_sub(limit)).collect()
    }

    /// The seq of the log's last `turn_result`; only those records are parsed.
    pub(super) fn latest_turn_result(&self, id: &str) -> Result<Option<u64>, RpcError> {
        let mut latest = None;
        self.store
            .scan_kinds(id, &["turn_result"], &mut |e: EventRecord| {
                latest = latest.max(Some(e.seq));
                true
            })
            .map_err(|e| RpcError::internal(e.to_string()))?;
        Ok(latest)
    }

    /// Off-thread sweep of gone sessions' tmp dirs (`agent/session_tmp.rs`);
    /// after meta load, before spawns.
    #[cfg(unix)]
    pub fn sweep_session_tmp(&self) {
        let mut metas: Vec<(String, SessionStatus)> = self
            .sessions()
            .iter()
            .map(|session| session.read_meta(|m| (m.id.clone(), m.status)))
            .collect();
        // An evicted chat keeps its folder as it did in memory (`evict.rs`).
        metas.extend(self.evicted.rows().iter().map(|row| (row.keys.id.clone(), row.keys.status)));
        let known: std::collections::HashSet<&str> =
            metas.iter().map(|(id, _)| id.as_str()).collect();
        let closed: std::collections::HashSet<&str> = metas
            .iter()
            .filter(|(_, status)| *status == SessionStatus::Closed)
            .map(|(id, _)| id.as_str())
            .collect();
        // A session whose record did not list still has its folder.
        let stored = |id: &str| {
            known.contains(id) || self.store.session_path(id).is_some_and(|d| d.exists())
        };
        // Spawns held; a durable host may outlive us, so keep its launch files.
        if let Some(live) = Self::read_live_host_sessions() {
            crate::agent::copilot_auth::sweep_inactive(&live);
        }
        let stale = crate::agent::session_tmp::stale_for_daemon(&stored, &|id| closed.contains(id));
        if stale.is_empty() {
            return;
        }
        tracing::info!(count = stale.len(), "removing temporary folders of forgotten sessions");
        std::thread::spawn(move || crate::agent::session_tmp::remove_all(&stale));
    }

    /// Sets status; only [`Self::reopen`] leaves Closed. `session stop` closes while
    /// its turn, asks and agent start still end, each having read it open: check and
    /// write share one lock, or a stopped chat lists ready (ergo-walk2, 2026-10-25).
    ///
    /// Never Waiting ([`NotWaiting`]): only [`Self::set_waiting`] sets it, with a reason.
    pub(super) fn set_status(&self, session: &Session, status: NotWaiting) {
        self.write_status(session, status.into(), None, None);
    }

    /// The only way into Waiting; `reason` is `waitingOn` absent an open ask.
    pub(super) fn set_waiting(&self, session: &Session, reason: WaitReason) {
        self.write_status(session, SessionStatus::Waiting, Some(reason), None);
    }

    #[cfg(test)]
    pub(crate) fn test_reopen(&self, id: &str) -> bool {
        let Ok(session) = self.resolve(id) else { return false };
        let stops = session.stops.load(Ordering::SeqCst);
        self.reopen(&session, stops)
    }

    /// Reopens Closed as Idle (logged `reopened`) if not stopped since `stops`
    /// ([`Session::stops`] at request); else false.
    pub(super) fn reopen(&self, session: &Session, stops: u64) -> bool {
        // A chat being deleted stays closed (`Session::purging`).
        if session.purging.load(Ordering::SeqCst) {
            return false;
        }
        let reopened = self.write_status(session, SessionStatus::Idle, None, Some(stops));
        if reopened {
            self.append(session, "mux", "reopened", json!({}));
        }
        reopened
    }

    /// `reopen`: stop count checked under the meta lock (`kill` closes after counting).
    /// `reason`: Waiting's only.
    fn write_status(
        &self,
        session: &Session,
        status: SessionStatus,
        reason: Option<WaitReason>,
        reopen: Option<u64>,
    ) -> bool {
        debug_assert_eq!(status == SessionStatus::Waiting, reason.is_some());
        // From before the status is set to after it is logged.
        session.status_writes.fetch_add(1, Ordering::SeqCst);
        struct Done<'a>(&'a AtomicU64);
        impl Drop for Done<'_> {
            fn drop(&mut self) {
                self.0.fetch_sub(1, Ordering::SeqCst);
            }
        }
        let _done = Done(&session.status_writes);
        let (was, link) = {
            let mut m = session.meta.lock().unwrap();
            let was = m.status;
            let reopens = reopen.is_some_and(|stops| session.stops.load(Ordering::SeqCst) == stops);
            if (was == SessionStatus::Closed && status != SessionStatus::Closed && !reopens)
                || (reopen.is_some() && was != SessionStatus::Closed)
            {
                return false;
            }
            m.status = status;
            // Same lock: no Waiting without reason.
            *session.wait_reason.lock().unwrap_or_else(|e| e.into_inner()) = reason;
            if was != status {
                session.status_changes.fetch_add(1, Ordering::SeqCst);
            }
            // Only a change dates the chat, else daily stops block retention
            // (`retention.rs`) and reorder lists.
            if was != status {
                m.updated_at = now_ms();
            }
            // Same lock: status writes and index agree (leaf lock, `subsessions.rs`).
            if let Some(link) = &m.subsession {
                self.subsessions.note_status(&link.started_by, &session.id, status);
            }
            (was, m.subsession.clone())
        };
        self.update_live_session_index(session);
        if was != status {
            // Its inbound loop parks once the chat closes, and a reopen starts it again.
            session.closed.send_replace(status == SessionStatus::Closed);
            // Invalidate both ways across Closed (reopen before `reopened` too), so a
            // build that saw the old partition can't publish.
            if was == SessionStatus::Closed || status == SessionStatus::Closed {
                self.chat_activity_cache.invalidate();
            }
            if let Some(link) = &link {
                self.subsession_status(&session.id, link, was, status);
            }
            session.mark_waiting(status == SessionStatus::Waiting);
            self.append(session, "mux", "status", json!({"status": status.to_string()}));
            self.save_meta(session);
            self.care_status(status);
            self.lock_bridge_wake();
            // Child turns change parent's work.
            self.refresh_parent_work_below(session);
            // Child waiting changes parent's asks.
            self.refresh_parent_asks_below(session);
            if status == SessionStatus::Closed {
                self.retention_wake();
                self.lifecycle_wake();
            }
        }
        true
    }

    pub fn events(&self, id: &str, after: u64, limit: usize) -> Result<Vec<EventRecord>> {
        self.warm_chat_id(id);
        self.store.events(id, after, limit)
    }

    /// Visits records past `after` until `visit` is false, stopping at `last_seq` read
    /// first: no line ahead of its journal record (R-DURABILITY S2c). Sessionless: to end.
    pub fn scan_events(
        &self,
        id: &str,
        after: u64,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        // An evicted chat comes back first (`evict.rs`): its log may be cold-archived.
        let live = self.session_get(id);
        let Some(session) = live else {
            return self.store.scan(id, after, visit);
        };
        // Cold-archived log returns first.
        self.warm_chat(&session);
        // After a hard stop the log can lead saved `lastSeq` until loaded (`load_logs`)
        // or appended: count the tail first. Caught-up chats take no lock.
        self.catch_up_tail(&session);
        let last = session.read_meta(|m| m.last_seq);
        #[cfg(test)]
        log_load::catch_up_note(&log_load::NOTE_BEFORE_REPLAY_SCAN, "scans the log");
        self.store.scan(id, after, &mut |record| record.seq <= last && visit(record))
    }

    /// Replay start for `id`'s newest `n` records, up to [`Self::scan_events`]'s
    /// `last_seq`. Reads `n` line heads from the end, whatever the log length.
    pub fn newest_window(&self, id: &str, n: u64) -> Result<crate::store::NewestWindow> {
        let live = self.session_get(id);
        let Some(session) = live else { return self.store.newest_window(id, u64::MAX, n) };
        self.warm_chat(&session);
        self.catch_up_tail(&session);
        let last = session.read_meta(|m| m.last_seq);
        self.store.newest_window(id, last.saturating_add(1), n)
    }

    /// Counts the tail past saved `lastSeq` once ([`Self::catch_up`]) so cursor checks
    /// (`_acpmux/events`) don't refuse logged records (`cursor_future`). No lock once done.
    pub(crate) fn catch_up_tail(&self, session: &Session) {
        if !session.caught_up.load(Ordering::SeqCst) {
            self.catch_up(session);
        }
    }

    pub fn session_dir(&self, id: &str) -> Option<PathBuf> {
        self.store.session_dir(id)
    }
}

pub(crate) use crate::protocol::merge_mux_meta;

/// Ends the startup log load (`Hub::load_logs`) even on panic: the daemon answers
/// from what loaded (disk untouched, reread next start) and logs it, not hang.
struct LogsReady<'a>(&'a tokio::sync::watch::Sender<bool>);

impl Drop for LogsReady<'_> {
    fn drop(&mut self) {
        if std::thread::panicking() {
            tracing::error!(
                "reading the chat logs panicked; chats answer from the session list without \
                 the rest of the load (queues, cut-off turns, log tails)"
            );
        }
        self.0.send_replace(true);
    }
}
