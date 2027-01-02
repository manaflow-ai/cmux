//! Thin re-export shim for `cmux_tui_customize_cli::community`.

pub(super) use cmux_tui_customize_cli::community::link_reference_at;

pub(super) fn install_link(args: &[String]) -> Option<Result<Vec<String>, String>> {
    super::customize::install_hooks();
    cmux_tui_customize_cli::community::install_link(args)
}

pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    super::customize::install_hooks();
    cmux_tui_customize_cli::community::run_if_requested(args)
}
