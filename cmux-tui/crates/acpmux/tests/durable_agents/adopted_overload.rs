//! A turn an overload cuts after a daemon restart adopted it goes on by itself, once.
//!
//! Census of 2026-11-24 (overload-census): 22 chats on 9 lane VMs sat idle 12 to 366 minutes
//! after a 503 pool, 529 or 502 ended a turn the daemon had adopted across a restart
//! (`host_adopted` mid-turn in 20 of the 20 traced). The adopted turn's end continued nothing
//! (`hosts.rs`, "A recovered turn is not continued"), while the same error on a turn the daemon
//! started would have been retried. Leo: "i wonder what will happen with claudes on vms... do
//! they get stranded!?"
use super::*;

#[tokio::test]
async fn an_overload_after_a_restart_adopted_the_turn_goes_on_once() {
    let mut daemon = Daemon::new("adopted-overload", "approve-all");
    daemon.sigterm();
    std::fs::write(
        daemon.home.join("config.json"),
        json!({"harnesses": {"fake": {"argv": ["python3", FAKE]}},
            "defaultHarness": "fake", "permissionPolicy": "approve-all",
            "autoResumeDelaysMs": [50, 50]})
        .to_string(),
    )
    .unwrap();
    daemon.start();
    let session = new_session(&daemon).await;
    let gate = daemon.home.join("gate");
    make_fifo(&gate);
    let mut client = daemon.rpc().await;
    client
        .send(
            "session/prompt",
            json!({"sessionId": session,
                "prompt": [{"type": "text", "text": format!("overload-gate: {}", gate.display())}],
                "_meta": {"acpmux": {"promptId": "p-adopted"}}}),
        )
        .await;
    daemon.wait_event(&session, "before-gate chunk", |e| chunk(e, "before-gate"));
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();

    // The daemon restarts mid-turn; its agent host outlives it and the next daemon adopts it.
    daemon.sigkill();
    drop(client);
    assert!(alive(harness_pid), "the agent died with the daemon");
    daemon.start();
    daemon.wait_event(&session, "host_adopted", |e| e["kind"] == "host_adopted");
    // Only then the provider overloads.
    std::fs::write(&gate, b"go").unwrap();

    let cut = daemon.wait_event(&session, "the cut turn's result", |e| {
        e["kind"] == "turn_result" && e["msg"]["promptId"] == "p-adopted"
    });
    assert_eq!(cut["msg"]["status"], "failed", "{cut}");
    let scheduled = daemon.wait_event(&session, "its continuation scheduled", |e| {
        e["kind"] == "auto_resume_scheduled"
    });
    assert_eq!(scheduled["msg"]["reason"], "capacity", "{scheduled}");
    assert_eq!(scheduled["msg"]["promptId"], "p-adopted", "{scheduled}");
    assert_eq!(scheduled["msg"]["turnId"], cut["msg"]["turnId"], "{scheduled}");
    let resumed = daemon.wait_event(&session, "the continuation's result", |e| {
        e["kind"] == "turn_result" && e["msg"]["promptId"] == "p-adopted~resume-1"
    });
    assert_eq!(resumed["msg"]["status"], "completed", "{resumed}");

    tokio::time::sleep(Duration::from_millis(300)).await;
    let events = daemon.events(&session);
    let started: Vec<&str> = events
        .iter()
        .filter(|e| e["kind"] == "turn_started")
        .filter_map(|e| e["msg"]["promptId"].as_str())
        .collect();
    assert_eq!(started, ["p-adopted", "p-adopted~resume-1"], "one continuation, no repeat");
    assert!(
        !events
            .iter()
            .any(|e| e["kind"] == "auto_resume_settled" && e["msg"]["why"] == "not_retried"),
        "the adopted cut settled unretried"
    );
}

/// Review of #77642 at 1810c8a7, F1: a Web turn from paired machine D, which the daemon before the
/// update logged with D (`turn_started` `device`), adopted across the restart and then cut, goes
/// on for no machine, as the daemon before continued it. Never as D's: a Full-access machine, or
/// the owner's phone, would then carry it outside the chat's asking mode.
#[tokio::test]
async fn an_adopted_web_turns_continuation_names_no_machine() {
    let mut daemon = Daemon::new("adopted-web", "ask");
    daemon.sigterm();
    // Web turns run here: the folder is a Web root, trusted, in an asking mode.
    let roots = [daemon.home.clone(), std::fs::canonicalize(&daemon.home).unwrap()];
    std::fs::write(
        daemon.home.join("config.json"),
        json!({"harnesses": {"fake": {"argv": ["python3", FAKE]}},
            "defaultHarness": "fake", "permissionPolicy": "ask",
            "autoResumeDelaysMs": [50, 50], "webRoots": roots,
            "webAskingModes": {"fake": ["normal", "strict"]}})
        .to_string(),
    )
    .unwrap();
    let trusted: serde_json::Map<String, Value> =
        roots.iter().map(|r| (r.display().to_string(), json!("trusted"))).collect();
    std::fs::write(daemon.home.join("trust.json"), Value::Object(trusted).to_string()).unwrap();
    daemon.start();
    let session = new_session(&daemon).await;
    let gate = daemon.home.join("gate");
    make_fifo(&gate);
    let mut client = daemon.rpc().await;
    client
        .send(
            "session/prompt",
            json!({"sessionId": session,
                "prompt": [{"type": "text", "text": format!("overload-gate: {}", gate.display())}],
                "_meta": {"acpmux": {"promptId": "p-web"}}}),
        )
        .await;
    daemon.wait_event(&session, "before-gate chunk", |e| chunk(e, "before-gate"));
    daemon.sigkill();
    drop(client);
    // The turn as the daemon before the update logged a Web turn from paired machine D, in the
    // log's files (its journal written to them first).
    let _ = daemon.saved_meta_path(&session);
    let dir = daemon.home.join("sessions").join(&session).join("events");
    let mut rewritten = 0;
    for file in std::fs::read_dir(&dir).unwrap().filter_map(|e| e.ok().map(|e| e.path())) {
        let text = std::fs::read_to_string(&file).unwrap();
        let lines: Vec<String> = text
            .lines()
            .map(|line| match serde_json::from_str::<Value>(line) {
                Ok(mut e) if e["kind"] == "turn_started" && e["msg"]["promptId"] == "p-web" => {
                    rewritten += 1;
                    e["msg"]["control"] = json!("web");
                    e["msg"]["device"] = json!("dv-machine-d");
                    e["msg"]["trustGate"] = json!(true);
                    e.to_string()
                }
                _ => line.to_owned(),
            })
            .collect();
        std::fs::write(&file, lines.join("\n") + "\n").unwrap();
    }
    assert_eq!(rewritten, 1, "the turn's start is logged once");
    daemon.start();
    daemon.wait_event(&session, "host_adopted", |e| e["kind"] == "host_adopted");
    std::fs::write(&gate, b"go").unwrap();

    let cut = daemon.wait_event(&session, "the cut turn's result", |e| {
        e["kind"] == "turn_result" && e["msg"]["promptId"] == "p-web"
    });
    assert_eq!(cut["msg"]["status"], "failed", "{cut}");
    let resumed = daemon.wait_event(&session, "the continuation's start or refusal", |e| {
        matches!(e["kind"].as_str(), Some("turn_started" | "prompt_refused"))
            && e["msg"]["promptId"] == "p-web~resume-1"
    });
    assert_eq!(resumed["kind"], "turn_started", "{resumed}");
    assert_eq!(resumed["msg"]["control"], "web", "{resumed}");
    assert_eq!(resumed["msg"]["device"], Value::Null, "it went on as D's: {resumed}");
}
