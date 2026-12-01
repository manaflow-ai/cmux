//! The acpmux MCP server's guest mode: its tools and the `new` and `machines` calls.

use super::*;

fn names(tools: &Value) -> Vec<String> {
    crate::mcp_hint::names(tools).map(str::to_owned).collect()
}

#[test]
fn a_guest_gets_the_tools_that_need_no_session_and_new_and_machines() {
    assert_eq!(
        names(&tools(&tools_with_artifacts(false))),
        ["send", "ls", "last", "info", "search", "send_status", "machines", "new"]
    );
    let signed_in = names(&tools(&tools_with_artifacts(true)));
    for artifact in artifacts::TOOLS {
        assert!(signed_in.iter().any(|n| n == artifact), "{artifact}: {signed_in:?}");
    }
    for session_bound in [
        "inbox_read",
        "bg_start",
        "goal_set",
        "tripwire_declare",
        "wrap_up",
        "watch_add",
        "machine_info",
    ] {
        assert!(!signed_in.iter().any(|n| n == session_bound), "{session_bound}");
    }
}

#[test]
fn every_guest_tool_has_a_schema_and_the_steer_names_new() {
    for tool in tools(&tools_with_artifacts(true)).as_array().unwrap() {
        assert!(tool["inputSchema"]["type"] == "object", "{tool}");
        assert!(!tool["description"].as_str().unwrap_or_default().is_empty(), "{tool}");
    }
    assert!(STEER.contains("new starts a session"));
    assert!(STEER.len() < 2048, "Claude Code may cut instructions past 2048 characters");
}

#[test]
fn new_runs_acpmux_new_detached_with_the_apps_origin() {
    let (name, argv, prompt) = new_argv(
        "claude-desktop",
        &json!({"prompt": "fix the flaky test", "harness": "codex", "machine": "auto", "folder": "~/src/app", "name": "Flaky test fix"}),
    )
    .unwrap();
    assert_eq!(name, "flaky-test-fix");
    assert_eq!(prompt, "fix the flaky test");
    assert_eq!(
        argv,
        [
            "--json",
            "new",
            "--detach",
            "--name",
            "flaky-test-fix",
            "--model",
            "codex",
            "--machine",
            "auto",
            "--cwd",
            "~/src/app",
            "--policy",
            "ask",
            "--require-asking",
            "--tag",
            "origin=claude-desktop",
            "--from",
            "Claude desktop",
            "--prompt-file",
            "-",
        ]
    );
    let (name, argv, prompt) =
        new_argv("codex", &json!({"prompt": "-rf look", "showInCmux": true})).unwrap();
    assert!(name.starts_with("codex-"), "{name}");
    let group = argv.iter().position(|a| a == "--group").unwrap();
    assert_eq!(argv[group + 1], "Codex desktop and CLI");
    // The prompt goes on stdin, never into argv, so one that looks like a flag stays the prompt.
    assert_eq!(prompt, "-rf look");
    assert!(!argv.iter().any(|a| a == "-rf look"), "{argv:?}");
}

/// Review F1 (#39320): a guest is not the person, so every session it starts asks before each
/// change, Claude and Codex alike, on this machine, a paired machine or a Cloud machine.
#[test]
fn every_session_a_guest_starts_asks_before_it_acts() {
    let policy = |argv: &[String]| {
        let at = argv.iter().position(|a| a == "--policy").expect("a --policy");
        argv[at + 1].clone()
    };
    let harnesses = [None, Some("claude"), Some("claude/opus"), Some("codex"), Some("codex/x")];
    let machines = [None, Some("local"), Some("auto"), Some("mac-mini"), Some("cloud-1")];
    for harness in harnesses {
        for machine in machines {
            let mut args = json!({"prompt": "run the tests"});
            if let Some(h) = harness {
                args["harness"] = json!(h);
            }
            if let Some(m) = machine {
                args["machine"] = json!(m);
            }
            let (_, argv, _) = new_argv("claude-code", &args).unwrap();
            assert_eq!(policy(&argv), "ask", "{harness:?} on {machine:?}: {argv:?}");
            assert!(argv.iter().any(|a| a == "--require-asking"), "{argv:?}");
            assert!(!argv.iter().any(|a| a == "--mode"), "{argv:?}");
            let model = argv.iter().position(|a| a == "--model").unwrap();
            assert_eq!(argv[model + 1], harness.unwrap_or("claude"));
        }
    }
    // A harness the hub cannot hold to asking is refused, not started.
    // Exact names only: `codex-acp` (the legacy adapter), `claude-foo` and the like are refused.
    let refused = ["opencode", "pi", "gemini/2.5", "codex-acp", "claude-foo", "codexx/y"];
    for harness in refused {
        let e = new_argv("codex", &json!({"prompt": "x", "harness": harness})).unwrap_err();
        assert!(e.contains("cannot be held to asking"), "{harness}: {e}");
    }
}

