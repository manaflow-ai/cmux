//! OS-facing primitives of the cmux-tui daemon, below cmux-tui-core: paths,
//! users and peers ([`platform`]), the terminal-host executable (`host_exe`),
//! process identity and resource sampling (`process_resources`), the Unix
//! process scope, the Windows process queries, and file birth times
//! (`file_birth`). cmux-tui-core re-exports each module at its old path
//! (`cmux_tui_core::platform`, ...). `ended_children` says if this process
//! keeps the process ids of its ended children.
//!
//! With `--no-default-features`, only pure-std path helpers
//! ([`platform::home_dir`], [`platform::workspace_state_dir`]) are compiled.
//! Enable `process-start` for single-pid start sampling
//! (`process_resources::process_start`) or `full` (default) for the full
//! platform stack.

#[cfg(feature = "full")]
pub mod browser_host_socket;
#[cfg(feature = "full")]
pub mod codex_config_lock;
#[cfg(all(target_os = "linux", feature = "full", any(test, feature = "test-support")))]
mod cut_name_child;
#[cfg(feature = "full")]
pub mod ended_children;
#[cfg(feature = "full")]
pub mod file_birth;
#[cfg(all(unix, feature = "full"))]
pub mod host_exe;
#[cfg(feature = "full")]
mod kinfo_proc;
#[cfg(feature = "full")]
pub mod malloc_arenas;
#[cfg(feature = "full")]
pub mod malloc_quiet_trim;
#[cfg(feature = "full")]
pub mod malloc_space;
#[cfg(feature = "full")]
pub mod platform;
#[cfg(not(feature = "full"))]
pub mod platform {
    //! Pure-std OS path helpers (`home_dir`, `workspace_state_dir`).

    mod paths;

    pub use paths::{home_dir, workspace_state_dir};
}
#[cfg(all(unix, feature = "full"))]
pub mod process_identity;
#[cfg(feature = "full")]
pub mod process_resources;
#[cfg(all(feature = "process-start", not(feature = "full")))]
pub mod process_resources {
    //! Single-pid start sampling (`ProcessStart`, `process_start`).

    mod start;

    pub use start::{ProcStat, ProcessStart, parse_proc_stat, process_start, stat_line};
}
#[cfg(all(unix, feature = "full", any(test, feature = "test-support")))]
mod read_wait;
#[cfg(all(unix, feature = "full"))]
pub mod unix_process_scope;
#[cfg(all(windows, feature = "full"))]
mod windows_processes;
#[cfg(feature = "full")]
pub mod write_budget;

#[cfg(all(target_os = "linux", feature = "full", any(test, feature = "test-support")))]
pub use cut_name_child::CutNameChild;
#[cfg(all(unix, feature = "full", any(test, feature = "test-support")))]
pub use read_wait::{ReadWait, read_timeout_or_ended};

#[cfg(test)]
mod feature_gate_tests {
    #[test]
    fn heavy_deps_are_gated_behind_optional_features() {
        let manifest = include_str!("../Cargo.toml");
        let deps =
            manifest.split_once("[dependencies]").expect("Cargo.toml missing [dependencies]").1;
        for dep in [
            "cmux-link",
            "cmux-process",
            "cmux-pty",
            "cmux-unix-socket",
            "libc",
            "serde_json",
            "sha2",
            "url",
            "getrandom",
            "cmux-sdk",
            "uds_windows",
            "windows-sys",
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
