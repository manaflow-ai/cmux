//! Native remote runtime for cmux-tui.

// A Windows host build serves the link and mux control only: the Unix-only services (terminal
// bytes, the acpmux bridge, process groups) leave their helpers unused there.
#![cfg_attr(windows, allow(dead_code, unused_imports, unused_mut))]

pub mod acpmux_bridge;
#[cfg(unix)]
pub mod admin;
pub mod bridge;
pub mod client;
pub mod connection;
pub mod crypto;
pub mod daemon;
pub mod first_dial;
pub mod grant;
pub mod http;
pub mod identity;
pub mod link;
pub mod link_ports;
mod link_probe;
#[cfg(windows)]
pub mod local_socket_windows;
#[cfg(all(test, unix))]
mod lock_keeper_tests;
pub mod log_lines;
pub mod network_watch;
mod route_source;
pub use mux_client::MuxLineClient;
mod mux_carrier_role;
mod mux_client;
mod mux_codec;
mod mux_input;
mod mux_lanes;
mod mux_resume_order;
pub mod observability;
mod owner_lock;
mod per_lane;
pub mod phase_timing;
mod port_holder;
pub mod provider;
pub mod resume_hold;
pub mod resume_pipe;
pub mod secret_file;
pub mod secure_directory;
pub mod service;
mod service_window;
pub mod services;
pub mod session;
mod session_close_notice;
mod ssh_args;
pub mod switch_duplicate;
mod tunnel_pacing;
pub mod tunnel_resume;
pub use ssh_artifacts::{
    LinuxPin, PinnedPayload, SSH_PAYLOAD_DOWNLOAD_CAPABILITY,
    SSH_PAYLOAD_MACOS_FROM_CLIENT_CAPABILITY, pinned_linux_payload, pinned_linux_pin,
};
mod ssh_artifacts;
pub mod ssh_bootstrap;
pub mod ssh_control;
mod ssh_payload_proxy;
#[cfg(unix)]
pub mod unix_socket;
pub mod update_need;
#[cfg(all(feature = "wireguard-transport", unix))]
pub mod wireguard_hub;
#[cfg(all(feature = "wireguard-transport", unix))]
pub mod wireguard_hub_control;
pub mod workspace;