/// Review F1 (#39320): a guest's `new` delivers its task as the app's message, never as the
/// person's words. The CLI it runs declares a guest at `initialize`, so the daemon's
/// `owner_terminal` refuses it, and its first prompt names the app (`fromAgent`), which the
/// session's agent reads beside it.
#[test]
fn a_guest_new_is_the_apps_message_and_never_the_owners_terminal_send() {
    let env = child_env("claude-desktop");
    let get = |key: &str| env.iter().find(|(k, _)| *k == key).map(|(_, v)| v.clone());
    assert_eq!(get(crate::desktop_link::GUEST_ENV), Some(Some("claude-desktop".to_owned())));
    for session in
        [SESSION_ENV, crate::hub::person::CALLER_TOKEN_ENV, crate::hub::person::CALLER_SOCKET_ENV]
    {
        assert_eq!(get(session), Some(None), "{session} is removed: a guest is no session");
    }
    // The child's own declaration: no terminal, so never the owner's.
    let mut mux = serde_json::Map::new();
    crate::cli_caller::declare(&mut mux, |key| get(key).flatten());
    let hello = json!({"clientInfo": {"name": "acpmux-cli"}, "_meta": {"acpmux": mux}});
    let declared = crate::cli_caller::of_initialize(&hello).unwrap();
    assert!(!declared.may_be_owner_terminal(), "{declared:?}");

    // Its first prompt names the app as its sender.
    let apps = [("claude-desktop", "Claude desktop"), ("codex", "Codex desktop and CLI")];
    for (app, label) in apps {
        let (_, argv, _) = new_argv(app, &json!({"prompt": "fix it"})).unwrap();
        let from = argv.iter().position(|a| a == "--from").unwrap();
        assert_eq!(argv.get(from + 1).map(String::as_str), Some(label), "{argv:?}");
        let cli = <crate::cli::command::Cli as clap::Parser>::try_parse_from(
            std::iter::once("acpmux").chain(argv.iter().map(String::as_str)),
        );
        let new = match cli.ok().and_then(|c| c.command) {
            Some(crate::cli::command::Command::New(new)) => new,
            _ => panic!("the CLI does not take the guest's argv: {argv:?}"),
        };
        assert_eq!(new.from.as_deref(), Some(label));
    }
    let mut prompt = crate::cli::output::PromptId::new(None);
    prompt.from_agent = Some("Claude desktop".to_owned());
    let params = prompt.params("s1", "fix it", false, None);
    assert_eq!(params.pointer("/_meta/acpmux/fromAgent"), Some(&json!("Claude desktop")));
}

#[test]
fn new_refuses_no_prompt_and_a_value_that_is_a_flag() {
    assert_eq!(new_argv("codex", &json!({})).unwrap_err(), "prompt is required");
    assert_eq!(new_argv("codex", &json!({"prompt": "  "})).unwrap_err(), "prompt is required");
    let e = new_argv("codex", &json!({"prompt": "x", "machine": "--force-admit"})).unwrap_err();
    assert!(e.contains("machine may not start with -"), "{e}");
    let e = new_argv("codex", &json!({"prompt": "x", "name": "--reuse"})).unwrap_err();
    assert!(e.contains("name may not start with -"), "{e}");
}

#[test]
fn new_answers_with_the_sessions_link() {
    let record = json!({
        "sessionId": "mac-mini/s-1",
        "name": "flaky-test-fix",
        "peer": "mac-mini",
        "harness": "claude-opus",
        "agentSessionId": "0f1e2d3c-0000-4000-8000-000000000001",
    });
    let result = new_result("flaky test fix", &record);
    let link = result["structuredContent"]["link"].as_str().unwrap();
    assert_eq!(
        link,
        "https://cmux.com/deeplink/agent?harness=claude&session=0f1e2d3c-0000-4000-8000-000000000001&host=mac-mini&name=flaky-test-fix"
    );
    assert!(text_of(&result).contains("Started flaky-test-fix on mac-mini"));
    assert_eq!(result["structuredContent"]["machine"], "mac-mini");

    let starting = new_result("x", &json!({"sessionId": "s-2", "name": "x"}));
    assert!(text_of(&starting).contains("cmux NEXT's chat list"));
    assert!(starting["structuredContent"].get("link").is_none());
}

#[test]
fn machines_reads_one_line_each_this_machine_first() {
    let list = json!({"peers": [
        {"name": "laptop", "connected": true, "link": "connected", "health": {"os": "macos", "liveSessions": 23, "load": [1.0]}, "paths": []},
        {"name": "cloud-1", "connected": false, "link": "down", "health": null},
    ]});
    let rows = machine_rows(&list);
    assert_eq!(
        rows[0],
        json!({"name": "laptop", "connected": true, "link": "connected", "os": "macos", "liveSessions": 23})
    );
    assert_eq!(
        machines_text(&rows),
        "this machine  [local]\nlaptop  [connected]  23 live sessions\ncloud-1  [down]"
    );
    assert_eq!(machines_text(&machine_rows(&json!({"peers": []}))), "this machine  [local]");
}

