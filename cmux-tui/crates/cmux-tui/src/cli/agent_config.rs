//! Thin re-export shim for `cmux_tui_customize_cli::agent_config`.

pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    super::customize::install_hooks();
    cmux_tui_customize_cli::agent_config::run_if_requested(args)
}
