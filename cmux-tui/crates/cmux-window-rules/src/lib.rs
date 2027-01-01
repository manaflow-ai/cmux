//! The rules of the cmux NEXT window handlers, in Rust so the macOS app keeps
//! only the platform work (Leo, 2026-11-06: "ok we need to go all hands on
//! deck here. don't just do baby steps. we can just... do it"). Pure: no I/O.
//! The app reads the facts (its tab models, the settings, the daemon's
//! answers), asks here, and acts on the answer: the dialog, the toast, the
//! daemon command. Served to the app over the app FFI's JSON channel
//! (`cmux-layout-reducer-ffi`, ops `window_*`).
//!
//! Each module's summary is its own first doc line (see the crate index); add none here.

pub mod appearance;
pub mod auto_namer;
pub mod banner;
pub mod browser;
pub mod chat;
pub mod close;
pub mod close_key;
pub mod closed;
pub mod cloud_pairing;
pub mod crash_report;
pub mod desktop_announce;
pub mod desktop_attention;
pub mod desktop_bursts;
pub mod desktop_center;
pub mod editors;
pub mod empty_workspace;
pub mod external_open;
pub mod files;
pub mod handlers_agentmisc;
pub mod handlers_close;
pub mod handlers_verbs;
pub mod history;
pub mod keybind_route;
pub mod launch;
pub mod launch_recovery;
pub mod naming;
pub mod notification_keys;
pub mod notification_notices;
pub mod notification_policy;
pub mod notification_rings;
pub mod notification_routing;
pub mod notification_settings;
pub mod notifications;
pub mod notifications_panel;
pub mod onboarding;
pub mod onboarding_classic;
pub mod onboarding_first_run;
pub mod onboarding_steps;
pub mod remote;
pub mod restore;
pub mod right_column;
pub mod run_banner;
pub mod screen_share;
pub mod server;
pub mod sidebar_doc_drag;
pub mod sidebar_group_drag;
pub mod sidebar_list_drag;
pub mod status_alerts;
pub mod subagent_panes;
pub mod tab_drag_session;
pub mod tab_strip_drag;
pub mod tabs;
pub mod targets;
pub mod update_idle;
pub mod walk_split;
pub mod workspace_blueprint;
pub mod workspaces;
