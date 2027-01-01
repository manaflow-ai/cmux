//! Native remote runtime for cmux-tui.

pub mod acpmux_bridge;
#[cfg(unix)]
pub mod admin;
pub mod bridge;
#[cfg(feature = "workspace")]
pub mod client;
pub mod connection;
pub mod crypto;
pub mod daemon;
pub mod first_dial;
pub mod grant;
#[cfg(feature = "workspace")]
pub mod http;
pub mod identity;
pub mod link;
#[cfg(feature = "workspace")]
pub mod link_ports;
#[cfg(all(test, unix, feature = "ssh-artifacts"))]
mod lock_keeper_tests;
pub mod network_watch;
mod route_source;
pub use mux_client::MuxLineClient;
#[cfg(feature = "workspace")]
mod mux_carrier_role;
mod mux_client;
mod mux_codec;
mod mux_input;
mod mux_lanes;
mod mux_resume_order;
pub mod observability;
mod owner_lock;
mod per_lane;
mod person_acts;
pub mod phase_timing;
#[cfg(feature = "direct-ws-server")]
mod port_holder;
pub mod provider;
pub mod resume_hold;
pub mod resume_pipe;
pub mod secret_file;
pub mod secure_directory;
pub mod service;
#[cfg(feature = "workspace")]
pub mod services;
pub mod session;
mod ssh_args;
pub mod switch_duplicate;
#[cfg(feature = "ssh-artifacts")]
pub use ssh_artifacts::{
    LinuxPin, PinnedPayload, SSH_PAYLOAD_DOWNLOAD_CAPABILITY,
    SSH_PAYLOAD_MACOS_FROM_CLIENT_CAPABILITY, pinned_linux_payload, pinned_linux_pin,
};
#[cfg(feature = "ssh-artifacts")]
mod ssh_artifacts;
#[cfg(feature = "ssh-artifacts")]
pub mod ssh_bootstrap;
pub mod ssh_control;
#[cfg(feature = "ssh-artifacts")]
mod ssh_payload_proxy;
#[cfg(unix)]
pub mod unix_socket;
pub mod update_need;
#[cfg(all(feature = "wireguard-transport", unix))]
pub mod wireguard_hub;
#[cfg(all(feature = "wireguard-transport", unix))]
pub mod wireguard_hub_control;
#[cfg(feature = "workspace")]
pub mod workspace;

#[cfg(test)]
mod feature_gate_tests {
    #[test]
    fn snapshot_resume_flag_parses_without_workspace_feature() {
        assert_eq!(crate::mux_resume_order::SNAPSHOT_RESUME_ENV, "CMUX_REMOTE_SNAPSHOT_RESUME");
        assert!(crate::mux_resume_order::snapshot_resume_enabled(None));
        assert!(crate::mux_resume_order::snapshot_resume_enabled(Some("1")));
        assert!(!crate::mux_resume_order::snapshot_resume_enabled(Some("0")));
        assert!(!crate::mux_resume_order::snapshot_resume_enabled(Some("off")));
        assert!(!crate::mux_resume_order::snapshot_resume_enabled(Some("FALSE")));
    }

    #[cfg(feature = "workspace")]
    #[test]
    fn workspace_feature_reexports_snapshot_resume_env() {
        assert_eq!(
            crate::client::SNAPSHOT_RESUME_ENV,
            crate::mux_resume_order::SNAPSHOT_RESUME_ENV
        );
    }

    #[cfg(feature = "ssh-artifacts")]
    #[test]
    fn ssh_artifacts_feature_reexports_capabilities() {
        assert!(!crate::SSH_PAYLOAD_DOWNLOAD_CAPABILITY.is_empty());
        assert!(!crate::SSH_PAYLOAD_MACOS_FROM_CLIENT_CAPABILITY.is_empty());
    }

    #[test]
    fn direct_ws_options_available_without_direct_ws_server_feature() {
        let opts = crate::daemon::DirectWebSocketOptions::new(false, true);
        assert!(!opts.allow_insecure_non_loopback);
        assert!(opts.trusted_carrier);
    }

    #[cfg(feature = "direct-ws-server")]
    #[test]
    fn direct_ws_server_feature_exposes_listener_api() {
        let _fn_ptr: fn(
            std::sync::Arc<crate::daemon::RemoteDaemon>,
            std::net::SocketAddr,
            usize,
            bool,
        ) -> _ = crate::daemon::serve_direct_websocket;
    }
}

pub(crate) use cmux_deadline::{timeout, timeout_at};
