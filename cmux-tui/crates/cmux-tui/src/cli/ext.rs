//! Thin re-export shim for `cmux_tui_customize_cli::ext`.

use serde_json::Value;

pub(super) mod remix;
pub(super) mod source;

pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    super::customize::install_hooks();
    cmux_tui_customize_cli::ext::run_if_requested(args)
}

pub(super) fn run_reload_config_if_requested(args: &[String]) -> Option<i32> {
    super::customize::install_hooks();
    cmux_tui_customize_cli::ext::run_reload_config_if_requested(args)
}

pub(in crate::cli) fn daemon_call(
    global: &super::GlobalArgs,
    request: Value,
) -> Result<Result<Value, String>, String> {
    super::customize::install_hooks();
    cmux_tui_customize_cli::ext::daemon_call(&super::customize::to_ext_global(global), request)
}
