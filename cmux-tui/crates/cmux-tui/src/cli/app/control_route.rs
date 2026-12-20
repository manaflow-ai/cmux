//! Resolve the app control socket for implicit and explicit daemon routes.

use super::*;

/// App half of daemon commands (focus, tabs, snapshot, MCP). `--socket`/`--session`: only
/// the owning app or `--app-socket` (cx-siev); else env's or bundle's app.
pub(in super::super) fn socket_path(global: &GlobalArgs) -> Result<PathBuf, String> {
    let messages = &crate::localization::catalog().app_control;
    if let Some(path) = &global.app_socket {
        return Ok(path.clone());
    }
    let exe = std::env::current_exe().ok();
    let identity = AppIdentity::detect(|key| std::env::var(key).ok(), exe.as_deref());
    let home = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_default();
    let Some(flag) = explicit_daemon_route(global) else {
        // No app here (ssh, copied `cmux`): the sole answering NIGHTLY. So too a `cmux` in no
        // bundle whose environment names a NIGHTLY build whose socket is not there.
        let bundled = AppIdentity::from_bundle(exe.as_deref()).is_some();
        return identity
            .map(|identity| {
                let own = identity.control_socket(&home);
                if fallback_socket::stands_in(&identity, bundled, &own) {
                    return fallback_socket::nightly(&home).unwrap_or(own);
                }
                own
            })
            .or_else(|| fallback_socket::nightly(&home))
            .ok_or_else(|| messages.no_app.to_owned());
    };
    let no_app = || messages.explicit_no_app.replace("{flag}", flag);
    let (daemon, _) = super::super::wire::resolve_socket_with_origin(global)
        .map_err(|error| super::super::wire::resolve_failure_message(&error))?;
    match identity {
        Some(identity) if app_owns_daemon(&identity, &daemon) => {
            named_control(&identity, &home, &daemon, |key| std::env::var_os(key)).ok_or_else(no_app)
        }
        // A `cmux` in no app (a copied binary, ssh in): the channel app whose daemon this is.
        // A `cmux` of one app never takes another app's (per-build isolation S4, cx-is1kf.5).
        None => channel_owner(&daemon).map(|owner| owner.control_socket(&home)).ok_or_else(no_app),
        Some(_) => Err(no_app()),
    }
}

fn named_control(
    identity: &AppIdentity,
    home: &Path,
    daemon: &Path,
    env: impl Fn(&str) -> Option<std::ffi::OsString>,
) -> Option<PathBuf> {
    // On a restart the CLI may come from another bundle. Its build
    // identity proves which daemon it owns, not which daemon a control
    // socket inherited from the old Chief belongs to.
    if let Some(control) = &identity.socket_override
        && env(super::super::chief_target::OWNER_KEY).is_some_and(|v| !v.is_empty())
    {
        let linked = env(super::super::chief_target::APP_DAEMON_KEY)?;
        return super::super::agents::chat::same_socket(daemon, Path::new(&linked))
            .then(|| control.clone());
    }
    Some(identity.control_socket(home))
}

#[cfg(test)]
mod tests {
    #[test]
    fn a_chief_override_cannot_redirect_an_explicit_daemon_of_the_cli_bundle() {
        let identity = crate::app_identity::AppIdentity {
            bundle_id: Some("com.cmuxterm.app.debug.bundle-b".into()),
            tag: Some("bundle-b".into()),
            shipped_tag: Some("bundle-b".into()),
            socket_override: Some("/app-a/state/app.sock".into()),
        };
        let env = |key: &str| match key {
            "CMUX_CHIEF_OWNER_SOCKET" => Some("/app-a/owner.sock".into()),
            "CMUX_APP_DAEMON_SOCKET" => Some("/app-a/state/daemon.sock".into()),
            _ => None,
        };
        let home = std::path::Path::new("/home/fixture");
        let daemon = std::path::Path::new("/app-b/daemon.sock");
        assert_eq!(super::named_control(&identity, home, daemon, env), None);
        let linked = std::path::Path::new("/app-a/state/daemon.sock");
        assert_eq!(super::named_control(&identity, home, linked, env), identity.socket_override);
    }
}
