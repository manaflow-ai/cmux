//! End-to-end tests for `_acpmux/compact_hint` (`hub/compact_hint.rs`):
//! - idle hint compacts immediately and delivers HTTP `ackUrl` callback
//! - mid-turn hint runs at the turn boundary ahead of queued user prompts
//! - duplicate `hintId` is idempotently deduplicated
//! - lookup by `agentSessionId` works
//! - hint arriving during a manual `/compact` attaches without stacking a second compaction
//! - failed `/compact` emits `compaction_ack` (`failed`), does not auto-resume, and unblocks queue
//! - transient 503 on `ackUrl` retries once
//! - SSRF `ackUrl` and `Origin::Web` callers are rejected
#![cfg(unix)]

#[path = "support/daemon_env.rs"]
mod daemon_env;
const HERMETIC: daemon_env::Process = daemon_env::Process::stand_in();

use acpmux::config::{Config, StoreMode};
use acpmux::hub::Hub;
use acpmux::rpc::Message;
use acpmux::server::{Origin, serve_connection_with};
use serde_json::{Value, json};
use std::path::Path;
use std::sync::{Arc, Mutex as StdMutex};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::sync::mpsc;

const FAKE_CLAUDE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_claude.py");

struct Client(mpsc::Sender<String>, mpsc::Receiver<String>, i64);

impl Client {
    async fn new(hub: &Arc<Hub>, origin: Origin) -> Self {
        let (in_tx, in_rx) = mpsc::channel(64);
        let (out_tx, out_rx) = mpsc::channel(4096);
        tokio::spawn(serve_connection_with(hub.clone(), in_rx, out_tx, origin));
        Client(in_tx, out_rx, 0)
    }

    async fn call(&mut self, m: &str, params: Value) -> Result<Value, Value> {
        self.2 += 1;
        let id = self.2;
        self.0.send(Message::request(id, m, params).to_line()).await.unwrap();
        loop {
            let line = tokio::time::timeout(Duration::from_secs(30), self.1.recv())
                .await
                .unwrap()
                .unwrap();
            let v: Value = serde_json::from_str(&line).unwrap();
            if v.get("id") == Some(&json!(id)) {
                if let Some(err) = v.get("error") {
                    return Err(err.clone());
                }
                return Ok(v["result"].clone());
            }
        }
    }

    async fn ok(&mut self, m: &str, params: Value) -> Value {
        self.call(m, params).await.unwrap_or_else(|e| panic!("{m} failed: {e}"))
    }
}

/// Start a minimal loopback HTTP server that records JSON POST bodies.
/// If `fail_first_with_503` is true, the first request returns HTTP 503 and subsequent ones 200.
async fn spawn_ack_server(
    fail_first_with_503: bool,
) -> (String, Arc<StdMutex<Vec<Value>>>, Arc<std::sync::atomic::AtomicUsize>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let bodies = Arc::new(StdMutex::new(Vec::new()));
    let hits = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let bodies_bg = Arc::clone(&bodies);
    let hits_bg = Arc::clone(&hits);
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            let bodies_bg = Arc::clone(&bodies_bg);
            let hits_bg = Arc::clone(&hits_bg);
            tokio::spawn(async move {
                let mut buf = Vec::new();
                let mut tmp = [0u8; 4096];
                let mut header_end = None;
                let mut content_len = 0usize;
                loop {
                    let n = match stream.read(&mut tmp).await {
                        Ok(0) | Err(_) => break,
                        Ok(n) => n,
                    };
                    buf.extend_from_slice(&tmp[..n]);
                    if header_end.is_none()
                        && let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n")
                    {
                        header_end = Some(pos + 4);
                        let headers = String::from_utf8_lossy(&buf[..pos]);
                        for line in headers.lines() {
                            if let Some((k, v)) = line.split_once(':')
                                && k.eq_ignore_ascii_case("content-length")
                            {
                                content_len = v.trim().parse().unwrap_or(0);
                            }
                        }
                    }
                    if let Some(end) = header_end
                        && buf.len() >= end + content_len
                    {
                        break;
                    }
                }
                let hit = hits_bg.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                if let Some(end) = header_end
                    && let Ok(val) = serde_json::from_slice::<Value>(&buf[end..])
                {
                    bodies_bg.lock().unwrap().push(val);
                }
                let resp = if fail_first_with_503 && hit == 0 {
                    "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                } else {
                    "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
                };
                let _ = stream.write_all(resp.as_bytes()).await;
            });
        }
    });
    (format!("http://127.0.0.1:{}/ack", addr.port()), bodies, hits)
}

