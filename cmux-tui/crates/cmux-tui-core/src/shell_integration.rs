//! Automatic shell integration for interactive shells, re-exported from
//! `cmux_tui_hosts::shell_integration`. Only `prompt_redraw_tests` (which drives
//! `ghostty_vt::Terminal`) remains in `cmux-tui-core`.

pub use cmux_tui_hosts::shell_integration::*;

#[cfg(all(test, unix))]
mod prompt_redraw_tests;
