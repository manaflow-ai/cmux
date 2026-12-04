//! Model and effort (Lawrence, 2026-12-02: agy sessions resumed on Claude
//! Opus 5.5 instead of Gemini 4 Neon (High)): the resume command a session
//! reports names the model, the effort and the permission flag it runs
//! with, from its hook payload or its own flags, so a resume never falls
//! back to the CLI's current default.

use super::*;

/// The resume argv `cli` reports when started with `flags` and a start
/// payload holding `extra` besides its session id, and its ledger start line.
fn reported(
    cli: &str,
    id_key: &str,
    session: &str,
    flags: &[&str],
    extra: serde_json::Value,
) -> (Vec<String>, serde_json::Value) {
    let _exclusive = exclusive_process_test();
    let harness = resume_harness(&format!("model-{cli}"), None, None);
    let pane = new_pane(&harness, cli);
    let go = harness.dir.join(format!("go-{cli}"));
    let mut start_payload = serde_json::json!({id_key: session, "source": "startup"});
    if let (Some(payload), Some(extra)) = (start_payload.as_object_mut(), extra.as_object()) {
        payload.extend(extra.clone());
    }
    let end_payload = serde_json::json!({id_key: session, "reason": "other"});
    send_line(
        &harness.socket,
        pane.surface,
        &format!(
            "fake-agent-cli {cli} SessionStart SessionEnd '{start_payload}' '{end_payload}' '{}' {}",
            go.display(),
            flags.join(" ")
        ),
    );
    let held =
        wait_records(&harness, &pane.terminal_id, &format!("{cli} reported no resume"), |held| {
            held.len() == 1
        });
    let deadline = Instant::now() + test_timeout(Duration::from_secs(10));
    let line = loop {
        if let Some(line) =
            ledger_lines(&harness, session).into_iter().find(|line| line["event"] == "start")
        {
            break line;
        }
        assert!(Instant::now() < deadline, "{cli}: no ledger start line");
        std::thread::sleep(Duration::from_millis(50));
    };
    fs::write(&go, "").unwrap();
    (held.first().map(argv_of).unwrap_or_default(), line)
}

/// agy started with its model, effort and permission flags resumes with
/// all three.
#[test]
fn an_agy_resume_keeps_the_model_effort_and_permission_flags_it_started_with() {
    let session = "a12907f0-4506-48bd-abec-f72c05ac2b51";
    let (argv, line) = reported(
        "antigravity",
        "conversation_id",
        session,
        &["--dangerously-skip-permissions", "--model", "gemini-4-neon-high", "--effort", "high"],
        serde_json::json!({}),
    );
    assert_eq!(
        argv,
        [
            "agy",
            "--conversation",
            session,
            "--model",
            "gemini-4-neon-high",
            "--effort",
            "high",
            "--dangerously-skip-permissions"
        ],
    );
    assert_eq!(line["model"], "gemini-4-neon-high", "{line}");
    assert_eq!(line["effort"], "high", "{line}");
}

/// A model and effort in the hook payload (picked in the session, not on
/// its command line) are on the resume too.
#[test]
fn a_model_and_effort_in_the_hook_payload_are_on_the_resume() {
    let session = "6b0f2a1c-5d3e-4f7a-9b8c-0d1e2f3a4b5c";
    let (argv, _) = reported(
        "claude",
        "session_id",
        session,
        &[],
        serde_json::json!({"model": "claude-opus-5-5", "effort": "high"}),
    );
    assert_eq!(
        argv,
        ["claude", "--resume", session, "--model", "claude-opus-5-5", "--effort", "high"]
    );
}

/// codex takes its effort as a config value: `-c model_reasoning_effort=`.
#[test]
fn a_codex_resume_keeps_its_model_and_reasoning_effort() {
    let session = "019ad3f0-1111-7222-8333-944455556666";
    let (argv, _) = reported(
        "codex",
        "session_id",
        session,
        &["-m", "gpt-5.5", "-c", "model_reasoning_effort=xhigh", "--yolo"],
        serde_json::json!({}),
    );
    assert_eq!(
        argv,
        [
            "codex",
            "resume",
            session,
            "--model",
            "gpt-5.5",
            "-c",
            "model_reasoning_effort=xhigh",
            "--yolo"
        ]
    );
}