fn user_prompts(hub: &Hub, id: &str) -> Vec<(String, Option<String>)> {
    hub.events(id, 0, 10_000)
        .unwrap()
        .into_iter()
        .filter(|e| e.kind == "user_message")
        .map(|e| {
            let text = e.msg["text"].as_str().unwrap_or_default().to_owned();
            let kind = e.msg.pointer("/_meta/provenance/kind").and_then(Value::as_str);
            (text, kind.map(str::to_owned))
        })
        .collect()
}

fn compaction_acks(hub: &Hub, id: &str) -> Vec<Value> {
    hub.events(id, 0, 10_000)
        .unwrap()
        .into_iter()
        .filter(|e| e.kind == "compaction_ack")
        .map(|e| e.msg)
        .collect()
}

async fn settle_until(cap: Duration, done: impl Fn() -> bool) {
    let deadline = std::time::Instant::now() + cap;
    while !done() && std::time::Instant::now() < deadline {
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

fn make_hub(root: &Path, extra_env: Value) -> Arc<Hub> {
    let mut env = json!({"CLAUDE_CONFIG_DIR": root.join("claude")});
    if let (Some(dst), Some(src)) = (env.as_object_mut(), extra_env.as_object()) {
        for (k, v) in src {
            dst.insert(k.clone(), v.clone());
        }
    }
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {
            "claude": {
                "kind": "claude-stdio",
                "argv": ["python3", FAKE_CLAUDE],
                "env": env,
            }
        },
        "defaultHarness": "claude",
        "permissionPolicy": "approve-all",
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = acpmux::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    hub.set_idle_child(None);
    hub
}

#[tokio::test]
async fn external_compaction_hints_handle_turn_boundaries_dedup_manual_attach_failures_and_acks() {
    let root = std::env::temp_dir().join(format!("acpmux-compact-hint-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(root.join("claude")).unwrap();
    let compact_fails = root.join("compact-fails");
    let compact_hold = root.join("compact-hold");
    let hub = make_hub(
        &root,
        json!({
            "FAKE_CLAUDE_COMPACT_FAIL_IF": compact_fails,
            "FAKE_CLAUDE_COMPACT_HOLD": compact_hold,
        }),
    );

    let mut c = Client::new(&hub, Origin::Local).await;
    let mut web = Client::new(&hub, Origin::Web).await;
    let new = json!({"cwd": std::env::temp_dir(), "mcpServers": []});
    let prompt =
        |id: &str, text: &str| json!({"sessionId": id, "prompt": [{"type": "text", "text": text}]});

    // 1. Idle hint compacts immediately, supports custom prompt, delivers ackUrl (with 503 retry),
    //    and deduplicates duplicate hintId.
    let (ack_url_retry, ack_bodies_retry, ack_hits_retry) = spawn_ack_server(true).await;
    let idle = c.ok("session/new", new.clone()).await["sessionId"].as_str().unwrap().to_owned();
    c.ok("session/prompt", prompt(&idle, "hello")).await;

    let res = c
        .ok(
            "_acpmux/compact_hint",
            json!({
                "sessionId": idle,
                "hintId": "hint-idle-1",
                "reason": "account_rotation",
                "headroomPct": 8.5,
                "prompt": "preserve open diff",
                "ackUrl": ack_url_retry,
            }),
        )
        .await;
    assert_eq!(res["status"], "scheduled");

    settle_until(Duration::from_secs(20), || {
        !compaction_acks(&hub, &idle).is_empty()
            && ack_hits_retry.load(std::sync::atomic::Ordering::SeqCst) >= 2
    })
    .await;

    let ran = user_prompts(&hub, &idle);
    assert_eq!(
        ran.last(),
        Some(&("/compact preserve open diff".to_owned(), Some("compact_hint".to_owned()))),
        "idle hint should run custom /compact: {ran:?}"
    );
    let acks = compaction_acks(&hub, &idle);
    assert_eq!(acks.len(), 1, "{acks:?}");
    assert_eq!(acks[0]["hintId"], "hint-idle-1");
    assert_eq!(acks[0]["status"], "completed");
    assert_eq!(acks[0]["reason"], "account_rotation");
    assert_eq!(
        ack_hits_retry.load(std::sync::atomic::Ordering::SeqCst),
        2,
        "transient 503 must trigger one retry"
    );
    let posted = ack_bodies_retry.lock().unwrap().clone();
    assert_eq!(posted.last().unwrap()["hintId"], "hint-idle-1");
    assert_eq!(posted.last().unwrap()["status"], "completed");
    assert_eq!(posted.last().unwrap()["sessionId"], idle);

    // Duplicate hintId is idempotently deduplicated.
    let dup = c
        .ok("_acpmux/compact_hint", json!({"sessionId": idle, "hintId": "hint-idle-1"}))
        .await;
    assert_eq!(dup["status"], "duplicate");

    // 2. Lookup by harness `agentSessionId` works.
    let (ack_url_agent, ack_bodies_agent, _) = spawn_ack_server(false).await;
    let info = c.ok("_acpmux/info", json!({"sessionId": idle})).await;
    let agent_sid = info["agentSessionId"]
        .as_str()
        .expect("fake_claude sets agentSessionId")
        .to_owned();
    let by_agent = c
        .ok(
            "_acpmux/compact_hint",
            json!({
                "agentSessionId": agent_sid,
                "hintId": "hint-by-agent-sid",
                "ackUrl": ack_url_agent,
            }),
        )
        .await;
    assert_eq!(by_agent["sessionId"], idle);
    settle_until(Duration::from_secs(20), || {
        compaction_acks(&hub, &idle).len() >= 2 && !ack_bodies_agent.lock().unwrap().is_empty()
    })
    .await;
    let posted_agent = ack_bodies_agent.lock().unwrap().clone();
    assert_eq!(posted_agent[0]["agentSessionId"], agent_sid);
    assert_eq!(posted_agent[0]["status"], "completed");

    // 3. Mid-turn hint runs at the turn boundary AHEAD of queued user prompts.
    let (ack_url_mid, ack_bodies_mid, _) = spawn_ack_server(false).await;
    let mid = c.ok("session/new", new.clone()).await["sessionId"].as_str().unwrap().to_owned();
    let gate_prefix = root.join("mid-turn-gate");
    let gate_prompt = format!("gated: {}", gate_prefix.display());

    // Start Turn 1 (held open by gate_prefix.1).
    let mut c_t1 = Client::new(&hub, Origin::Local).await;
    let mid_t1 = mid.clone();
    let t1_task = tokio::spawn(async move {
        c_t1.ok("session/prompt", json!({"sessionId": mid_t1, "prompt": [{"type": "text", "text": gate_prompt}]})).await
    });
    settle_until(Duration::from_secs(10), || hub.resolve(&mid).unwrap().turn().is_some()).await;
    assert!(hub.resolve(&mid).unwrap().turn().is_some(), "Turn 1 should be active");

    // Queue User Prompt 2 behind Turn 1.
    let mut c_t2 = Client::new(&hub, Origin::Local).await;
    let mid_t2 = mid.clone();
    let t2_task = tokio::spawn(async move {
        c_t2.ok("session/prompt", json!({"sessionId": mid_t2, "prompt": [{"type": "text", "text": "after-compact-prompt"}]})).await
    });
    settle_until(Duration::from_secs(10), || hub.resolve(&mid).unwrap().queued() >= 1).await;

    // Deliver compaction hint mid-turn.
    let mid_hint = c
        .ok(
            "_acpmux/compact_hint",
            json!({
                "sessionId": mid,
                "hintId": "hint-mid-1",
                "reason": "context_pressure",
                "ackUrl": ack_url_mid,
            }),
        )
        .await;
    assert_eq!(mid_hint["status"], "queued_for_turn_boundary");

    // Release Turn 1 cleanly.
    std::fs::write(format!("{}.1", gate_prefix.display()), "end").unwrap();
    t1_task.await.unwrap();
    t2_task.await.unwrap();

    settle_until(Duration::from_secs(20), || {
        !compaction_acks(&hub, &mid).is_empty() && !ack_bodies_mid.lock().unwrap().is_empty()
    })
    .await;

    let mid_prompts: Vec<String> = user_prompts(&hub, &mid).into_iter().map(|(t, _)| t).collect();
    let compact_idx = mid_prompts
        .iter()
        .position(|t| t == "/compact")
        .unwrap_or_else(|| panic!("expected /compact in {mid_prompts:?}"));
    let queued_idx = mid_prompts
        .iter()
        .position(|t| t == "after-compact-prompt")
        .unwrap_or_else(|| panic!("expected after-compact-prompt in {mid_prompts:?}"));
    assert!(
        compact_idx < queued_idx,
        "mid-turn compaction hint must run BEFORE queued prompt: {mid_prompts:?}"
    );
    assert_eq!(ack_bodies_mid.lock().unwrap()[0]["status"], "completed");

    // 4. Hint arriving during a manual `/compact` attaches without stacking a second compaction.
    let (ack_url_manual, ack_bodies_manual, _) = spawn_ack_server(false).await;
    let manual = c.ok("session/new", new.clone()).await["sessionId"].as_str().unwrap().to_owned();
    c.ok("session/prompt", prompt(&manual, "warm")).await;
    std::fs::write(&compact_hold, "hold").unwrap();
    let mut c_man = Client::new(&hub, Origin::Local).await;
    let manual_clone = manual.clone();
    let man_task = tokio::spawn(async move {
        c_man
            .ok("session/prompt", json!({"sessionId": manual_clone, "prompt": [{"type": "text", "text": "/compact"}]}))
            .await
    });
    // Wait until the manual `/compact` turn is active.
    settle_until(Duration::from_secs(10), || {
        hub.resolve(&manual)
            .unwrap()
            .turn()
            .is_some_and(|t| t.prompt_preview.trim().starts_with("/compact"))
    })
    .await;

    let attached = c
        .ok(
            "_acpmux/compact_hint",
            json!({
                "sessionId": manual,
                "hintId": "hint-attach-manual",
                "ackUrl": ack_url_manual,
            }),
        )
        .await;
    assert_eq!(attached["status"], "attached");

    // Release manual `/compact`.
    let _ = std::fs::remove_file(&compact_hold);
    man_task.await.unwrap();

    settle_until(Duration::from_secs(20), || {
        !compaction_acks(&hub, &manual).is_empty() && !ack_bodies_manual.lock().unwrap().is_empty()
    })
    .await;
    let manual_compacts =
        user_prompts(&hub, &manual).into_iter().filter(|(t, _)| t.starts_with("/compact")).count();
    assert_eq!(manual_compacts, 1, "must not stack a second /compact");
    assert_eq!(ack_bodies_manual.lock().unwrap()[0]["hintId"], "hint-attach-manual");
    assert_eq!(ack_bodies_manual.lock().unwrap()[0]["status"], "completed");

    // 5. Failed mid-turn `/compact` emits `failed` ack, does NOT auto-resume, and does NOT hold
    //    an already-queued user prompt behind it (`pause_queue` skipped for hint compactions).
    std::fs::write(&compact_fails, "").unwrap();
    let (ack_url_fail, ack_bodies_fail, _) = spawn_ack_server(false).await;
    let failed = c.ok("session/new", new.clone()).await["sessionId"].as_str().unwrap().to_owned();
    let fail_gate = root.join("fail-turn-gate");
    let fail_gate_prompt = format!("gated: {}", fail_gate.display());
    let mut c_ft1 = Client::new(&hub, Origin::Local).await;
    let failed_t1 = failed.clone();
    let ft1_task = tokio::spawn(async move {
        c_ft1
            .ok("session/prompt", json!({"sessionId": failed_t1, "prompt": [{"type": "text", "text": fail_gate_prompt}]}))
            .await
    });
    settle_until(Duration::from_secs(10), || hub.resolve(&failed).unwrap().turn().is_some()).await;
    let mut c_ft2 = Client::new(&hub, Origin::Local).await;
    let failed_t2 = failed.clone();
    let ft2_task = tokio::spawn(async move {
        c_ft2
            .ok("session/prompt", json!({"sessionId": failed_t2, "prompt": [{"type": "text", "text": "queued-behind-failed-compact"}]}))
            .await
    });
    settle_until(Duration::from_secs(10), || hub.resolve(&failed).unwrap().queued() >= 1).await;
    c.ok(
        "_acpmux/compact_hint",
        json!({
            "sessionId": failed,
            "hintId": "hint-fail-1",
            "ackUrl": ack_url_fail,
        }),
    )
    .await;
    std::fs::write(format!("{}.1", fail_gate.display()), "end").unwrap();
    ft1_task.await.unwrap();
    // Queued prompt must run without waiting for manual Resume after the failed hint compaction!
    tokio::time::timeout(Duration::from_secs(20), ft2_task)
        .await
        .expect("queued prompt behind failed hint compaction must not be held")
        .unwrap();
    settle_until(Duration::from_secs(20), || {
        !compaction_acks(&hub, &failed).is_empty() && !ack_bodies_fail.lock().unwrap().is_empty()
    })
    .await;
    let fail_acks = compaction_acks(&hub, &failed);
    assert_eq!(fail_acks[0]["status"], "failed");
    assert_eq!(ack_bodies_fail.lock().unwrap()[0]["status"], "failed");
    let auto_resumes = hub
        .events(&failed, 0, 10_000)
        .unwrap()
        .into_iter()
        .filter(|e| e.kind == "auto_resume_scheduled")
        .count();
    assert_eq!(auto_resumes, 0, "failed hint compaction must not auto-resume");
    let _ = std::fs::remove_file(&compact_fails);
    // Subsequent normal user prompt succeeds cleanly.
    c.ok("session/prompt", prompt(&failed, "after-failure")).await;

    // 6. Security: SSRF ackUrl and Origin::Web are rejected.
    let ssrf = c
        .call(
            "_acpmux/compact_hint",
            json!({"sessionId": idle, "hintId": "hint-ssrf", "ackUrl": "http://169.254.169.254/latest"}),
        )
        .await;
    assert!(ssrf.is_err(), "metadata IP ackUrl must be rejected");
    let web_res = web
        .call("_acpmux/compact_hint", json!({"sessionId": idle, "hintId": "hint-web"}))
        .await;
    assert!(web_res.is_err(), "Origin::Web must be refused");
}
