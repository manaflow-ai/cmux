//! The chat's own start tools: their list, argv and params.

use super::*;

#[test]
fn a_sessions_chat_lists_the_start_tools_once() {
    let all = super::super::tools();
    let names: Vec<&str> = crate::mcp_hint::names(&all).collect();
    for tool in TOOLS {
        assert_eq!(names.iter().filter(|n| *n == tool).count(), 1, "{tool}: {names:?}");
    }
    for tool in tools() {
        assert_eq!(tool["inputSchema"]["type"], "object", "{tool}");
    }
}

#[test]
fn new_runs_acpmux_new_detached_in_the_sessions_own_policy() {
    let (name, argv, prompt) = new_argv(&json!({
        "prompt": "run the suite",
        "machine": "cosmic-gray",
        "harness": "claude/opus",
        "folder": "~/src/app",
        "name": "Suite run",
    }))
    .unwrap();
    assert_eq!(name, "suite-run");
    assert_eq!(prompt, "run the suite");
    assert_eq!(
        argv,
        [
            "--json",
            "new",
            "--detach",
            "--name",
            "suite-run",
            "--model",
            "claude/opus",
            "--machine",
            "cosmic-gray",
            "--cwd",
            "~/src/app",
            "--prompt-file",
            "-"
        ]
    );
    // The session's CLI decides the policy, as from its shell: no forced `ask`, unlike a guest.
    assert!(!argv.iter().any(|w| w == "--policy" || w == "--require-asking"));
}

#[test]
fn new_refuses_no_prompt_and_a_word_that_reads_as_a_flag() {
    assert!(new_argv(&json!({})).is_err());
    assert!(new_argv(&json!({"prompt": "  "})).is_err());
    for key in ["machine", "harness", "folder", "name"] {
        let err = new_argv(&json!({"prompt": "x", key: "--policy=bypass"})).unwrap_err();
        assert!(err.contains(key), "{err}");
    }
    let (name, argv, _) = new_argv(&json!({"prompt": "x"})).unwrap();
    assert!(name.starts_with("chat-"), "{name}");
    assert!(!argv.iter().any(|w| w == "--machine"));
}

#[test]
fn fork_sends_what_acpmux_session_fork_sends() {
    let p = fork_params(
        "cosmic-gray/01abc",
        &json!({"chat": "cosmic-gray/coord", "name": "coord-alt", "folder": "/tmp/x", "harness": "codex"}),
    );
    assert_eq!(
        p,
        json!({
            "sessionId": "cosmic-gray/01abc",
            "mcpServers": [],
            "_meta": {"acpmux": {"name": "coord-alt", "harness": "codex"}},
            "cwd": "/tmp/x",
        })
    );
    assert_eq!(
        fork_params("x", &json!({"chat": "x"})),
        json!({"sessionId": "x", "mcpServers": [], "_meta": {"acpmux": {}}})
    );
}

#[test]
fn machine_start_resumes_a_named_machine_or_makes_a_new_one() {
    assert_eq!(
        machine_start_argv(&json!({"machine": "dev-box", "size": "large"})).unwrap(),
        ["vm", "resume", "dev-box", "--json"]
    );
    assert_eq!(
        machine_start_argv(&json!({"name": "ci", "size": "large", "repo": "o/r@main"})).unwrap(),
        ["vm", "new", "--name", "ci", "--size", "large", "--repo", "o/r@main", "--json"]
    );
    assert_eq!(machine_start_argv(&json!({})).unwrap(), ["vm", "new", "--json"]);
    assert!(machine_start_argv(&json!({"machine": "-rf"})).is_err());
}

/// In the daemon's gateway the chat's env (its caller token among it) lives only in the request's
/// `tool_env` scope, never the process env: a `new` the chat runs must still carry it, or the CLI
/// declares itself the person's terminal and the new chat has no parent, so its starter's later
/// action waits for the result deadline instead of waking it.
#[tokio::test]
async fn new_runs_its_cli_with_the_chats_scoped_caller_token() {
    let token = crate::person_tokens::CALLER_TOKEN_ENV;
    let script = format!("printf %s \"${token}\"");
    let me = crate::self_command::SelfCommand::new(
        "/bin/sh".into(),
        vec!["-c".into(), script.into(), "sh".into()],
    );
    let env = std::collections::HashMap::from([(token.to_owned(), "chat-token".to_owned())]);
    let out =
        crate::tool_env::scope(env, run_cli(&me, &[], None, Duration::from_secs(10), None)).await;
    let Ok(out) = out else { panic!("the child did not run") };
    assert_eq!(out, "chat-token", "the child ran without the chat's caller token");
}