/// A connected machine the pick passes over says so in `machines`, with why; one reached only
/// through the hub says that too (2026-11-29: cmux23 read only `connected`).
#[test]
fn machines_says_which_connected_machine_is_not_placeable() {
    let list = json!({"peers": [
        {"name": "cmux23", "connected": true, "link": "connected", "via": "hub",
         "pickPassesOver": "start refused: boom 60s ago; tried again in 9 min"},
        {"name": "lane-1", "connected": true, "link": "connected", "via": "hub"},
    ]});
    let rows = machine_rows(&list);
    assert_eq!(rows[0]["placeable"], false);
    assert_eq!(rows[1].get("placeable"), None);
    assert_eq!(
        machines_text(&rows),
        "this machine  [local]\ncmux23  [connected, via hub]  (not placeable now: start refused: \
         boom 60s ago; tried again in 9 min)\nlane-1  [connected, via hub]"
    );
}

fn text_of(result: &Value) -> String {
    result["content"][0]["text"].as_str().unwrap_or_default().to_owned()
}

/// "`starting: true` with no sessionId is not a valid answer": a `new` whose start gave no id in
/// time is a refusal that names why (lane-b, 2026-11-29: `{"name":
/// "cmux-hosted-full-base-red","starting":true}` read as started, and two sends followed it).
#[test]
fn a_new_with_no_session_id_is_a_refusal_not_starting() {
    let file = std::path::Path::new("/tmp/new-outcomes/cmux-hosted-full-base-red.json");
    let late = no_session_id("cmux-hosted-full-base-red", file, Duration::from_secs(50));
    assert_eq!(late["isError"], true);
    assert!(late["structuredContent"].get("starting").is_none(), "{late}");
    assert_eq!(late["structuredContent"]["reason"], "new.no_session_id");
    let text = text_of(&late);
    assert!(text.contains("was not started") && text.contains("50 s"), "{text}");
}

fn output_of(script: &str) -> std::io::Result<std::process::Output> {
    std::process::Command::new("/bin/sh").args(["-c", script]).output()
}

/// A named `new` whose hub start outlasts the tool's wait (fs-agent-lane-47: `{"name": ..,
/// "starting": true}`, no session id, no session ever, sends dead-lettered) must say it is not
/// judged yet and where its outcome lands, never read as a start that worked.
#[test]
fn a_new_past_the_wait_is_not_confirmed_and_names_where_its_outcome_lands() {
    let file = std::path::Path::new("/tmp/new-outcomes/cmux-hosted-full-base-red.json");
    let result = no_session_id("cmux-hosted-full-base-red", file, Duration::from_secs(50));
    let text = text_of(&result);
    assert!(text.contains("could not judge it yet"), "{text}");
    assert!(text.contains(&file.display().to_string()), "{text}");
    assert_eq!(result["structuredContent"]["sessionId"], Value::Null);
    assert_eq!(result["structuredContent"]["outcome"], json!(file.display().to_string()));

    let started = late_outcome(&output_of(r#"printf '{"sessionId":"s-1","name":"n"}'"#));
    assert_eq!(
        (started["state"].as_str(), started["sessionId"].as_str()),
        (Some("started"), Some("s-1"))
    );
    let no_id = late_outcome(&output_of(r#"printf '{"name":"n","starting":true}'"#));
    assert_eq!(no_id["state"], json!("failed"));
    let refused = late_outcome(&output_of("echo 'mesh.unknown_recipient: 404' >&2; exit 1"));
    assert_eq!(refused["state"], json!("failed"));
    assert_eq!(refused["why"], json!("mesh.unknown_recipient: 404"));
}

/// The start keeps running past the wait, and its end is written where the answer said.
#[tokio::test]
async fn a_late_new_writes_pending_then_how_it_ended() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("late.json");
    let mut command = cmux_process::Command::new("/bin/sh");
    command.args(["-c", r#"sleep 1; printf '{"sessionId":"s-late"}'"#]);
    let out = run_bounded_noting(
        command,
        "sh",
        &[],
        None,
        Duration::from_millis(100),
        Some(file.clone()),
    )
    .await;
    assert!(matches!(out, Err(CliError::Late)));
    let read = || serde_json::from_slice::<Value>(&std::fs::read(&file).unwrap()).unwrap();
    assert_eq!(read()["state"], json!("pending"));
    for _ in 0..100 {
        if read()["state"] == json!("started") {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert_eq!(read()["sessionId"], json!("s-late"));
}
