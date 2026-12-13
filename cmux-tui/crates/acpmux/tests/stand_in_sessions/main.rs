//! Stand-in acpmux integration tests for sessions, sends, prompts, uploads, chats, cancels, and
//! subsessions (`daemon_env::Process::stand_in()`).
//!
//! Split alongside `stand_in_harnesses`, `stand_in_remote`, and `stand_in_tests` so rustc can
//! compile and link the stand-in suite in parallel across four balanced binaries instead of one
//! single-crate bottleneck.

#[path = "../support/daemon_env.rs"]
mod daemon_env;
#[allow(dead_code)]
const HERMETIC: daemon_env::Process = daemon_env::Process::stand_in();

mod cancel_list_reply;
mod cancel_owner;
mod cancel_request;
mod chats_activity;
mod chats_open;
mod created_by;
mod document_prompt;
mod ephemeral_run;
mod file_put;
mod follower_once;
mod full_access_children;
mod generated_titles;
mod inbox_delivery_settles;
mod inherit_start;
mod media_read;
mod new_relay_cli;
mod one_command;
mod prefetch;
mod prompt_images;
mod prompt_local_video_links;
mod prompt_uploads;
mod prompt_uploads_large;
mod question_replies;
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
mod session_pool_warm_home_auth;
mod session_queue_cli;
mod session_resume_cli;
mod start_defaults;
mod start_priority;
mod stop_condition;
mod subsession_asks_below;
mod unseen_page_harness_notes;
mod upload_frames;
mod upload_resume;
