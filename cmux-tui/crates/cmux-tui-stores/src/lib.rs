//! Conversations SQLite store, WAL durability, store schemas, session
//! guard/reset, live-auto save router, presentation icon validation, and leaf
//! daemon primitives extracted from `cmux-tui-core`.
//!
//! Zero dependency on `cmux-tui-core`, `cmux-tui-apps`, `cmux-tui-git`,
//! `cmux-tui-hosts`, or `ghostty-vt`/Zig, enabling parallel Rust workspace
//! compilation and fast standalone unit testing.

#[allow(unused_imports)]
use cmux_tui_cloud_conversations as cloud_conversations;
#[allow(unused_imports)]
use cmux_tui_platform::platform;
#[allow(unused_imports)]
use cmux_tui_remote_access::remote_relay_state;
#[allow(unused_imports)]
use cmux_tui_util::{debug_spans, panic_free};

pub mod access_request_store;
#[cfg(unix)]
pub mod agent_transfer_state;
pub mod conversation_drafts;
pub mod conversation_inbox_once;
pub mod conversation_live;
pub mod conversation_search;
pub mod conversation_store;
pub mod helper_control;
#[cfg(unix)]
pub mod host_reaper;
pub mod journal_plugin;
pub mod json_bytes;
pub mod live_auto;
pub mod page_files;
pub mod presentation_icon;
#[cfg(unix)]
pub mod pty_write;
pub mod relaunch_agent_launch;
pub mod resume_ring;
pub mod segment_codec;
pub mod session_guard;
pub mod session_reset;
pub mod session_state_import;
pub mod sqlite_open;
pub mod store_schemas;
pub mod wal_durability;
pub mod walk_counters;
pub mod window_record_parts;
pub mod worker_admission;
pub mod workspace_checklist_store;

pub use sqlite_open::{AGENT_HOOK_PRODUCER_ID, SHELL_PRODUCER_ID};
