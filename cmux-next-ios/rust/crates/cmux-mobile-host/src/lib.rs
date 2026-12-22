//! cmux-mobile-host: the Mac side of cmux-next-ios links (cmux-next-ios/PROTOCOL.md).
//!
//! Registers the Mac with the backend, holds the signaling socket, admits
//! dials from the owner's own phones, answers WebRTC offers and WireGuard
//! handshakes, and serves link channels: `echo`, `daemon` (the cmux-tui
//! session socket: a phone with this Mac's own rights, a machine peer through
//! an allowlist), `chief` (the Chief's conversation owner), `acpmux`, `file`, `upload` and
//! `browser` (a streamed Mac browser tab, `browser.rs`) and `localhost` (a
//! phone's native browser tab reaching a port on this Mac's loopback). Beside a WireGuard
//! link the phone may open a WebRTC media session for browser video
//! (`media_session.rs`).

pub mod acpmux_framing;
pub mod acpmux_lean;
pub mod acpmux_list_follow;
pub mod acpmux_policy;
pub mod acpmux_row_pace;
pub mod activity;
pub mod appearance;
pub mod auth;
pub mod bandwidth;
pub mod browser;
pub mod browser_guard;
pub mod browser_policy;
pub mod browser_track;
pub mod chat_traffic;
pub mod chief_answers;
pub mod chief_place;
pub mod chief_policy;
pub(crate) mod cloud_acp;
pub mod config;
pub mod control;
pub(crate) mod creation_log;
pub mod daemon_ready;
pub mod file_range;
pub mod folders;
pub mod host;
mod lane_buffer;
pub(crate) mod lane_guard;
pub mod lane_mark;
pub mod link_board;
pub mod link_deflate;
pub mod link_socket;
pub mod list_first;
pub mod localhost;
pub mod machine;
pub mod machine_policy;
pub mod mailbox;
pub mod mailbox_apply;
pub mod media_session;
pub mod needs_you;
pub mod netwatch;
pub mod notify;
pub mod notify_content;
pub mod notify_redact;
#[cfg(test)]
mod notify_secfix_tests;
pub mod notify_terminal;
mod notify_waiting;
pub mod pairing;
pub mod passkey;
pub mod path_probe;
pub mod peer;
pub mod policy;
pub mod push_keys;
pub mod seal;
pub mod sealed_notify;
pub mod services;
pub mod site_data;
pub mod size_release;
pub mod standby;
pub mod standby_helper;
pub mod standby_setup;
pub mod surface;
pub mod surface_input;
pub mod tab_folders;
pub mod timeline;
pub mod traffic;
pub mod upload;
mod upload_resume;

mod side_completion;
mod workspace_cache;
