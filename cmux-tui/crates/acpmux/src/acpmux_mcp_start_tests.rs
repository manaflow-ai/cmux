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
    let out = crate::tool_env::scope(env, run_cli(&me, &[], None, Duration::from_secs(10))).await;
    let Ok(out) = out else { panic!("the child did not run") };
    assert_eq!(out, "chat-token", "the child ran without the chat's caller token");
}

/// A start `new` stopped waiting on tells its starter how it ended, once: its id when the answer
/// had none, why it failed, or that it never ended. A start whose id the answer gave says nothing.
#[test]
fn a_late_start_tells_its_starter_its_id_or_why_it_failed() {
    let ok = r#"{"sessionId": "01ab", "name": "lane"}"#.to_owned();
    assert_eq!(
        late_start_message("lane", Some(Ok(ok.clone())), false).as_deref(),
        Some("lane started late: its id is 01ab.")
    );
    assert_eq!(late_start_message("lane", Some(Ok(ok)), true), None, "the answer had the id");
    let failed = late_start_message(
        "lane",
        Some(Err(CliError::Failed("acpmux new failed (exit status: 1): no room".into()))),
        true,
    )
    .unwrap();
    assert!(failed.starts_with("lane did not start: ") && failed.contains("no room"), "{failed}");
    let empty = late_start_message("lane", Some(Ok("{}".into())), false).unwrap();
    assert!(empty.starts_with("lane did not start"), "{empty}");
    let never = late_start_message("lane", None, true).unwrap();
    assert!(never.contains("has not started after 15 min"), "{never}");
}

/// The answer to a start past the wait gives the chat's id when it exists, and says a message
/// follows either way.
#[test]
fn a_still_starting_answer_carries_the_id_once_the_chat_exists() {
    let found = still_starting("lane", Some("01ab"));
    assert_eq!(found["structuredContent"]["sessionId"], "01ab", "{found}");
    assert_eq!(found["structuredContent"]["starting"], true);
    let none = still_starting("lane", None);
    assert!(none["structuredContent"].get("sessionId").is_none(), "{none}");
    assert!(none.to_string().contains("A message here gives its id"), "{none}");
}
