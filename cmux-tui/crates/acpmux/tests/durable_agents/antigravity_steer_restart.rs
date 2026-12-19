//! Antigravity (`agy acp`) steers mid-turn by resolving the earlier `session/prompt` immediately
//! with `stopReason: "end_turn"` while continuing the running turn under the new steer prompt
//! (`hub/steer_end.rs` `HandoffSteer`). Across a daemon restart (`host_adopted`), the adopted
//! controller must neither treat that earlier handoff `end_turn` as the turn's end while a newer
//! steer is still unanswered, nor drop the recovered prompt out of `HandoffSteer` so that a
//! post-adoption steer ends the turn early and traps the real reply in an unclosed
//! `background_turn`.

use super::*;

fn fake_agy() -> &'static str {
    acpmux::manifest_path("/tests/fake_agy.py")
}

fn agy_daemon(tag: &str) -> Daemon {
    let mut daemon = Daemon::with_env(tag, "approve-all", &[]);
    daemon.sigterm();
    let record = daemon.home.join("agy-record");
    let logs = daemon.home.join("agy-logs");
    let argv = vec![
        "/usr/bin/env".to_owned(),
        format!("FAKE_AGY_RECORD={}", record.display()),
        format!("FAKE_AGY_LOGS={}", logs.display()),
        "FAKE_AGY_NO_LOG=1".to_owned(),
        "FAKE_AGY_STEER=1".to_owned(),
        "python3".to_owned(),
        fake_agy().to_owned(),
    ];
    std::fs::write(
        daemon.home.join("config.json"),
        json!({
            "harnesses": {"fakeagy": {"argv": argv}},
            "defaultHarness": "fakeagy",
            "permissionPolicy": "approve-all"
        })
        .to_string(),
    )
    .unwrap();
    daemon.start();
    daemon
}

fn kind_events(daemon: &Daemon, session: &str, kind: &str) -> Vec<Value> {
    daemon.events(session).into_iter().filter(|e| e["dir"] == "mux" && e["kind"] == kind).collect()
}

fn done_chunk(e: &Value, tail: &str) -> bool {
    let Some(text) = e["msg"].pointer("/params/update/content/text").and_then(Value::as_str) else {
        return false;
    };
    e["kind"] == "agent_message_chunk" && text.starts_with("done:go") && text.ends_with(tail)
}

