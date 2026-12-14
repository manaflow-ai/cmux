//! The cmux-tui daemon's git seed service (`git-seed-v1`, [`git_seed`]), cut out of cmux-tui-core so an
//! edit to the rest of the core does not rebuild it. Unix only. cmux-tui-core re-exports [`git_seed`] at its
//! old path (`cmux_tui_core::git_seed`, `crate::git_seed`); `crate::fs_ops` here is cmux-tui-fs-ops.

#[cfg(unix)]
pub use cmux_tui_fs_ops::fs_ops;
#[cfg(unix)]
pub mod git_seed;
