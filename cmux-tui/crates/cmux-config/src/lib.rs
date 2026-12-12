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

pub mod app_ops;
pub mod backdrop_placement;
pub mod backdrop_switch;
pub mod cache;
pub mod dev_knobs;
pub mod diagnostics;
pub mod domains;
pub mod editor_import;
pub mod effective;
pub mod explain;
pub mod font_faces;
pub mod fsio;
pub mod guard;
pub mod history;
pub mod hosts;
pub mod hosts_edit;
pub mod jsonc;
pub mod keybindings;
pub mod keypath;
pub mod language;
pub mod link_rules;
pub mod location;
pub mod managed;
pub mod migrations;
pub mod notifications;
pub mod owner;
pub mod project;
pub mod project_actions;
pub mod refusal;
pub mod render;
pub mod schema;
pub mod session_worktrees;
pub mod sidebar_look;
pub mod site_engines;
pub mod store;
pub mod text;
pub mod theme_file;
pub mod theme_sides;
pub mod transcript_look;
pub mod value;
pub mod watch;
pub mod worktree_names;
pub mod youtube;

pub use diagnostics::{Diagnostic, DiagnosticKind};
pub use domains::Domains;
pub use effective::EffectiveSettings;
pub use history::HistoryEntry;
pub use keybindings::owner::{
    KeybindingsApplied, KeybindingsChange, KeybindingsOp, KeybindingsOutcome, KeybindingsRefusal,
    KeybindingsStore,
};
pub use location::{
    CONFIG_OVERRIDE, NEXT_DIR, cache_dir, cache_dir_from, config_path, keybindings_path, seed_path,
};
pub use managed::{ManagedPreferences, ManagedReader, ManagedSource, Policy, TeamPolicyLayer};
pub use owner::{ApplyResult, ConfigStore};
pub use refusal::Refusal;
pub use schema::{Row, Schema};
pub use store::{
    Change, Edit, EditKind, FileRead, MAX_EDITS, Op, Origin, Outcome, State, Target, ThemeRead,
    WriteMeta, apply, apply_with_history,
};
pub use theme_file::{ThemeDiagnostic, ThemeDiagnosticKind, ThemeFile};
pub use watch::{Watcher, watch_store};
