//! The cmux-tui daemon's file service (`fs-v1`, [`fs_ops`]), cut out of cmux-tui-core so an edit to the
//! rest of the core does not rebuild it, and an edit here does not wait on the core's 700k lines. Unix only.
//! cmux-tui-core re-exports [`fs_ops`] at its old path (`cmux_tui_core::fs_ops`, `crate::fs_ops`).

#[cfg(unix)]
pub mod fs_ops;
