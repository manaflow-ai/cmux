//! Thin re-export shim for `cmux_tui_customize_cli::pack`.

pub(super) use cmux_tui_customize_cli::pack::{DEBOUNCE, relevant};

pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    super::customize::install_hooks();
    cmux_tui_customize_cli::pack::run_if_requested(args)
}