/// A start `new` stopped waiting on tells its starter how it ended, from the outcome its file
/// holds: the session id it started with, or why it did not start.
#[test]
fn a_late_start_tells_its_starter_its_id_or_why_it_failed() {
    let started = json!({"state": "started", "sessionId": "01ab"});
    assert_eq!(late_start_message("lane", &started), "lane started late: its id is 01ab.");
    let failed = json!({"state": "failed", "why": "no room at the lane cap"});
    assert_eq!(late_start_message("lane", &failed), "lane did not start: no room at the lane cap");
    let no_id = json!({"state": "failed", "why": "the start ended with no session id"});
    assert!(late_start_message("lane", &no_id).starts_with("lane did not start"));
}

/// A late end runs the caller's word once, with the outcome the file got.
#[tokio::test]
async fn a_late_end_is_handed_to_its_teller_with_the_files_outcome() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("lane.json");
    let (tx, rx) = std::sync::mpsc::channel();
    let told: OnLateEnd = Box::new(move |outcome: &Value| tx.send(outcome.clone()).unwrap());
    let mut command = cmux_process::Command::new("sh");
    command.args(["-c", "sleep 1; echo '{\"sessionId\":\"01ab\"}'"]);
    let argv = ["new".to_owned()];
    let out = run_bounded_telling(
        command,
        "sh",
        &argv,
        None,
        Duration::from_millis(50),
        Some((path.clone(), Some(told))),
    )
    .await;
    assert!(matches!(out, Err(CliError::Late)), "the wait ended first");
    let outcome = tokio::task::spawn_blocking(move || rx.recv_timeout(Duration::from_secs(20)))
        .await
        .unwrap()
        .expect("the teller ran");
    assert_eq!(outcome["state"], "started", "{outcome}");
    assert_eq!(outcome["sessionId"], "01ab", "{outcome}");
    let file: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    assert_eq!(file, outcome, "the teller got what the file holds");
}

#[cfg(unix)]
#[tokio::test]
async fn a_chief_gateway_starts_a_machine_with_only_its_owners_scope() {
    let root = tempfile::tempdir().unwrap();
    let cli = root.path().join("cmux");
    std::fs::create_dir(root.path().join("tui")).unwrap();
    std::fs::write(root.path().join("tui/build-space"), "dev:desk").unwrap();
    crate::test_exec::write_executable(
        &cli,
        r#"#!/bin/sh
[ "$*" = "--app-socket /owner.sock vm --require-app-socket resume owned --json" ] || exit 1
[ "$CMUX_SOCKET_PATH" = "/owner.sock" ] || exit 2
[ -z "$CMUX_CLOUD_ACCESS_TOKEN$CMUX_TOKEN$CMUX_VM_API_KEY$CMUX_CLOUD_V2_TOKEN$CMUX_CLOUD_V2_TEAM" ] || exit 3
[ "$CMUX_BUILD_SPACE" = "dev:desk" ] || exit 4
[ -z "$CMUX_VM_CONFIG$CMUX_VM_DEFAULT_CONFIG$CMUX_VM_BASE_URL$CMUX_VM_TEAM_ID$CMUX_PLATFORM_ORIGIN" ] || exit 5
printf '%s\n' '{"name":"verified"}'
"#,
    );
    let env = std::collections::HashMap::from([
        ("CMUX_BIN".into(), cli.display().to_string()),
        ("CMUX_CHIEF_HOME".into(), root.path().display().to_string()),
        ("CMUX_CHIEF_OWNER_SOCKET".into(), "/optchat/owner.sock".into()),
        ("CMUX_SOCKET_PATH".into(), "/owner.sock".into()),
        ("CMUX_CLOUD_V2_TEAM".into(), "wrong".into()),
    ]);
    let answer = crate::tool_env::scope(env, machine_start(&json!({"machine":"owned"}))).await;
    assert_eq!(answer["structuredContent"]["machine"], "verified", "{answer}");
}
