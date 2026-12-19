//! `cmux-config`: the owner of the settings file
//! (`~/.config/cmux/cmux-next.json`, in `~/.config/cmux-next/` on macOS;
//! "cmux.json" in the plans) inside the cmux daemon
//! (plans/cmux-next/settings-react.md sections 1-3 and 6).
//!
//! - [`app_ops`]: the Mac app's reads of the file as JSON ops (the app
//!   FFI's `cmux_settings_call`).
//! - [`language`]: the `app.language` setting's shipped locales and their
//!   fallbacks.
//! - [`schema`]: the settings schema exported from Swift, embedded, with
//!   write validation per kind.
//! - [`keybindings`]: keybindings.json (R59): entries with per-entry
//!   diagnostics and comment-preserving edits.
//! - [`jsonc`]: a comment-preserving JSONC parser and in-place editor.
//! - [`managed`], [`effective`]: MDM and team policy layers and the merge.
//! - [`migrations`]: settings written for another cmux, rewritten through
//!   the retired-keys table (renamed and removed keys).
//! - [`project_actions`]: a repository's `.cmux/actions.json`, found from a
//!   working directory and merged with the global `actions`.
//! - [`youtube`]: the `youtube:` background id and reading a pasted YouTube
//!   address into it.
//! - [`store`]: the pure reducer `apply(&State, Op)`; [`owner`]: the single
//!   writer with IO (atomic publish, cold-start cache); [`watch`]: kernel
//!   file events.

#[cfg(feature = "full")]
pub mod app_ops;
#[cfg(feature = "full")]
pub mod backdrop_placement;
#[cfg(feature = "full")]
pub mod backdrop_switch;
#[cfg(feature = "full")]
pub mod cache;
#[cfg(feature = "full")]
pub mod diagnostics;
#[cfg(feature = "full")]
pub mod domains;
#[cfg(feature = "full")]
pub mod editor_import;
#[cfg(feature = "full")]
pub mod effective;
#[cfg(feature = "full")]
pub mod explain;
#[cfg(feature = "full")]
pub mod font_faces;
#[cfg(feature = "full")]
pub mod fsio;
#[cfg(feature = "full")]
pub mod guard;
#[cfg(feature = "full")]
pub mod history;
#[cfg(feature = "full")]
pub mod hosts;
#[cfg(feature = "full")]
pub mod hosts_edit;
pub mod jsonc;
#[cfg(feature = "full")]
pub mod keybindings;
pub mod keypath;
#[cfg(feature = "full")]
pub mod language;
#[cfg(feature = "full")]
pub mod link_rules;
pub mod location;
#[cfg(feature = "managed-read")]
pub mod managed;
#[cfg(feature = "full")]
pub mod migrations;
#[cfg(feature = "full")]
pub mod notifications;
#[cfg(feature = "full")]
pub mod owner;
#[cfg(feature = "full")]
pub mod project;
#[cfg(feature = "full")]
pub mod project_actions;
#[cfg(feature = "full")]
pub mod refusal;
pub mod render;
#[cfg(feature = "full")]
pub mod schema;
#[cfg(feature = "full")]
pub mod session_worktrees;
#[cfg(feature = "full")]
pub mod sidebar_look;
#[cfg(feature = "full")]
pub mod site_engines;
#[cfg(feature = "full")]
pub mod store;
pub mod text;
#[cfg(feature = "full")]
pub mod theme_file;
#[cfg(feature = "full")]
pub mod theme_sides;
#[cfg(feature = "full")]
pub mod transcript_look;
pub mod value;
#[cfg(feature = "watch")]
pub mod watch;
#[cfg(feature = "full")]
pub mod worktree_names;
#[cfg(feature = "full")]
pub mod youtube;

#[cfg(feature = "full")]
pub use diagnostics::{Diagnostic, DiagnosticKind};
#[cfg(feature = "full")]
pub use domains::Domains;
#[cfg(feature = "full")]
pub use effective::EffectiveSettings;
#[cfg(feature = "full")]
pub use history::HistoryEntry;
#[cfg(feature = "full")]
pub use keybindings::owner::{
    KeybindingsApplied, KeybindingsChange, KeybindingsOp, KeybindingsOutcome, KeybindingsRefusal,
    KeybindingsStore,
};
pub use location::{
    CONFIG_OVERRIDE, NEXT_DIR, cache_dir, cache_dir_from, config_path, keybindings_path, seed_path,
};
#[cfg(feature = "managed-read")]
pub use managed::{ManagedPreferences, ManagedReader};
#[cfg(feature = "full")]
pub use managed::{ManagedSource, Policy, TeamPolicyLayer};
#[cfg(feature = "full")]
pub use owner::{ApplyResult, ConfigStore};
#[cfg(feature = "full")]
pub use refusal::Refusal;
#[cfg(feature = "full")]
pub use schema::{Row, Schema};
#[cfg(feature = "full")]
pub use store::{
    Change, Edit, EditKind, FileRead, MAX_EDITS, Op, Origin, Outcome, State, Target, ThemeRead,
    WriteMeta, apply, apply_with_history,
};
#[cfg(feature = "full")]
pub use theme_file::{ThemeDiagnostic, ThemeDiagnosticKind, ThemeFile};
#[cfg(feature = "watch")]
pub use watch::Watcher;
#[cfg(feature = "full")]
pub use watch::watch_store;

#[cfg(test)]
mod feature_gate_tests {
    #[test]
    fn heavy_deps_are_gated_behind_optional_features() {
        let manifest = include_str!("../Cargo.toml");
        let deps =
            manifest.split_once("[dependencies]").expect("Cargo.toml missing [dependencies]").1;
        for dep in [
            "notify",
            "plist",
            "chrono",
            "chrono-tz",
            "regex",
            "url",
            "uuid",
            "cmux-app-host",
            "cmux-embed",
            "cmux-layout-reducer",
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
