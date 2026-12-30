//! Placement shim re-exporting `acpmux_placement::placement` plus `fork_merge`.

pub use acpmux_placement::placement::*;

pub mod fork_merge;
