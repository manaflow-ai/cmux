//! Thin re-export shim for `cmux_tui_customize_cli::theme_scheme`.

pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    super::customize::install_hooks();
    cmux_tui_customize_cli::theme_scheme::run_if_requested(args)
}
