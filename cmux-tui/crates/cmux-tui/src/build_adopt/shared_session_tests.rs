use super::*;

#[test]
fn chat_sessions_take_this_macs_tabs_only() {
    let snapshot = serde_json::json!({"tree": {"workspaces": [{"screens": [{"panes": [{"tabs": [
        {"kind": "conversation", "conversation": {"agent_session":
            {"host": "install:mac", "session": "s-local", "harness": "claude"}}},
        {"kind": "conversation", "agent_session": {"session": "s-no-host"}},
        {"kind": "conversation", "agent_session": {"host": "chief:home", "session": "s-chief"}},
        {"kind": "conversation", "agent_session": {"host": "huge-blue", "session": "s-peer"}},
        {"kind": "conversation", "agent_session": {"host": "install:mac", "session": null}},
        {"kind": "conversation", "agent_session": {"host": "install:mac", "session": "../escape"}},
        {"kind": "conversation", "agent_session": {"host": "install:mac", "session": ".hidden"}},
        {"kind": "conversation", "agent_session": {"host": "install:mac", "session": "s-local"}},
        {"kind": "conversation", "agent_session": {"host": "install:mac", "session": "acp:s-older"}},
        {"kind": "conversation", "agent_session": {"host": "chief:home", "session": "acp:s-chief2"}},
    ]}]}]}]}});
    let bytes = serde_json::to_vec(&snapshot).unwrap();
    assert_eq!(
        chat_sessions(&bytes),
        vec!["s-local".to_owned(), "s-no-host".to_owned(), "s-older".to_owned()]
    );
    assert!(chat_sessions(b"not json").is_empty());
}

#[test]
fn release_and_adopted_channels_share_the_session() {
    let home = std::env::temp_dir()
        .join(format!("cmux-shared-session-unit-{}", super::super::random_hex(6)));
    let release = BuildIdentity::new(Some("com.cmuxterm.app"), None);
    let rc = BuildIdentity::new(Some("com.cmuxterm.app.rc"), None);
    let dev = BuildIdentity::new(Some("com.cmuxterm.app.debug.my-tag"), None);
    assert!(applies(&release, &home));
    assert!(!applies(&rc, &home), "an RC that never adopted the old session runs its own");
    assert!(!applies(&dev, &home));
    let marker = rc.legacy_session_marker(&home).unwrap();
    std::fs::create_dir_all(marker.parent().unwrap()).unwrap();
    std::fs::write(&marker, "").unwrap();
    assert!(applies(&rc, &home));
    let own = release.acpmux_home(&home);
    for build in [&rc, &dev] {
        std::fs::create_dir_all(build.acpmux_home(&home)).unwrap();
    }
    std::fs::create_dir_all(&own).unwrap();
    let sources = source_homes(&home, &own);
    assert_eq!(
        sources,
        vec![home.join(".acpmux"), rc.acpmux_home(&home)],
        "a DEV build's home is no source; own is left out"
    );
    let _ = std::fs::remove_dir_all(&home);
}
