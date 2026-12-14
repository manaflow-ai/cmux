use super::*;

fn words(values: &[&str]) -> Vec<String> {
    values.iter().map(|value| (*value).to_owned()).collect()
}

/// The command a Unix client sends (`cmux_remote::provider::ssh`'s
/// `remote_link_command`) parses here; the comma word arrives unquoted.
#[test]
fn a_windows_host_parses_the_clients_remote_link_command() {
    let parsed = parse_remote_link_args(&words(&[
        "--stdio",
        "--session",
        "main",
        "--state-dir",
        "C:/Users/me/cmux-state",
        "--agent-hooks",
        "claude,codex",
    ]))
    .unwrap();
    assert_eq!(
        parsed,
        RemoteLinkArgs {
            session: "main".into(),
            state_dir: Some("C:/Users/me/cmux-state".into()),
            link_socket: None,
            agent_hooks: Some("claude,codex".into()),
        }
    );
}

/// Strict, as on Unix: an unknown or repeated flag, a missing `--stdio`, and
/// `--mux-socket` (no admin socket proves its binding here) all refuse.
#[test]
fn a_windows_host_refuses_what_it_cannot_serve() {
    for args in [
        &["--stdio", "--mux-socket", "C:/x.sock"][..],
        &["--stdio", "--future-flag"],
        &["--stdio", "--session", "a", "--session", "b"],
        &["--session", "main"],
        &["--stdio", "--session", "a/b"],
    ] {
        assert!(parse_remote_link_args(&words(args)).is_err(), "{args:?} was accepted");
    }
}

/// `remote-link` starts the sidecar with the arguments the sidecar parses.
#[test]
fn the_sidecar_reads_the_arguments_remote_link_starts_it_with() {
    let args = sidecar_args(
        "main",
        Path::new(r"C:\Users\me\AppData\Local\cmux-tui\main.sock"),
        Path::new(r"C:\Users\me\AppData\Local\cmux\remote\sessions\bWFpbg\link.sock"),
        Some(Path::new(r"C:\state")),
    );
    let args: Vec<String> =
        args.iter().skip(1).map(|arg| arg.to_string_lossy().into_owned()).collect();
    assert_eq!(
        parse_sidecar_args(&args).unwrap(),
        SidecarArgs {
            session: "main".into(),
            mux_socket: r"C:\Users\me\AppData\Local\cmux-tui\main.sock".into(),
            link_socket: r"C:\Users\me\AppData\Local\cmux\remote\sessions\bWFpbg\link.sock".into(),
            state_dir: Some(r"C:\state".into()),
        }
    );
}

/// A client that needs `--mux-socket` refuses a Windows host before it links.
#[test]
fn a_windows_host_does_not_advertise_the_mux_socket_flag() {
    assert!(
        !WINDOWS_PROBE_CAPABILITIES
            .contains(&cmux_remote::provider::REMOTE_LINK_MUX_SOCKET_CAPABILITY)
    );
}
