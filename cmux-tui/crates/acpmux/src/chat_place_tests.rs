use super::*;

#[test]
fn place_round_trips_through_rows_and_words() {
    for p in Place::ALL {
        assert_eq!(Place::parse(p.as_str()), Some(p));
        assert_eq!(Place::of_row(&p.set_params("x")), p);
    }
    assert_eq!(Place::parse("AutoCloud"), Some(Place::Auto));
    assert_eq!(Place::parse("here"), Some(Place::Local));
    assert_eq!(Place::parse("mars"), None);
    assert_eq!(Place::of_row(&serde_json::json!({})), Place::Local);
    assert_eq!(Place::of_row(&serde_json::json!({"auto": true})), Place::Auto);
}

#[test]
fn move_words_support_autocloud() {
    assert_eq!(
        move_words("chat-1", Place::Auto),
        ["move", "chat-1", "--to", "auto", "--json"].map(str::to_owned)
    );
}

/// Every move lands where it was asked to, and a move to where the chat is says `already`.
#[test]
fn every_move_lands_where_asked() {
    for from in Place::ALL {
        for to in Place::ALL {
            assert_eq!(Place::of_row(&to.set_params("s")), to, "{from:?} -> {to:?}");
            assert_eq!(already(from, to)["status"], "already");
        }
    }
}

#[cfg(unix)]
#[tokio::test]
async fn a_chief_route_reaches_a_move_even_in_a_gateway_scope() {
    let root = tempfile::tempdir().unwrap();
    let cli = root.path().join("cmux");
    std::fs::create_dir(root.path().join("tui")).unwrap();
    std::fs::write(root.path().join("tui/build-space"), "dev:desk").unwrap();
    crate::test_exec::write_executable(
        &cli,
        r#"#!/bin/sh
[ "$*" = "--app-socket /owned/state/app.sock move adopted-123 --to here --json --require-app-socket" ] || exit 1
[ "$CMUX_SOCKET_PATH" = "/owned/state/app.sock" ] || exit 2
[ "$ACPMUX_SOCKET" = "/owned/acpmux.sock" ] || exit 3
[ "$CMUX_CHIEF_OWNER_SOCKET" = "/owned/optchat/owner.sock" ] || exit 4
[ -z "$CMUX_CLOUD_ACCESS_TOKEN$CMUX_VM_API_KEY$CMUX_CLOUD_V2_TOKEN$CMUX_TOKEN$CMUX_CLOUD_TEAM$CMUX_CLOUD_API_URL" ] || exit 5
[ "$CMUX_BUILD_SPACE" = "dev:desk" ] || exit 6
printf '%s\n' '{"controlled":"owned"}'
"#,
    );
    let env = std::collections::HashMap::from([
        ("CMUX_BIN".into(), cli.display().to_string()),
        ("CMUX_CHIEF_HOME".into(), root.path().display().to_string()),
        ("CMUX_BUILD_SPACE".into(), "dev:launcher".into()),
        ("CMUX_CLOUD_ACCESS_TOKEN".into(), "unrelated".into()),
        ("CMUX_SOCKET_PATH".into(), "/owned/state/app.sock".into()),
        ("ACPMUX_SOCKET".into(), "/owned/acpmux.sock".into()),
        ("CMUX_CHIEF_OWNER_SOCKET".into(), "/owned/optchat/owner.sock".into()),
    ]);
    let result = crate::tool_env::scope(env, move_now("adopted-123", Place::Local)).await;
    assert_eq!(result["move"]["controlled"], "owned", "{result}");
}
