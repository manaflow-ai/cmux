//! Import from another cmux install on this Mac.
//!
//! People run several cmux builds side by side (a DEV build, NIGHTLY, cmux
//! NEXT, RC, the release), each with its own bundle id and so its own state
//! roots (per-build isolation: `BuildIdentity`). Switching builds used to mean
//! copying settings and setup by hand. This crate finds the other installs,
//! reads one read-only into a dry-run plan, and applies the plan into this
//! build's own roots.
//!
//! - [`install`]: the installs on this Mac (app bundles and the state roots
//!   builds left behind) and the roots each one owns.
//! - [`plan`]: the dry run, per [`plan::Category`]: settings and keybindings
//!   merged entry by entry, files (themes, config folders, harnesses, Chief
//!   profile, automations) compared byte for byte, and the steps only the app
//!   can make (workspaces, browser profiles, Chief memory).
//! - [`apply`]: writes the plan's file items after copying every file it
//!   changes into a backup folder. A value that differs in this build is only
//!   replaced when the caller says so ([`apply::Options::replace`]).
//! - [`workspaces`]: the source's workspaces from its daemon's launch
//!   snapshot, as split trees of terminals (with their folders) and pages.
//! - [`ghostty`]: Ghostty's own config, mapped onto the settings it has a
//!   cmux equivalent for.
//! - [`ledger`]: what earlier runs did, so a rerun makes no workspace twice
//!   and the first-launch offer is made once.
//!
//! The source is never written. Nothing here talks to a socket: the `cmux
//! import` CLI runs the app steps.

pub mod apply;
pub mod files;
pub mod ghostty;
pub mod install;
pub mod ledger;
pub mod plan;
pub mod settings;
pub mod workspaces;

pub use install::{Env, Install, Places};
pub use plan::{Action, Category, Item, Plan, Step};
