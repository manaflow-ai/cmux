//! cmux server and VM software, I/O (plans/cmux-next/server.md 4, 5, 7.4,
//! 8, 9, 13). The pure crate `cmux-server-core` holds every plan and
//! renderer (paths, units, SQL, config files, manifest checks, health
//! rules); this crate applies them to the machine.
//!
//! Modules:
//! - `store` (`full`): verified manifest apply into `store/<sha256>/`,
//!   profiles, the atomic `current` flip, rollback and GC.
//! - `service` (`full`): systemd and launchd registration.
//! - `pg` (`full`): the Postgres cluster, per-app roles, WAL archive, backups.
//! - `health` (`full`): probes, the reducer driver and the logind inhibitors.
//! - `cli` (`full`): the `cmux server …` verbs (`cli::run`), also the
//!   standalone `cmux-server` binary.
//! - `cloud_http` (`host-support`): JSON POST for the Cloud machine agent
//!   (bind, auth, ops).
//! - `exec` (`full`): the one re-exec into a newer staged `cmux` (decision SV-R2).
//! - `pairing` (`pairing-identity` for `EnrolledIdentity`, `full` for the
//!   network enrollment flow): human-approved enrollment, private identity
//!   and resumable wait.
//!
//! Synchronous entrypoints run off the caller's async executor. reqwest's blocking client (package
//! downloads) runs a private one on its own thread. Cloud HTTP and pairing own
//! current-thread runtimes for their deadline-bound network waits. Nothing polls.
//! Health exposes a one-shot deadline, services start through the service
//! manager, and `pg_ctl -w` waits on Postgres's own readiness.

#[cfg(feature = "full")]
pub mod access;
pub mod acl;
#[cfg(feature = "full")]
pub mod cli;
#[cfg(feature = "host-support")]
pub mod cloud_http;
pub mod config;
#[cfg(feature = "host-support")]
pub mod deadline;
pub mod error;
#[cfg(feature = "full")]
pub mod exec;
pub mod fsx;
#[cfg(feature = "full")]
pub mod health;
pub mod host;
#[cfg(feature = "full")]
pub mod keys;
#[cfg(feature = "full")]
pub mod pairing;
#[cfg(all(feature = "pairing-identity", not(feature = "full")))]
pub mod pairing {
    //! Enrollment identity reader (`EnrolledIdentity`) without pairing network/WebSocket deps.

    mod credentials;
    mod identity;
    mod native;
    mod origin;
    mod protect;

    pub use credentials::EnrolledIdentity;
    pub use origin::api_origin;
}
#[cfg(feature = "full")]
pub mod pg;
#[cfg(feature = "full")]
pub mod process;
#[cfg(feature = "full")]
pub mod service;
#[cfg(feature = "full")]
pub mod store;
pub mod sys;
#[cfg(feature = "host-support")]
#[cfg(any(feature = "host-support", feature = "full"))]
pub(crate) mod url_check;

pub use error::{Error, ExitKind, Result};

#[cfg(test)]
mod feature_gate_tests {
    #[test]
    fn heavy_deps_are_gated_behind_optional_features() {
        let manifest = include_str!("../Cargo.toml");
        let deps =
            manifest.split_once("[dependencies]").expect("Cargo.toml missing [dependencies]").1;
        for dep in [
            "cmux-egress",
            "cmux-signed-envelope",
            "flate2",
            "futures-util",
            "reqwest",
            "rustls",
            "tar",
            "tokio",
            "tokio-tungstenite",
            "x25519-dalek",
        ] {
            let needle = format!("\"dep:{dep}\"");
            assert!(manifest.contains(&needle), "Cargo.toml must gate {dep} via {needle}");
            let dep_line = deps
                .lines()
                .find(|line| line.trim().starts_with(&format!("{dep} =")))
                .unwrap_or_else(|| panic!("Cargo.toml missing {dep}"));
            assert!(
                dep_line.contains("optional = true"),
                "Cargo.toml {dep} must be optional = true so lean callers skip it: {dep_line}"
            );
        }
    }
}
