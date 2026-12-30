//! chatmux machine relay — the outbound-only pairing/auth/trust wrapper a
//! chatmux target machine or sandbox runs to stay reachable. Rust port of
//! the npm `cmux-relay` CLI (chatmux `packages/relay`); the npm distribution
//! name stays `cmux-relay`. See README.md for the port plan and the
//! vendored-protocol regeneration step.

#[cfg(feature = "full")]
pub mod actions;
#[cfg(feature = "full")]
pub mod autostart;
pub mod cli;
#[cfg(feature = "full")]
pub mod config;
#[cfg(feature = "full")]
pub mod control;
#[cfg(feature = "full")]
mod display;
#[cfg(feature = "full")]
pub mod enrollment;
pub mod error;
pub mod fingerprint;
#[cfg(feature = "full")]
pub mod journal_forwarder;
#[cfg(all(unix, feature = "full"))]
mod journal_watch;
#[cfg(feature = "full")]
pub mod pairing;
#[cfg(feature = "full")]
mod perf_util;
#[cfg(feature = "full")]
mod preview_access;
#[cfg(feature = "full")]
pub mod preview_proxy;
#[cfg(feature = "full")]
pub mod prompt;
#[cfg(feature = "full")]
pub mod pty;
#[cfg(all(unix, feature = "full"))]
pub mod pty_deps;
pub mod relay_wire;
#[cfg(feature = "full")]
pub mod session;
#[cfg(feature = "full")]
mod session_liveness;
#[cfg(feature = "full")]
pub mod trust;
#[cfg(feature = "full")]
pub mod tunnel_terminal;
#[cfg(feature = "full")]
pub mod watch;
#[cfg(feature = "full")]
pub mod wire;
#[cfg(feature = "full")]
pub mod workspace;

#[cfg(all(test, feature = "full"))]
mod seeded_tests;

#[cfg(test)]
mod feature_gate_tests {
    #[test]
    fn lean_relay_modules_work_without_full_feature() {
        assert_eq!(crate::fingerprint::derive_cute_code("test-key"), "gecko-oriole-35");
        let parsed = crate::cli::parse_cli_args(["--help"]).unwrap();
        assert_eq!(parsed.command, Some(crate::cli::Command::Help));
        let err = crate::error::RelayError::fatal("bad flag");
        assert_eq!(err.message(), "bad flag");
        let _path: crate::relay_wire::WorkspacePath = "src/lib.rs".into();
    }
}
