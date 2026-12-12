use super::*;

#[test]
fn a_write_is_served_on_the_local_socket_only() {
    assert!(local_only(Origin::Local, ConnAuth::LocalSocket));
    // A peer's forwarded call, a mesh device, the app and a web connection are all refused.
    for (origin, auth) in [
        (Origin::Peer, ConnAuth::PeerToken),
        (Origin::Peer, ConnAuth::Device),
        (Origin::Peer, ConnAuth::MeshControl),
        (Origin::Peer, ConnAuth::CarrierOwner),
        (Origin::Web, ConnAuth::CarrierTeam),
        (Origin::Peer, ConnAuth::LocalSocket),
        (Origin::Web, ConnAuth::LocalSocket),
        (Origin::Web, ConnAuth::ListenerToken),
        (Origin::LocalApp, ConnAuth::LocalSocket),
        (Origin::Local, ConnAuth::None),
        (Origin::Local, ConnAuth::ListenerToken),
    ] {
        assert!(!local_only(origin, auth), "{origin:?} {auth:?}");
    }
    let e = not_local("x");
    assert_eq!(
        (e.code, e.data.unwrap()["reason"].clone()),
        (-32003, json!("github.write.local_only"))
    );
}

#[test]
fn a_write_carries_the_callers_token_and_nothing_else() {
    let call = parse(&json!({
        "args": ["pr", "comment", "12", "--body", "x"],
        "env": {"GH_TOKEN": "t0k", "GH_HOST": "github.com"},
        "cwd": "/tmp",
    }))
    .unwrap();
    assert_eq!(call.args, ["pr", "comment", "12", "--body", "x"]);
    assert!(call.env.contains(&("GH_TOKEN".into(), "t0k".into())));
    assert_eq!(call.cwd.as_deref(), Some("/tmp"));

    let reason = |v: Value| parse(&v).unwrap_err().data.map(|d| d["reason"].clone());
    // No token: refused, so gh never falls back to the daemon's own login.
    assert_eq!(
        reason(json!({"args": ["pr", "merge", "1"], "env": {"GH_HOST": "github.com"}})),
        Some(json!("github.write.no_token"))
    );
    assert_eq!(reason(json!({"args": ["pr", "merge", "1"]})), Some(json!("github.write.no_token")));
    // Any other env name is refused (no PATH, no GH_CONFIG_DIR, no GH_DEBUG).
    for name in ["PATH", "GH_CONFIG_DIR", "GH_DEBUG", "ACPMUX_GITHUB_BROKER_OWNER"] {
        let mut env = serde_json::Map::new();
        env.insert("GH_TOKEN".into(), json!("t"));
        env.insert(name.into(), json!("x"));
        assert!(parse(&json!({"args": ["pr", "merge", "1"], "env": env})).is_err(), "{name}");
    }
    assert!(parse(&json!({"args": [], "env": {"GH_TOKEN": "t"}})).is_err());
    assert!(parse(&json!({"args": ["pr", 1], "env": {"GH_TOKEN": "t"}})).is_err());
    assert!(parse(&json!({"args": ["pr"], "env": {"GH_TOKEN": "t"}, "cwd": "rel"})).is_err());
    assert!(parse(&json!({"args": ["pr"], "env": {"GH_TOKEN": "a\nb"}})).is_err());
}

#[test]
fn a_refused_env_name_is_named_but_a_token_never_is() {
    let e =
        parse(&json!({"args": ["pr"], "env": {"GH_TOKEN": "s3cret", "PATH": "/x"}})).unwrap_err();
    assert!(e.message.contains("PATH"));
    assert!(!e.message.contains("s3cret"));
}
