//! Resolve the cmux-tui daemon socket for the cmux app that started this acpmux.

/// The cmux-tui daemon socket of the cmux app that started this acpmux
/// (`CMUX_BUNDLE_ID`, `CMUX_TAG` in its environment), for an agent chat's
/// Computer Use bridge when the app named none (`CMUX_TUI_SOCKET`): the app's
/// daemon runs session [`BuildIdentity::app_session`]
/// (`cmux-app`, `cmux-app-<tag>`, ...), or the old shared `cmux-app` once the
/// build adopted it (its legacy marker), in cmux-tui's default runtime folder.
/// Without it the bridge asked the `main` session, which no app runs, so an
/// agent chat's Computer Use never reached the worker. `None` outside an app.
pub(super) fn current() -> Option<std::path::PathBuf> {
    let var = |key: &str| std::env::var(key).ok().filter(|v| !v.trim().is_empty());
    let build = cmux_agent_pane_policy::build_identity::BuildIdentity::new(
        var("CMUX_BUNDLE_ID").as_deref(),
        var("CMUX_TAG").as_deref(),
    );
    let home = std::env::var_os("HOME").map(std::path::PathBuf::from);
    for_build(&build, home.as_deref())
}

pub(super) fn for_build(
    build: &cmux_agent_pane_policy::build_identity::BuildIdentity,
    home: Option<&std::path::Path>,
) -> Option<std::path::PathBuf> {
    let session = crate::computer_use::daemon_socket::app_session(build, home)?;
    Some(cmux::raw::default_socket_path(&session))
}

#[cfg(test)]
#[path = "../agent_tools_app_daemon_socket_tests.rs"]
mod tests;
