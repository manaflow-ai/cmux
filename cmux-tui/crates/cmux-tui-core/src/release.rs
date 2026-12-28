//! The release a binary belongs to and how it was installed, re-exported from
//! `cmux-tui-apps` (version stamping) and `cmux-tui-hosts` (`InstallChannel`).

#[cfg(test)]
use cmux_tui_apps::release::release_or_workspace;
pub use cmux_tui_apps::release::{distribution_version, install_distribution_version, is_release};
pub use cmux_tui_hosts::release::{InstallChannel, update_hint_for};

#[cfg(test)]
#[path = "release_distribution_tests.rs"]
mod distribution_tests;
