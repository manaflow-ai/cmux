//! Thin re-export shim for `cmux_tui_cloud_chat_cli::chat_cd`.

use super::cloud_start_chat::install_hooks;

pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    install_hooks();
    cmux_tui_cloud_chat_cli::chat_cd::run_if_requested(args)
}

/// The read-back on a Cloud machine: a bare `cmux-tui cloud repo add` there reached session
/// `main`, which no Cloud machine runs, and answered `repo.unavailable` ("Connect to the Cloud
/// machine and retry: No such file or directory"). Add repository is the machine daemon's own,
/// session `cloud`.
#[test]
fn the_machines_add_repository_reaches_its_own_daemon_not_session_main() {
    use cmux_tui_cloud_chat_cli::chat_cd::guest_repo_add;

    let words = guest_repo_add("s-1", "acme/api", Some("main"));
    let Ok((global, command)) = crate::cli::parse_globals(&words) else { panic!("{words:?}") };
    assert_eq!(
        command,
        ["cloud", "repo", "add", "--session", "s-1", "--repo", "acme/api", "--ref", "main"]
    );
    let (socket, _) =
        crate::cli::wire::resolve_socket_with_env(&global, |_| None).expect("a socket");
    assert_eq!(socket, cmux_tui_core::server::try_default_socket_path("cloud").expect("cloud"));
    assert_ne!(socket, cmux_tui_core::server::try_default_socket_path("main").expect("main"));

    // An agent's own `CMUX_TUI_SOCKET` on the machine does not pull it elsewhere either.
    let (socket, _) = crate::cli::wire::resolve_socket_with_env(&global, |name| {
        (name == "CMUX_TUI_SOCKET").then(|| "/tmp/elsewhere.sock".into())
    })
    .expect("a socket");
    assert_eq!(socket, cmux_tui_core::server::try_default_socket_path("cloud").expect("cloud"));
    assert_eq!(guest_repo_add("s-1", "acme/api", None).len(), 9);
}
