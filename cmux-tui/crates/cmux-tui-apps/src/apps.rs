//! App supervisor (`apps-v1`, plans/cmux-next/app-platform.md section 13).
//!
//! Core supervisor, catalog, mirror, grants, storage, egress, hosts, servers,
//! store, widgets, providers, and terminal backend integration. The daemon
//! `Mux` adapters (`AppsSlot`, `routing`, `sidebar` Mux wrappers, `MuxCloud`)
//! live in `cmux-tui-core::apps` on top of this crate.

// The app host is a Unix process with an OS sandbox; other platforms
// advertise no `apps-v1` and answer `apps-*` with `apps.unavailable`.
#[cfg(unix)]
pub mod actions;
#[cfg(unix)]
pub mod activation;
#[cfg(unix)]
pub mod app_settings;
#[cfg(unix)]
pub mod budget;
#[cfg(unix)]
pub mod calls;
#[cfg(unix)]
pub mod cancel;
#[cfg(unix)]
pub mod catalog;
#[cfg(unix)]
pub mod chat_actions;
#[cfg(unix)]
pub mod chat_widgets;
#[cfg(unix)]
pub mod cli_commands;
#[cfg(unix)]
pub mod community;
#[cfg(unix)]
pub mod composer;
#[cfg(unix)]
pub mod deploy;
#[cfg(unix)]
pub mod egress;
pub mod envelope;
#[cfg(unix)]
pub mod git_install;
#[cfg(unix)]
pub mod git_source;
#[cfg(unix)]
pub mod git_updates;
#[cfg(unix)]
pub mod github_gateway;
#[cfg(unix)]
pub mod grants;
#[cfg(unix)]
pub mod update_offers;
#[cfg(unix)]
pub use update_offers::{CHECK_EVERY, FIRST_CHECK_AFTER};
#[cfg(unix)]
pub mod host;
#[cfg(unix)]
pub mod host_ops;
#[cfg(unix)]
pub mod hosts;
#[cfg(unix)]
pub mod http_cache;
#[cfg(unix)]
pub mod load_trial;
#[cfg(unix)]
pub mod local_reload;
#[cfg(unix)]
pub mod locale;
#[cfg(unix)]
pub mod signals_cache;

/// The person's locale as a BCP-47 tag (`ja-JP`), read once (`locale::current`): the language of Home's
/// preview words (`server::conversations`).
#[cfg(unix)]
pub fn person_locale() -> &'static str {
    locale::current()
}

#[cfg(unix)]
pub mod mcp_tools;
#[cfg(unix)]
pub mod meters;
#[cfg(unix)]
pub mod mirror;
#[cfg(unix)]
pub mod open_tokens;
#[cfg(unix)]
pub mod openers;
#[cfg(unix)]
pub mod overlay;
#[cfg(unix)]
// The `render: web` page bridge: `page_calls` runs each page's calls through it
// (`allowed_ops` and the rate-limited count are read only by tests).
#[cfg_attr(not(test), allow(dead_code))]
pub mod page_bridge;
#[cfg(unix)]
pub mod page_calls;
#[cfg(unix)]
pub mod page_keys;
#[cfg(unix)]
pub mod pane_flow;
#[cfg(unix)]
pub mod provider;
#[cfg(unix)]
pub mod relay;
#[cfg(unix)]
pub mod rollback;
#[cfg(unix)]
pub mod runs;
#[cfg(unix)]
pub mod safe_mode;
#[cfg(unix)]
pub mod safe_mode_bisect;
#[cfg(unix)]
pub mod scene_nodes;
#[cfg(unix)]
pub mod server_external;
#[cfg(unix)]
pub mod server_tmp;
#[cfg(unix)]
pub mod servers;
#[cfg(unix)]
pub mod serves;
#[cfg(unix)]
pub mod sidebar;
#[cfg(unix)]
pub mod signal_sources;
#[cfg(unix)]
pub mod status_items;
#[cfg(unix)]
pub mod storage;
#[cfg(unix)]
pub mod store;
#[cfg(unix)]
pub mod store_panels;
#[cfg(unix)]
pub mod store_sections;
#[cfg(unix)]
pub mod store_trust;
#[cfg(unix)]
pub mod streams;
#[cfg(unix)]
pub use streams::AppStreamSink;
#[cfg(unix)]
pub mod subscriptions;
#[cfg(unix)]
pub mod supervisor;
#[cfg(unix)]
pub mod supervisor_signals;
#[cfg(all(test, unix))]
mod supervisor_tests;
#[cfg(unix)]
pub mod synced;
#[cfg(unix)]
pub mod system_calendar;
#[cfg(unix)]
pub mod terminal_backends;
#[cfg(unix)]
pub mod terminal_links;
#[cfg(unix)]
pub mod terminal_ops;
#[cfg(unix)]
pub mod timer;
#[cfg(unix)]
pub mod toolbar;
#[cfg(unix)]
pub mod view_state;
#[cfg(unix)]
pub mod widgets;

/// Lowercase hex encoding for `bytes` using a stack LUT (no per-byte `format!`).
#[cfg(unix)]
pub(crate) fn hex_lower(bytes: &[u8]) -> String {
    hex_lower_prefixed("", bytes)
}

/// `<prefix><lowercase hex>` in a single pre-sized allocation.
#[cfg(unix)]
pub(crate) fn hex_lower_prefixed(prefix: &str, bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(prefix.len() + bytes.len() * 2);
    out.push_str(prefix);
    for &b in bytes {
        let hi = HEX.get(usize::from(b >> 4)).copied().unwrap_or(b'0');
        let lo = HEX.get(usize::from(b & 0x0f)).copied().unwrap_or(b'0');
        out.push(char::from(hi));
        out.push(char::from(lo));
    }
    out
}

/// Called after an app server starts or stops (the owner's keepers watch,
/// server/owner_keepers.rs).
pub type ServerObservers = std::sync::Arc<std::sync::Mutex<Vec<Box<dyn Fn() + Send + Sync>>>>;

#[cfg(unix)]
pub use chat_actions::{ChatActionRequest, ChatMessage};
#[cfg(unix)]
pub use git_install::store_op_fetches;
#[cfg(unix)]
pub use mirror::{HiddenAccess, Origin, SetOp};
#[cfg(unix)]
pub use provider::{ProviderClaim, admit_origin, hosting_app_connection};
#[cfg(unix)]
pub use runs::{Caller, RunRequest};
#[cfg(unix)]
pub use safe_mode_bisect::bisect_step_runs_extensions;
#[cfg(unix)]
pub use store::store_op_mutates;
#[cfg(unix)]
pub use subscriptions::{AGENT_INVENTORY_INVALIDATION_CAPABILITY, PROVIDER_CHANGED_CAPABILITY};
#[cfg(unix)]
pub use supervisor::{ApiError, Supervisor};
