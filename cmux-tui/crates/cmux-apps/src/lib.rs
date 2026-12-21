//! `cmux app publish|versions|rollback|ls`: an app from a Cloud preview, as numbered versions
//! (cmuxterm-hq RFD 0003, "Publish (tier 2, V2)" and "Platform contract (first slice)").
//!
//! A publish infers the command from the process on a port, pins the source to a commit, stages
//! `git archive` of it under `~/.cmux/apps/<slug>/v<n>/`, starts it detached on a free `PORT`,
//! probes `GET /`, and only then asks the platform to move the app's `live` version. A failed
//! probe records the version as failed with its log tail and never reaches the platform.
//!
//! Every effect goes through a trait in [`io`] (files, git, processes, the clock, the local
//! probe, the platform's HTTP and the VM's credential), so the whole flow is tested with fakes;
//! `system` holds the real implementations, except HTTPS, which the CLI binary supplies.
//!
//! With `--no-default-features`, only [`slug`], [`infer`], [`io::Fs`], and `system::RealFs` are
//! compiled (skipping `png`, `base64`, `cmux-process`, `libc`, and `serde_json`).

mod fs;
#[cfg(unix)]
mod real_fs;

#[cfg(feature = "full")]
pub mod account;
#[cfg(feature = "full")]
pub mod cli;
#[cfg(feature = "full")]
pub mod frame;
pub mod infer;
#[cfg(feature = "full")]
pub mod io;
#[cfg(not(feature = "full"))]
pub mod io {
    //! Filesystem trait for lean listener inference (`Fs`).

    pub use crate::fs::Fs;
}
#[cfg(feature = "full")]
pub mod platform;
#[cfg(feature = "full")]
pub mod publish;
pub mod slug;
#[cfg(feature = "full")]
pub mod state;
#[cfg(all(unix, feature = "full"))]
pub mod system;
#[cfg(all(unix, not(feature = "full")))]
pub mod system {
    //! Real std-backed filesystem implementation (`RealFs`).

    pub use crate::real_fs::RealFs;
}

#[cfg(test)]
mod feature_gate_tests {
    #[test]
    fn heavy_deps_are_gated_behind_full_feature() {
        let manifest = include_str!("../Cargo.toml");
        let deps =
            manifest.split_once("[dependencies]").expect("Cargo.toml missing [dependencies]").1;
        for dep in ["base64", "cmux-process", "libc", "png", "serde_json"] {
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
