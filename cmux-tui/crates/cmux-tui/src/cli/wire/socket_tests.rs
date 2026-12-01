use std::ffi::OsString;
use std::path::PathBuf;

use super::{AppSocketOnly, GlobalArgs, resolve_socket_inner};

#[test]
fn cloud_daemon_socket_replaces_main_fallback_without_overriding_explicit_routes() {
    let cloud = PathBuf::from("/tmp/cmux-tui-1000/cloud.sock");
    let no_env = |_: &str| None::<OsString>;

    // Default Cloud VM agent environment (no --socket, --session, or CMUX_TUI_SOCKET):
    // uses the Cloud session host's recorded socket with derived=true so private-dir
    // and same-user peer checks still apply.
    let (socket, derived) =
        resolve_socket_inner(&GlobalArgs::default(), no_env, || Some(cloud.clone()))
            .expect("cloud socket");
    assert_eq!(socket, cloud);
    assert!(derived, "cloud socket stays derived for private-dir and peer checks");

    // Explicit --socket wins over the Cloud daemon socket.
    let explicit = PathBuf::from("/tmp/explicit.sock");
    let (socket, derived) = resolve_socket_inner(
        &GlobalArgs { socket: Some(explicit.clone()), ..GlobalArgs::default() },
        no_env,
        || Some(cloud.clone()),
    )
    .expect("explicit socket");
    assert_eq!(socket, explicit);
    assert!(!derived);

    // Explicit --session wins over the Cloud daemon socket.
    let (socket, derived) = resolve_socket_inner(
        &GlobalArgs { session: Some("custom".into()), ..GlobalArgs::default() },
        no_env,
        || Some(cloud.clone()),
    )
    .expect("explicit session");
    assert_eq!(socket, cmux_tui_core::server::try_default_socket_path("custom").unwrap());
    assert!(derived);

    // CMUX_TUI_SOCKET wins over the Cloud daemon socket.
    let env_sock = PathBuf::from("/tmp/from-env.sock");
    let (socket, derived) = resolve_socket_inner(
        &GlobalArgs::default(),
        |name| (name == "CMUX_TUI_SOCKET").then(|| OsString::from(&env_sock)),
        || Some(cloud.clone()),
    )
    .expect("env socket");
    assert_eq!(socket, env_sock);
    assert!(!derived);

    // CMUX_SOCKET_PATH with no session still refuses with AppSocketOnly instead of
    // silently routing to the Cloud daemon socket.
    let err = resolve_socket_inner(
        &GlobalArgs::default(),
        |name| (name == "CMUX_SOCKET_PATH").then(|| OsString::from("/tmp/app.sock")),
        || Some(cloud.clone()),
    )
    .expect_err("app socket only");
    assert!(err.is::<AppSocketOnly>(), "unexpected error: {err}");

    // Without a Cloud daemon socket, falls back to the default `main` session.
    let (socket, derived) =
        resolve_socket_inner(&GlobalArgs::default(), no_env, || None).expect("main fallback");
    assert_eq!(socket, cmux_tui_core::server::try_default_socket_path("main").unwrap());
    assert!(derived);
}
