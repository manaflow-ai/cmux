//! Small primitives of the cmux-tui daemon that hold no daemon state: accept
//! retry backoff ([`backoff`]), retrying transient failures for the person
//! ([`retry`]), stream interruption ([`stream_interrupt`]),
//! terminal-create debug spans ([`debug_spans`]), short ids, this machine's
//! name, the respawn marker text, the few settings-file keys the daemon
//! reads (`user_settings`), and a mutex-guarded value whose readers load a
//! published copy without the lock ([`published`]). cmux-tui-core re-exports
//! each module at its old path (`crate::backoff`, ...).

/// The OS paths `user_settings` reads (`crate::platform::home_dir`).
#[cfg(feature = "user-settings")]
use cmux_tui_platform::platform;

pub mod backoff;
pub mod debug_spans;
pub mod machine_name;
pub mod panic_free;
pub mod published;
pub mod retry;
pub mod short_id;
pub mod sort;
pub mod stream_interrupt;
pub mod terminal_respawn_text;
#[cfg(feature = "user-settings")]
pub mod user_settings;

#[cfg(test)]
mod feature_gate_tests {
    #[test]
    fn heavy_deps_are_gated_behind_optional_features() {
        let manifest = include_str!("../Cargo.toml");
        let deps =
            manifest.split_once("[dependencies]").expect("Cargo.toml missing [dependencies]").1;
        for dep in ["rusqlite", "cmux-config", "cmux-json", "cmux-tui-platform"] {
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
