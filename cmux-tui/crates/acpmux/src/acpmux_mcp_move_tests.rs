use super::*;

fn caller(id: Option<&str>, name: Option<&str>) -> CallerIdentity {
    CallerIdentity { id: id.map(str::to_owned), name: name.map(str::to_owned) }
}

#[test]
fn move_chat_tool_schema_exposes_mac_auto_local_and_cloud_targets() {
    let def = tool();
    assert_eq!(def["name"], "move_chat");
    assert_eq!(def["inputSchema"]["required"], json!(["target"]));
    let props = def["inputSchema"]["properties"].as_object().unwrap();
    for key in ["target", "chat", "from", "dryRun", "carryChanges", "interrupt", "cwd"] {
        assert!(props.contains_key(key), "missing schema field {key}");
    }
}

#[test]
fn parse_plan_defaults_to_self_move_and_normalizes_targets() {
    let me = caller(Some("s-self-1"), Some("my-chat"));
    let plan = parse_plan(&json!({"target": "peer-mac"}), &me).unwrap();
    assert_eq!(plan.chat, "s-self-1");
    assert_eq!(plan.target, "peer-mac");
    assert!(plan.self_move);
    assert!(plan.carry_changes);
    assert!(!plan.dry_run);

    // Explicit self id or self name also marks self_move = true.
    let by_name = parse_plan(&json!({"target": "auto", "chat": "my-chat"}), &me).unwrap();
    assert!(by_name.self_move);
    assert_eq!(by_name.target, "auto");

    // Moving a different chat marks self_move = false.
    let child = parse_plan(&json!({"target": "here", "chat": "worker-2", "from": "peer-mac"}), &me)
        .unwrap();
    assert!(!child.self_move);
    assert_eq!(child.target, "local");
    assert_eq!(child.from.as_deref(), Some("peer-mac"));

    // Outside a session without explicit chat fails closed.
    assert!(parse_plan(&json!({"target": "peer-mac"}), &caller(None, None)).is_err());
    // Flag-shaped values are rejected.
    assert!(parse_plan(&json!({"target": "--evil"}), &me).is_err());
    assert!(parse_plan(&json!({"target": "peer-mac", "chat": "-rf"}), &me).is_err());
}

#[test]
fn acpmux_and_cloud_argv_builders_preserve_safety_and_self_move_handoff() {
    let me = caller(Some("s-self-1"), None);
    let self_plan =
        parse_plan(&json!({"target": "peer-mac", "cwd": "/work/repo", "interrupt": true}), &me)
            .unwrap();
    assert!(!uses_cmux_cloud_route(&self_plan.target, self_plan.from.as_deref()));

    let preflight = acpmux_move_argv(&self_plan, true, false);
    assert_eq!(
        preflight,
        [
            "--json",
            "session",
            "move",
            "s-self-1",
            "--machine",
            "peer-mac",
            "--cwd",
            "/work/repo",
            "--carry-changes",
            "--dry-run"
        ]
    );

    // Self-move handoff uses --after-turn (never --interrupt) so the turn completes cleanly.
    let handoff = acpmux_move_argv(&self_plan, false, true);
    assert!(handoff.iter().any(|w| w == "--after-turn"));
    assert!(!handoff.iter().any(|w| w == "--interrupt"));

    // Moving another chat with leave-dirty + interrupt passes both cleanly.
    let other_plan = parse_plan(
        &json!({
            "target": "local",
            "chat": "worker-9",
            "from": "peer-mac",
            "carryChanges": false,
            "interrupt": true
        }),
        &me,
    )
    .unwrap();
    assert!(!uses_cmux_cloud_route(&other_plan.target, other_plan.from.as_deref()));
    let other_argv = acpmux_move_argv(&other_plan, false, false);
    assert_eq!(
        other_argv,
        [
            "--json",
            "session",
            "move",
            "worker-9",
            "--machine",
            "local",
            "--from",
            "peer-mac",
            "--leave-dirty",
            "--interrupt"
        ]
    );

    // Cloud and local-without-from route through `cmux chat move`.
    assert!(uses_cmux_cloud_route("cloud", None));
    assert!(uses_cmux_cloud_route("local", None));
    let cloud_plan = parse_plan(&json!({"target": "cloud", "dryRun": true}), &me).unwrap();
    assert_eq!(
        cmux_cloud_argv(&cloud_plan, true),
        ["chat", "move", "s-self-1", "--to", "cloud", "--json", "--dry-run"]
    );
}

#[test]
fn outcome_parsers_surface_auth_refusals_and_structured_move_fields() {
    let auth_err = extract_move_row(
        &json!({
            "moves": [{
                "sessionId": "s-1",
                "errorCode": "transfer.auth",
                "error": "harness \"codex\" is signed out on this machine"
            }],
            "failed": 1
        })
        .to_string(),
    )
    .unwrap_err();
    assert!(auth_err.starts_with("transfer.auth:"), "{auth_err}");

    let row = extract_move_row(
        &json!({
            "moves": [{
                "sessionId": "s-1",
                "targetSessionId": "s-1",
                "host": "peer-mac",
                "cwd": "/Users/dev/work",
                "moved": true,
                "reachable": true,
                "carried": {"staged": 1, "unstaged": 2, "untracked": 3},
                "preflight": {"dirty": true},
                "envLacking": []
            }],
            "failed": 0
        })
        .to_string(),
    )
    .unwrap();

    let me = caller(Some("s-1"), None);
    let self_plan = parse_plan(&json!({"target": "auto"}), &me).unwrap();
    let preflight_res = format_preflight_result(&self_plan, &row);
    assert_eq!(preflight_res["isError"], false);
    assert_eq!(preflight_res["structuredContent"]["movedTo"], "peer-mac");
    assert_eq!(preflight_res["structuredContent"]["dirty"], true);
    assert_eq!(preflight_res["structuredContent"]["seamRestored"], true);

    let scheduled = format_scheduled_self_move(&self_plan, &row);
    assert_eq!(scheduled["structuredContent"]["status"], "scheduled");
    assert_eq!(scheduled["structuredContent"]["afterTurn"], true);
    assert_eq!(scheduled["structuredContent"]["selfMove"], true);
    assert_eq!(scheduled["structuredContent"]["movedTo"], "peer-mac");

    let other_plan = parse_plan(&json!({"target": "peer-mac", "chat": "s-2"}), &me).unwrap();
    let moved = format_moved_result(&other_plan, &row);
    assert_eq!(moved["structuredContent"]["status"], "moved");
    assert_eq!(moved["structuredContent"]["movedTo"], "peer-mac");
    assert_eq!(moved["structuredContent"]["carriedFiles"], 6);
    assert_eq!(moved["structuredContent"]["seamRestored"], true);
}
