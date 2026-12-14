use super::*;

#[test]
fn a_query_token_moves_out_of_a_peer_url() {
    assert_eq!(
        lift_query_token("ws://h:1/?token=abc"),
        ("ws://h:1/".to_owned(), Some("abc".to_owned()))
    );
    assert_eq!(
        lift_query_token("ws://h:1/acp?x=1&token=abc&y=2"),
        ("ws://h:1/acp?x=1&y=2".to_owned(), Some("abc".to_owned()))
    );
    assert_eq!(lift_query_token("ws://h:1/"), ("ws://h:1/".to_owned(), None));
    assert_eq!(lift_query_token("ws://h:1/?mytoken=a"), ("ws://h:1/?mytoken=a".to_owned(), None));
}

#[test]
fn the_links_own_attach_names_its_byte_limit() {
    let attach = hidden_attach("s");
    assert_eq!(attach["sessionId"], "s");
    assert_eq!(attach["limit"], 0);
    assert_eq!(attach["visible"], false);
    assert_eq!(attach["maxBytes"], crate::hub::page_bytes(&json!({})));
}

#[test]
fn a_remote_config_gives_its_token_and_listen_address() {
    let cfg = br#"{"websocket": {"listen": "127.0.0.1:47811", "token": "abc"}}"#;
    let parsed = remote_daemon_config(cfg).unwrap();
    assert_eq!(parsed.token, "abc");
    assert_eq!(parsed.listen.as_deref(), Some("127.0.0.1:47811"));
    let no_listen = remote_daemon_config(br#"{"websocket": {"token": "abc"}}"#).unwrap();
    assert_eq!(no_listen.listen, None);
}

#[test]
fn a_remote_config_without_a_token_is_refused_without_quoting_it() {
    assert_eq!(remote_daemon_config(b"not json"), Err(RemoteConfigError::Unreadable));
    for cfg in
        [&br#"{}"#[..], br#"{"websocket": {"listen": "x"}}"#, br#"{"websocket": {"token": ""}}"#]
    {
        assert_eq!(remote_daemon_config(cfg), Err(RemoteConfigError::NoToken));
    }
}

#[test]
fn a_peer_token_is_64_hex_digits() {
    let good = "a".repeat(64);
    assert_eq!(peer_token_text(format!("{good}\n").as_bytes()), Some(good.clone()));
    assert_eq!(peer_token_text(b""), None);
    assert_eq!(peer_token_text("g".repeat(64).as_bytes()), None);
    assert_eq!(peer_token_text("a".repeat(63).as_bytes()), None);
    let read = [br#"{"websocket":{"token":"t"}}"#.as_slice(), b"\0", good.as_bytes()].concat();
    assert_eq!(split_remote_read(&read).1, Some(good));
}

/// The read's third part is the machine's recorded listener; the token stops at its NUL.
#[test]
fn a_remote_read_gives_the_recorded_listener() {
    let good = "a".repeat(64);
    let cfg = br#"{"websocket":{"token":"t"}}"#.as_slice();
    let read = [cfg, b"\0", good.as_bytes(), b"\0", b"127.0.0.1:62698\n"].concat();
    assert_eq!(split_remote_read(&read), (cfg, Some(good.clone())));
    assert_eq!(remote_read_listener(&read), Some("127.0.0.1:62698".parse().unwrap()));
    // No record on the machine: the third part is empty.
    let none = [cfg, b"\0", good.as_bytes(), b"\0"].concat();
    assert_eq!(split_remote_read(&none).1, Some(good.clone()));
    assert_eq!(remote_read_listener(&none), None);
    // An older read (no third part), and no token.
    let old = [cfg, b"\0", good.as_bytes()].concat();
    assert_eq!(remote_read_listener(&old), None);
    assert_eq!(split_remote_read(&[cfg, b"\0\0"].concat()).1, None);
}

#[test]
fn only_a_loopback_listener_with_a_port_is_dialed() {
    assert_eq!(remote_listener_text(b"[::1]:5000"), Some("[::1]:5000".parse().unwrap()));
    for text in [&b""[..], b"0.0.0.0:5000", b"10.0.0.2:5000", b"127.0.0.1:0", b"junk", b"\xff"] {
        assert_eq!(remote_listener_text(text), None, "{}", String::from_utf8_lossy(text));
    }
}

/// cosmic-gray 2026-11-27: its daemon found 47811 taken at a restart and serves on 62698.
/// A peer whose URL names no port forwards to the recorded address; one whose URL names its
/// own port keeps it.
#[test]
fn the_tunnel_forwards_to_the_recorded_listener_unless_the_url_names_a_port() {
    let moved: SocketAddr = "127.0.0.1:62698".parse().unwrap();
    let url_port = |url: &str| ssh_target(url).unwrap().port;
    assert_eq!(tunnel_target(url_port("ssh://cosmic-gray"), Some(moved), false), moved);
    assert_eq!(
        tunnel_target(url_port("ssh://cosmic-gray"), None, false),
        SocketAddr::from(([127, 0, 0, 1], SSH_PEER_PORT))
    );
    assert_eq!(
        tunnel_target(url_port("ssh://cosmic-gray:5000"), Some(moved), false),
        SocketAddr::from(([127, 0, 0, 1], 5000))
    );
    let argv = tunnel_argv_to("cosmic-gray", moved, 5);
    assert!(argv.windows(2).any(|w| w[0] == "-W" && w[1] == "127.0.0.1:62698"), "{argv:?}");
    let v6 = tunnel_argv_to("box", "[::1]:62698".parse().unwrap(), 5);
    assert!(v6.windows(2).any(|w| w[0] == "-W" && w[1] == "[::1]:62698"), "{v6:?}");
    assert_eq!(tunnel_argv("box", 47811, 5), tunnel_argv_to("box", moved_to(47811), 5));
}

fn moved_to(port: u16) -> SocketAddr {
    SocketAddr::from(([127, 0, 0, 1], port))
}

/// The remote commands, run by a real shell against a home holding a record in the daemon's
/// own format (`listener_record::write`: compact JSON): the address comes out, the key never.
#[cfg(unix)]
#[test]
fn the_remote_commands_print_the_recorded_address_and_not_the_key() {
    let home = tempfile::tempdir().unwrap();
    let acpmux = home.path().join(remote_root!().trim_start_matches("~/"));
    std::fs::create_dir_all(acpmux.join("run")).unwrap();
    let key = "b".repeat(64);
    let record = serde_json::to_vec(&json!({
        "version": 2, "listen": "127.0.0.1:62698", "pid": 4242, "key": key,
    }))
    .unwrap();
    std::fs::write(acpmux.join("config.json"), br#"{"websocket":{"token":"t"}}"#).unwrap();
    std::fs::write(acpmux.join("run/peer.token"), "c".repeat(64)).unwrap();
    let run = |command: &str| {
        std::process::Command::new("sh")
            .arg("-c")
            .arg(command)
            .env("HOME", home.path())
            .output()
            .unwrap()
            .stdout
    };
    // No record yet: nothing, and the full read still parses.
    assert!(run(LISTENER_COMMAND).is_empty());
    let read = run(READ_CONFIG_COMMAND);
    assert_eq!(split_remote_read(&read).1, Some("c".repeat(64)));
    assert_eq!(remote_read_listener(&read), None);
    std::fs::write(acpmux.join(crate::listener_record::FILE_NAME), &record).unwrap();
    let moved = Some(moved_to(62698));
    assert_eq!(remote_listener_text(&run(LISTENER_COMMAND)), moved);
    let read = run(READ_CONFIG_COMMAND);
    assert_eq!(remote_read_listener(&read), moved);
    assert_eq!(split_remote_read(&read).1, Some("c".repeat(64)));
    assert!(!String::from_utf8_lossy(&read).contains(&key), "the key stays on the machine");
    assert_eq!(read_listener_argv("box", 5).last().map(String::as_str), Some(LISTENER_COMMAND));
}

/// Peers pinned by hand to their daemons'
/// ports (`ssh://box:49254`). When such a daemon starts on another port, the pinned port is
/// refused; from then on the tunnel forwards to the machine's record, not the dead port.
#[test]
fn a_pinned_port_that_was_refused_yields_to_the_recorded_listener() {
    let moved: SocketAddr = "127.0.0.1:56580".parse().unwrap();
    let pinned = SocketAddr::from(([127, 0, 0, 1], 49254));
    assert_eq!(tunnel_target(49254, Some(moved), true), moved);
    assert_eq!(tunnel_target(49254, Some(moved), false), pinned);
    assert_eq!(tunnel_target(49254, None, true), pinned);
}
