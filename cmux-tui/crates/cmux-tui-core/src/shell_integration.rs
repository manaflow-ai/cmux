//! Automatic shell integration for interactive shells, re-exported from
//! `cmux_tui_hosts::shell_integration`. Only `prompt_redraw_tests` (which drives
//! `ghostty_vt::Terminal`) remains in `cmux-tui-core`.

pub use cmux_tui_hosts::shell_integration::*;

#[cfg(all(test, unix))]
mod test_pty;

#[cfg(all(test, unix))]
mod prompt_redraw_tests;

#[cfg(test)]
#[path = "shell_integration_tests.rs"]
mod tests;

#[cfg(all(test, target_os = "macos"))]
mod fork_watch;

#[cfg(all(test, unix))]
mod fork_count_tests;
