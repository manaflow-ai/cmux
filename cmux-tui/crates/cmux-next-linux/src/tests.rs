use super::*;

fn env_with(dir: &Path) -> Env {
    Env {
        home: Some("/home/p".into()),
        path: Some(dir.join("bin").into_os_string()),
        current_dir: dir.to_path_buf(),
        ..Env::default()
    }
}

fn fixture() -> PathBuf {
    let dir = std::env::temp_dir().join(format!("cmux-next-linux-test-{}", std::process::id()));
    std::fs::create_dir_all(dir.join("webviews")).unwrap();
    std::fs::create_dir_all(dir.join("bin")).unwrap();
    std::fs::write(dir.join("webviews/package.json"), "{}").unwrap();
    std::fs::write(dir.join("bin/acpmux"), "").unwrap();
    dir
}

#[test]
fn defaults_find_the_checkout_acpmux_and_state_home() {
    let dir = fixture();
    let o = parse_args(&[], &env_with(&dir)).unwrap();
    assert_eq!(o.webviews, dir.join("webviews"));
    assert_eq!(o.acpmux, dir.join("bin/acpmux"));
    assert_eq!(o.cwd, dir);
    assert_eq!(o.home, PathBuf::from("/home/p/.local/state/cmux-next-linux"));
    assert!(!o.dry_run);
}

#[test]
fn flags_and_env_override_defaults() {
    let dir = fixture();
    let mut env = env_with(&dir);
    env.xdg_state_home = Some("/state".into());
    env.acpmux_bin = Some("/opt/acpmux".into());
    let o = parse_args(&[], &env).unwrap();
    assert_eq!(o.acpmux, PathBuf::from("/opt/acpmux"));
    assert_eq!(o.home, PathBuf::from("/state/cmux-next-linux"));
    let args: Vec<OsString> =
        ["--acpmux", "/x/acpmux", "--cwd", "/work", "--home", "/h", "--dry-run"]
            .map(OsString::from)
            .to_vec();
    let o = parse_args(&args, &env).unwrap();
    assert_eq!(o.acpmux, PathBuf::from("/x/acpmux"));
    assert_eq!(o.cwd, PathBuf::from("/work"));
    assert_eq!(o.home, PathBuf::from("/h"));
    assert!(o.dry_run);
}

#[test]
fn refuses_what_it_cannot_run() {
    let dir = fixture();
    let env = Env { path: None, ..env_with(&dir) };
    assert!(
        matches!(parse_args(&[], &env), Err(ParseError::Message(m)) if m.contains("no acpmux"))
    );
    let args = [OsString::from("--webviews"), dir.join("bin").into_os_string()];
    assert!(
        matches!(parse_args(&args, &env_with(&dir)), Err(ParseError::Message(m)) if m.contains("not a webviews"))
    );
    assert!(matches!(parse_args(&["--cwd".into()], &env_with(&dir)), Err(ParseError::Message(_))));
    assert!(matches!(
        parse_args(&["--bogus".into()], &env_with(&dir)),
        Err(ParseError::Message(_))
    ));
    assert_eq!(parse_args(&["--help".into()], &env_with(&dir)), Err(ParseError::Help));
}

#[test]
fn the_daemon_is_a_private_development_launch_for_the_pane_origin_only() {
    let o = Options {
        webviews: "/c/webviews".into(),
        acpmux: "/b/acpmux".into(),
        cwd: "/work".into(),
        home: "/h".into(),
        dry_run: false,
    };
    let p = plan(&o, 5001, 5002, "t0k".into());
    let args: Vec<String> = p.daemon.args.iter().map(|a| a.to_string_lossy().into()).collect();
    assert_eq!(
        args,
        [
            "daemon",
            "run",
            "--listen",
            "127.0.0.1:5001",
            "--token",
            "t0k",
            "--allow-dev-origin",
            "http://127.0.0.1:5002",
            "--dev"
        ]
    );
    assert!(p.daemon.env.contains(&("ACPMUX_HOME".into(), "/h".into())));
    assert!(p.daemon.env.contains(&("ACPMUX_SOCKET".into(), "/h/acpmux.sock".into())));
    assert!(p.daemon.env_remove.contains(&"ACPMUX_SESSION_TOKEN"));
    assert_eq!(p.daemon.cwd, PathBuf::from("/work"));
    assert_eq!(p.pane.cwd, PathBuf::from("/c/webviews"));
    assert!(p.pane.env.contains(&("CMUX_WEBVIEWS_DEV_PORT".into(), "5002".into())));
}

#[test]
fn the_url_carries_what_dev_host_params_reads_encoded() {
    let url = pane_url(5002, 5001, "ab12", Path::new("/w/my repo&x"));
    assert_eq!(
        url,
        "http://127.0.0.1:5002/agent-pane/#endpoint=ws%3A%2F%2F127.0.0.1%3A5001%2F&token=ab12&cwd=%2Fw%2Fmy+repo%26x&editor=http%3A%2F%2F127.0.0.1%3A5002"
    );
}

#[test]
fn tokens_are_fresh_hex_and_ports_avoid_bad_ports() {
    let a = fresh_token().unwrap();
    assert_eq!(a.len(), 48);
    assert!(a.bytes().all(|b| b.is_ascii_hexdigit()));
    assert_ne!(a, fresh_token().unwrap());
    let port = free_port().unwrap();
    assert!(port > 1024 && !BAD_PORTS.contains(&port));
}