fn wait_turn_result(daemon: &Daemon, session: &str) -> Vec<Value> {
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        let ended = kind_events(daemon, session, "turn_result");
        if !ended.is_empty() || Instant::now() > deadline {
            return ended;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
}

/// Restarting the daemon after an Antigravity steer handoff (where the first `session/prompt`
/// already logged `end_turn` while the steer prompt is still in flight) must keep the turn open
/// until the steer finishes, rather than closing the turn on adoption and burying the reply inside
/// an unclosed `background_turn`.
#[tokio::test]
async fn antigravity_restart_after_steer_handoff_keeps_turn_open() {
    let mut daemon = agy_daemon("agy-handoff-pre");
    let session = new_session(&daemon).await;

    let mut base = daemon.rpc().await;
    base.send(
        "session/prompt",
        json!({"sessionId": session, "prompt": [{"type": "text", "text": "go"}]}),
    )
    .await;
    daemon.wait_event(&session, "base prompt working", |e| chunk(e, "working"));

    let mut steer1 = daemon.rpc().await;
    steer1
        .send(
            "session/prompt",
            json!({
                "sessionId": session,
                "prompt": [{"type": "text", "text": "steer-one"}],
                "_meta": {"acpmux": {"steer": true, "promptId": "p-steer-1"}}
            }),
        )
        .await;
    // Wait until fake_agy resolves the initial prompt with its early handoff `end_turn`.
    daemon.wait_event(&session, "early handoff end_turn response", |e| {
        e["dir"] == "in"
            && e["kind"] == "response"
            && e["msg"].pointer("/result/stopReason").and_then(Value::as_str) == Some("end_turn")
    });

    // Kill and restart the daemon while steer-one is still unanswered.
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    daemon.sigkill();
    drop((base, steer1));
    daemon.start();
    daemon.wait_event(&session, "host_adopted", |e| e["kind"] == "host_adopted");
    assert!(alive(harness_pid), "the agent died with the restart");
    until_turn_restored(&daemon, &session).await;

    // Allow recovery to settle and verify the turn did NOT end prematurely on adoption.
    tokio::time::sleep(Duration::from_millis(250)).await;
    let early_ends = kind_events(&daemon, &session, "turn_end");
    assert!(
        early_ends.is_empty(),
        "adoption ended the Antigravity turn early while steer-one was still in flight: {early_ends:#?}"
    );

    // Send a finishing steer: fake_agy resolves steer-one and streams the final reply on steer-two.
    let mut steer2 = daemon.rpc().await;
    steer2
        .send(
            "session/prompt",
            json!({
                "sessionId": session,
                "prompt": [{"type": "text", "text": "steer-two FINISH"}],
                "_meta": {"acpmux": {"steer": true, "promptId": "p-steer-2"}}
            }),
        )
        .await;
    daemon.wait_event(&session, "final reply chunk", |e| {
        done_chunk(e, ",steer-one,steer-two FINISH")
    });
    let ended = wait_turn_result(&daemon, &session);
    assert_eq!(ended.len(), 1, "expected exactly one turn_result: {ended:#?}");
    assert_eq!(ended[0]["msg"]["status"], "completed", "{:#?}", ended[0]);

    let bg = kind_events(&daemon, &session, "background_turn");
    assert!(
        bg.is_empty(),
        "reply to in-flight Antigravity steer must stay inside the turn, not open background_turn: {bg:#?}"
    );
    let reply_seq = daemon
        .events(&session)
        .into_iter()
        .find(|e| done_chunk(e, ",steer-one,steer-two FINISH"))
        .expect("final reply chunk logged")["seq"]
        .as_u64()
        .unwrap();
    let result_seq = ended[0]["seq"].as_u64().unwrap();
    assert!(
        reply_seq < result_seq,
        "reply (seq {reply_seq}) must arrive before turn_result (seq {result_seq})"
    );
}

/// Steering an Antigravity turn AFTER a daemon restart (`host_adopted`) must still treat the
/// recovered prompt's immediate `end_turn` response as a handoff to the new steer rather than
/// ending the turn and stranding the steer's reply in an unclosed `background_turn`.
#[tokio::test]
async fn antigravity_steer_after_restart_keeps_turn_open() {
    let mut daemon = agy_daemon("agy-handoff-post");
    let session = new_session(&daemon).await;

    let mut base = daemon.rpc().await;
    base.send(
        "session/prompt",
        json!({"sessionId": session, "prompt": [{"type": "text", "text": "go"}]}),
    )
    .await;
    daemon.wait_event(&session, "base prompt working", |e| chunk(e, "working"));

    // Restart the daemon while the initial prompt is running (before any steer).
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    daemon.sigkill();
    drop(base);
    daemon.start();
    daemon.wait_event(&session, "host_adopted", |e| e["kind"] == "host_adopted");
    assert!(alive(harness_pid), "the agent died with the restart");
    until_turn_restored(&daemon, &session).await;

    // Now steer into the adopted turn: fake_agy resolves the original prompt immediately with
    // `end_turn` while holding the steer open.
    let mut steer1 = daemon.rpc().await;
    steer1
        .send(
            "session/prompt",
            json!({
                "sessionId": session,
                "prompt": [{"type": "text", "text": "steer-after-restart"}],
                "_meta": {"acpmux": {"steer": true, "promptId": "p-steer-post-1"}}
            }),
        )
        .await;
    daemon.wait_event(&session, "early handoff end_turn response", |e| {
        e["dir"] == "in"
            && e["kind"] == "response"
            && e["msg"].pointer("/result/stopReason").and_then(Value::as_str) == Some("end_turn")
    });
    tokio::time::sleep(Duration::from_millis(250)).await;
    let early_ends = kind_events(&daemon, &session, "turn_end");
    assert!(
        early_ends.is_empty(),
        "post-adoption steer closed the Antigravity turn on the earlier prompt's handoff end_turn: {early_ends:#?}"
    );

    // Finish the turn with a second steer and verify the reply stays inside the turn.
    let mut steer2 = daemon.rpc().await;
    steer2
        .send(
            "session/prompt",
            json!({
                "sessionId": session,
                "prompt": [{"type": "text", "text": "steer-finish FINISH"}],
                "_meta": {"acpmux": {"steer": true, "promptId": "p-steer-post-2"}}
            }),
        )
        .await;
    daemon.wait_event(&session, "final reply chunk", |e| {
        done_chunk(e, ",steer-after-restart,steer-finish FINISH")
    });
    let ended = wait_turn_result(&daemon, &session);
    assert_eq!(ended.len(), 1, "expected exactly one turn_result: {ended:#?}");
    assert_eq!(ended[0]["msg"]["status"], "completed", "{:#?}", ended[0]);

    let bg = kind_events(&daemon, &session, "background_turn");
    assert!(
        bg.is_empty(),
        "post-adoption steer reply must stay inside the turn, not open background_turn: {bg:#?}"
    );
    let reply_seq = daemon
        .events(&session)
        .into_iter()
        .find(|e| done_chunk(e, ",steer-after-restart,steer-finish FINISH"))
        .expect("final reply chunk logged")["seq"]
        .as_u64()
        .unwrap();
    let result_seq = ended[0]["seq"].as_u64().unwrap();
    assert!(
        reply_seq < result_seq,
        "reply (seq {reply_seq}) must arrive before turn_result (seq {result_seq})"
    );
}

/// Graceful daemon handoff (`--take-over` / SIGTERM) while an Antigravity steer is in flight after
/// the earlier prompt's handoff `end_turn` must NOT publish the fallback `end_turn` during
/// shutdown: the next daemon must adopt the open turn and stream the steer's reply inside it.
#[tokio::test]
async fn antigravity_graceful_takeover_after_steer_handoff_keeps_turn_open() {
    let mut daemon = agy_daemon("agy-handoff-takeover");
    let session = new_session(&daemon).await;

    let mut base = daemon.rpc().await;
    base.send(
        "session/prompt",
        json!({"sessionId": session, "prompt": [{"type": "text", "text": "go"}]}),
    )
    .await;
    daemon.wait_event(&session, "base prompt working", |e| chunk(e, "working"));

    let mut steer1 = daemon.rpc().await;
    steer1
        .send(
            "session/prompt",
            json!({
                "sessionId": session,
                "prompt": [{"type": "text", "text": "steer-takeover"}],
                "_meta": {"acpmux": {"steer": true, "promptId": "p-steer-to-1"}}
            }),
        )
        .await;
    daemon.wait_event(&session, "early handoff end_turn response", |e| {
        e["dir"] == "in"
            && e["kind"] == "response"
            && e["msg"].pointer("/result/stopReason").and_then(Value::as_str) == Some("end_turn")
    });

    // Graceful takeover (how live daemon upgrades restart acpmux).
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    drop((base, steer1));
    daemon.take_over();
    daemon.wait_event(&session, "host_adopted", |e| e["kind"] == "host_adopted");
    assert!(alive(harness_pid), "the agent died across graceful takeover");
    until_turn_restored(&daemon, &session).await;

    tokio::time::sleep(Duration::from_millis(250)).await;
    let early_ends = kind_events(&daemon, &session, "turn_end");
    assert!(
        early_ends.is_empty(),
        "graceful takeover ended the Antigravity turn early while steer-takeover was in flight: {early_ends:#?}"
    );

    let mut steer2 = daemon.rpc().await;
    steer2
        .send(
            "session/prompt",
            json!({
                "sessionId": session,
                "prompt": [{"type": "text", "text": "steer-takeover-end FINISH"}],
                "_meta": {"acpmux": {"steer": true, "promptId": "p-steer-to-2"}}
            }),
        )
        .await;
    daemon.wait_event(&session, "final reply chunk", |e| {
        done_chunk(e, ",steer-takeover,steer-takeover-end FINISH")
    });
    let ended = wait_turn_result(&daemon, &session);
    assert_eq!(ended.len(), 1, "expected exactly one turn_result: {ended:#?}");
    assert_eq!(ended[0]["msg"]["status"], "completed", "{:#?}", ended[0]);
    let bg = kind_events(&daemon, &session, "background_turn");
    assert!(
        bg.is_empty(),
        "reply after graceful takeover must stay inside the turn, not open background_turn: {bg:#?}"
    );
}
