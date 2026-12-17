//! A Codex turn whose `codex app-server` exited goes on by itself (`hub/auto_resume.rs`).
//!
//! 2026-12-06, one Mac, about 205 working Codex chats: a stray SIGTERM reached every chat's
//! app-server in half a second (54 of them logged "SIGTERM received; closing stdio connection").
//! Each exited cleanly, the bridge answered the open prompt with "codex app-server stopped: it
//! exited", and 201 chats sat `disconnected`, turn failed, `retry` null, until a script sent each
//! a new prompt. A turn of any other harness that loses its process says "agent process closed"
//! and is continued (`agent_revive.rs`); the bridge's words for the same death were read as no
//! cause at all. The fake app-server is tests/fake_codex_app_server.py ("codex-hold").

use super::codex_processes::codex_hub_env;
use super::*;

fn records(hub: &Hub, id: &str, kind: &str) -> Vec<Value> {
    hub.events(id, 0, 10_000)
        .unwrap()
        .into_iter()
        .filter(|e| e.kind == kind)
        .map(|e| e.msg)
        .collect()
}

fn kinds(hub: &Hub, id: &str) -> Vec<String> {
    hub.events(id, 0, 10_000).unwrap().into_iter().map(|e| e.kind).collect()
}

/// Waits (up to 20 s) until `pred` holds.
async fn until(
    hub: &Hub,
    id: &str,
    what: &str,
    trace: Option<&std::path::Path>,
    pred: impl Fn() -> bool,
) {
    for _ in 0..400 {
        if pred() {
            return;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    panic!(
        "never happened: {what}: {:?}; turn_errors={:?}; turn_results={:?}; summary={}; trace={}",
        kinds(hub, id),
        records(hub, id, "turn_error"),
        records(hub, id, "turn_result"),
        hub.session_summary(&hub.resolve(id).unwrap()),
        trace.and_then(|path| std::fs::read_to_string(path).ok()).unwrap_or_default(),
    );
}

/// The pids of the fake app-servers that hold a turn ("codex-hold"), in order.
fn started(pids: &std::path::Path) -> Vec<i32> {
    std::fs::read_to_string(pids)
        .unwrap_or_default()
        .lines()
        .filter_map(|line| line.trim().parse().ok())
        .collect()
}

/// Wait until the fake Codex has persisted the turn it is about to leave active. The
/// `codex-stuck-turn` server exits immediately after its first delta, so the client notification
/// can race process teardown. The persisted snapshot is the state the next app-server resumes.
async fn active_turn_was_recorded(path: &std::path::Path) {
    for _ in 0..400 {
        let active = std::fs::read_to_string(path)
            .unwrap_or_default()
            .lines()
            .filter_map(|line| serde_json::from_str::<Value>(line).ok())
            .any(|snapshot| {
                snapshot["activeTurns"].as_object().is_some_and(|turns| !turns.is_empty())
            });
        if active {
            return;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    panic!("the fake Codex did not record an active turn: {}", path.display());
}

#[tokio::test]
async fn a_codex_turn_whose_app_server_is_terminated_goes_on_by_itself() {
    let scratch = std::env::temp_dir().join(format!("acpmux-cxexit-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(&scratch).unwrap();
    let pids = scratch.join("pids");
    let prompts = scratch.join("prompts");
    let (hub, mut c, root) = codex_hub_env(&[
        ("FAKE_CODEX_APPROVALS", "1"),
        ("FAKE_CODEX_PID", pids.to_str().unwrap()),
        ("FAKE_CODEX_PROMPTS", prompts.to_str().unwrap()),
    ])
    .await;
    hub.config.write().await.auto_resume_delays_ms = Some(vec![50]);
    let s = c.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();

    // A turn at work: the app-server started it, said something and has not ended it.
    c.send(method::SESSION_PROMPT, prompt(&id, "codex-hold", Some("p-hold"))).await;
    c.wait_for(method::SESSION_UPDATE, |p| p["update"]["content"]["text"] == "holding ").await;
    let first = started(&pids);
    assert_eq!(first.len(), 1, "one app-server holds the turn: {first:?}");

    // SIGTERM to the app-server this test started, and to nothing else.
    // SAFETY: kill(2) with the pid the fake app-server of this test wrote at its start.
    assert_eq!(unsafe { libc::kill(first[0], libc::SIGTERM) }, 0);

    // Nobody sends anything: the chat goes on by itself, on a new app-server.
    until(&hub, &id, "the cut turn's continuation ran", None, || {
        records(&hub, &id, "turn_result").len() == 2
    })
    .await;
    let failed = &records(&hub, &id, "turn_error")[0];
    assert_eq!(failed["error"], "codex app-server stopped: it exited", "{failed}");
    assert_eq!(failed["errorKind"], "agent.exited", "{failed}");
    let scheduled = records(&hub, &id, "auto_resume_scheduled");
    assert_eq!(scheduled.len(), 1, "{:?}", kinds(&hub, &id));
    assert_eq!(scheduled[0]["reason"], "agent_exited", "{scheduled:?}");
    let sent: Vec<Value> =
        records(&hub, &id, "user_message").into_iter().map(|m| m["promptId"].clone()).collect();
    assert_eq!(sent, [json!("p-hold"), json!("p-hold~resume-1")], "{:?}", kinds(&hub, &id));
    let resumed = &records(&hub, &id, "user_message")[1];
    assert_eq!(resumed["_meta"]["provenance"]["kind"], "auto_resume", "{resumed}");
    assert!(resumed["text"].as_str().unwrap().contains("agent process exit"), "{resumed}");
    // The app-server that held the turn is gone, and the continuation reached Codex as a turn
    // (of a new app-server: the held one never read another line).
    // SAFETY: kill(2) with signal 0 only asks whether the pid this test ended still runs.
    assert_ne!(unsafe { libc::kill(first[0], 0) }, 0, "the terminated app-server still runs");
    let asked = std::fs::read_to_string(&prompts).unwrap();
    assert!(asked.contains("Your previous turn was cut off"), "{asked}");
    let summary = hub.session_summary(&hub.resolve(&id).unwrap());
    assert_eq!(summary["lastTurn"]["status"], "completed", "{summary}");
    assert_eq!(summary["status"], "ready", "{summary}");
    assert!(summary["retry"].is_null(), "{summary}");

    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
    let _ = std::fs::remove_dir_all(&scratch);
}

#[tokio::test]
async fn a_codex_busy_turn_is_reconciled_and_retried_repeatedly() {
    let scratch = std::env::temp_dir().join(format!("acpmux-cxbusy-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(&scratch).unwrap();
    let active_turns = scratch.join("active-turns");
    let interrupts = scratch.join("interrupts");
    let trace = scratch.join("trace");
    let (hub, mut c, root) = codex_hub_env(&[
        ("FAKE_CODEX_APPROVALS", "1"),
        ("FAKE_CODEX_ACTIVE_TURNS", active_turns.to_str().unwrap()),
        ("FAKE_CODEX_INTERRUPTS", interrupts.to_str().unwrap()),
        ("FAKE_CODEX_TRACE", trace.to_str().unwrap()),
        ("FAKE_CODEX_STUCK_EXIT", "1"),
    ])
    .await;
    hub.config.write().await.auto_resume_delays_ms = Some(vec![50]);
    let s = c.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();

    for prompt_id in ["p-stuck-1", "p-stuck-2"] {
        c.send(method::SESSION_PROMPT, prompt(&id, "codex-stuck-turn", Some(prompt_id))).await;
        active_turn_was_recorded(&active_turns).await;
        let retry_id = format!("{prompt_id}~resume-1");
        until(&hub, &id, "the stuck turn was reconciled and retried", Some(&trace), || {
            records(&hub, &id, "turn_result")
                .iter()
                .any(|result| result["promptId"] == retry_id && result["status"] == "completed")
        })
        .await;
    }

    let interrupt_records: Vec<Value> = std::fs::read_to_string(&interrupts)
        .unwrap_or_default()
        .lines()
        .filter_map(|line| serde_json::from_str(line).ok())
        .collect();
    assert_eq!(interrupt_records.len(), 2, "{interrupt_records:?}");
    assert!(
        interrupt_records.iter().all(|record| {
            record["threadId"].is_string()
                && record["turnId"].is_string()
                && record["turnId"] == record["activeTurnId"]
        }),
        "{interrupt_records:?}"
    );

    let active_snapshot = std::fs::read_to_string(&active_turns)
        .unwrap_or_default()
        .lines()
        .filter_map(|line| serde_json::from_str::<Value>(line).ok())
        .next_back()
        .expect("the fake Codex wrote an active-turn snapshot");
    assert_eq!(
        active_snapshot["activeTurns"].as_object().map_or(0, |turns| turns.len()),
        0,
        "{active_snapshot}"
    );

    let busy_error = "a turn is already running in this session";
    assert!(
        records(&hub, &id, "turn_error").iter().all(|error| {
            error["error"].as_str().is_none_or(|message| !message.contains(busy_error))
        }),
        "{:?}",
        records(&hub, &id, "turn_error")
    );
    let summary = hub.session_summary(&hub.resolve(&id).unwrap());
    assert_eq!(summary["lastTurn"]["status"], "completed", "{summary}");
    assert_eq!(summary["status"], "ready", "{summary}");
    assert!(summary["retry"].is_null(), "{summary}");

    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
    let _ = std::fs::remove_dir_all(&scratch);
}
