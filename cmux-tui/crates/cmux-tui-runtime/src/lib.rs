//! Resource protocol, layout geometry, terminal host OS/process/signal
//! runtime, daemon lifecycle packs/runs/shutdown, and pure mux/state/server
//! leaf helpers extracted from `cmux-tui-core`.
//!
//! Zero dependency on `cmux-tui-core` or `ghostty-vt`/Zig, enabling parallel
//! Rust workspace compilation and fast standalone unit testing.

#[allow(unused_imports)]
use cmux_terminal_host_protocol::{net_keepalive, terminal_host, terminal_host_protocol};
#[allow(unused_imports)]
use cmux_tui_cloud_conversations as cloud_conversations;
#[allow(unused_imports)]
use cmux_tui_hosts::{daemon_env, language_packs, launch_credential, release, terminal_loss_cause};
#[allow(unused_imports)]
use cmux_tui_platform::{host_exe, platform, process_identity, process_resources};
#[allow(unused_imports)]
use cmux_tui_stores::{json_bytes, pty_write};
#[allow(unused_imports)]
use cmux_tui_util::{backoff, debug_spans, panic_free, retry, sort};

pub type SurfaceId = u64;
pub type PaneId = u64;
pub type SplitId = u64;
pub type ScreenId = u64;
pub type WorkspaceId = u64;
pub use layout_columns::ViewportColumn;
pub use layout_tree::{Node, SplitDir, StackPanes};

pub mod agent_failure_code;
pub mod agent_notification_delivery;
pub mod deadline_fanout;
pub mod layout;
pub mod layout_columns;
pub mod layout_rows;
pub mod layout_tree;
pub mod notification_level;
pub mod notification_types;
pub mod provider_authority;
#[cfg(target_os = "linux")]
pub mod quiet_watch;

pub mod browser_provider;
pub mod client_public_id;
pub mod origin_claim;
mod packed_catalogs;
pub mod page_router_table;
pub mod provider_management;
pub mod resource;
pub mod resource_router_owner;
#[cfg(unix)]
pub mod shell_runs;
#[cfg(unix)]
pub mod tool_packs;
pub mod window_record_parts;
pub mod registry_leaf;
pub mod server_leaf;
pub mod tab_place_model;
pub mod terminal_host_shared;
pub mod terminal_host_sys;
#[cfg(unix)]
pub mod terminal_host_unix;
pub mod actor;
pub mod agent_messages;
pub mod terminal_exit_waiters;
pub mod catalog_validation;
pub mod diff_comments_model;
pub mod resource_wait_wake;
pub mod stream_progress;
pub mod resource_selector_types;

#[cfg(all(test, unix))]
mod fork_tests;
