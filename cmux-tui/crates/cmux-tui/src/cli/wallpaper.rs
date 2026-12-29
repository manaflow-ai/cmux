//! Thin re-export shim for `cmux_tui_customize_cli::wallpaper`.

#[cfg(test)]
pub(super) use cmux_tui_customize_cli::wallpaper::plan;
pub(super) use cmux_tui_customize_cli::wallpaper::{
    BACKGROUND, DARK, Edit, Env, LIGHT, Request, Use, background_id, validate,
};

pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    super::customize::install_hooks();
    cmux_tui_customize_cli::wallpaper::run_if_requested(args)
}

pub(super) fn run(global: &super::GlobalArgs, prefix: &[String], request: Request) -> i32 {
    super::customize::install_hooks();
    cmux_tui_customize_cli::wallpaper::run(
        &super::customize::to_ext_global(global),
        prefix,
        request,
    )
}
