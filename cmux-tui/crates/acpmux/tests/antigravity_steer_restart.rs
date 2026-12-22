//! Antigravity (`agy acp`) steers mid-turn by resolving the earlier `session/prompt` immediately
//! with `stopReason: "end_turn"` while continuing the running turn under the new steer prompt
//! (`hub/steer_end.rs` `HandoffSteer`). Across a daemon restart (`host_adopted`), the adopted
//! controller must neither treat that earlier handoff `end_turn` as the turn's end while a newer
//! steer is still unanswered, nor drop the recovered prompt out of `HandoffSteer` so that a
//! post-adoption steer ends the turn early and traps the real reply in an unclosed
//! `background_turn`.

#![cfg(unix)]

#[path = "support/daemon_env.rs"]
mod daemon_env;
const HERMETIC: daemon_env::Process = daemon_env::Process::deny();

use serde_json::{Value, json};
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::process::{Child, Stdio};
use std::time::{Duration, Instant};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt};

struct Daemon {
    child: Option<Child>,
    exe: PathBuf,
    home: PathBuf,
    socket: PathBuf,
}

impl Daemon {
    fn with_env(tag: &str, _policy: &str, _env: &[(&str, &str)]) -> Self {
        let home = std::env::temp_dir().join(format!("agy-steer-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&home);
        std::fs::create_dir_all(&home).unwrap();
        let socket = home.join("s.sock");
        let exe = daemon_env::bin().to_path_buf();
        Self { child: None, exe, home, socket }
    }

    fn start(&mut self) {
        self.start_with(&[]);
    }

    fn take_over(&mut self) {
        let mut old = self.child.take().expect("a daemon runs");
        self.start_with(&["--take-over"]);
        let status = old.wait().unwrap();
        assert!(status.success(), "the daemon taken over exited badly: {status}");
    }

    fn start_with(&mut self, extra: &[&str]) {
        assert!(self.child.is_none());
        let mut command = std::process::Command::new(&self.exe);
        daemon_env::apply(&mut command, &self.home, daemon_env::Agents::StandIn, &[]);
        command
            .args(["daemon", "run", "--listen", "127.0.0.1:0", "--ready-fd", "1", "--log", "warn"])
            .args(extra)
            .env("ACPMUX_HOME", &self.home)
            .env("ACPMUX_SOCKET", &self.socket)
            .env("ACPMUX_CATALOG_FETCH", "0")
            .env("ACPMUX_LOGIN_ENV", "0")
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit());
        let mut child = command.spawn().expect("start daemon");
        let mut stdout = BufReader::new(child.stdout.take().unwrap());
        let mut ready = String::new();
        while stdout.read_line(&mut ready).unwrap() > 0 && !ready.contains("\"ready\":true") {
            ready.clear();
        }
        assert!(ready.contains("\"ready\":true"), "daemon not ready");
        if let Some(bound) = serde_json::from_str::<Value>(&ready)
            .ok()
            .and_then(|v| v["socket"].as_str().map(PathBuf::from))
        {
            self.socket = bound;
        }
        self.child = Some(child);
    }

    fn sigkill(&mut self) {
        let mut child = self.child.take().unwrap();
        child.kill().unwrap();
        child.wait().unwrap();
    }

    fn sigterm(&mut self) {
        if let Some(mut child) = self.child.take() {
            // SAFETY: signalling this test's own child process.
            assert_eq!(unsafe { libc::kill(child.id() as i32, libc::SIGTERM) }, 0);
            let status = child.wait().unwrap();
            assert!(status.success(), "daemon exited badly on SIGTERM: {status}");
        }
    }

    async fn rpc(&self) -> Rpc {
        Rpc::connect(&self.socket).await
    }

    fn events(&self, session: &str) -> Vec<Value> {
        let dir = self.home.join("sessions").join(session).join("events");
        let mut files: Vec<PathBuf> = std::fs::read_dir(&dir)
            .map(|d| d.filter_map(|e| e.ok().map(|e| e.path())).collect())
            .unwrap_or_default();
        files.sort();
        files
            .iter()
            .flat_map(|f| {
                std::fs::read_to_string(f)
                    .unwrap_or_default()
                    .lines()
                    .map(str::to_owned)
                    .collect::<Vec<_>>()
            })
            .filter_map(|l| serde_json::from_str(&l).ok())
            .collect()
    }

    fn wait_event(&self, session: &str, what: &str, pred: impl Fn(&Value) -> bool) -> Value {
        let deadline = Instant::now() + Duration::from_secs(30);
        loop {
            if let Some(e) = self.events(session).into_iter().find(|e| pred(e)) {
                return e;
            }
            assert!(Instant::now() < deadline, "no {what} in the log: {:#?}", self.events(session));
            std::thread::sleep(Duration::from_millis(50));
        }
    }

    fn host_record(&self, session: &str) -> Value {
        let path = self.home.join("hosts").join(format!("{session}.json"));
        serde_json::from_slice(&std::fs::read(&path).expect("host record")).unwrap()
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        if let Some(mut child) = self.child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
        if let Ok(dir) = std::fs::read_dir(self.home.join("hosts")) {
            for path in dir.filter_map(|e| e.ok().map(|e| e.path())) {
                if path.extension().and_then(|e| e.to_str()) != Some("json") {
                    continue;
                }
                if let Ok(r) =
                    serde_json::from_slice::<Value>(&std::fs::read(&path).unwrap_or_default())
                {
                    for pid in
                        [r["harness_pid"].as_i64(), r["host_pid"].as_i64()].into_iter().flatten()
                    {
                        // SAFETY: process groups this test's daemon created.
                        unsafe { libc::killpg(pid as i32, libc::SIGKILL) };
                    }
                }
            }
        }
        let _ = std::fs::remove_dir_all(&self.home);
    }
}

struct Rpc {
    lines: tokio::io::Lines<tokio::io::BufReader<tokio::net::unix::OwnedReadHalf>>,
    wr: tokio::net::unix::OwnedWriteHalf,
    next: i64,
}

impl Rpc {
    async fn connect(path: &Path) -> Self {
        let s = tokio::net::UnixStream::connect(path).await.expect("connect to daemon socket");
        let (rd, wr) = s.into_split();
        Self { lines: tokio::io::BufReader::new(rd).lines(), wr, next: 0 }
    }

    async fn send(&mut self, method: &str, params: Value) -> i64 {
        self.next += 1;
        let line = json!({"jsonrpc": "2.0", "id": self.next, "method": method, "params": params});
        self.wr.write_all(format!("{line}\n").as_bytes()).await.unwrap();
        self.next
    }

    async fn call(&mut self, method: &str, params: Value) -> Value {
        let v = self.reply(method, params).await;
        assert!(v.get("error").is_none(), "{method} failed: {v}");
        v["result"].clone()
    }

    async fn reply(&mut self, method: &str, params: Value) -> Value {
        let id = self.send(method, params).await;
        loop {
            let line = tokio::time::timeout(Duration::from_secs(30), self.lines.next_line())
                .await
                .expect("daemon answered in time")
                .unwrap()
                .expect("daemon closed the socket");
            let v: Value = serde_json::from_str(&line).unwrap();
            if v.get("id") == Some(&json!(id)) {
                return v;
            }
        }
    }
}

fn alive(pid: i64) -> bool {
    // SAFETY: signal 0 only checks existence.
    let exists = unsafe { libc::kill(pid as i32, 0) == 0 };
    if !exists {
        return false;
    }
    let Ok(out) =
        std::process::Command::new("ps").args(["-o", "stat=", "-p", &pid.to_string()]).output()
    else {
        return true;
    };
    let stat = String::from_utf8_lossy(&out.stdout);
    let stat = stat.trim();
    !stat.is_empty() && !stat.starts_with('Z') && !stat.starts_with('X') && !stat.starts_with('E')
}

async fn new_session(daemon: &Daemon) -> String {
    let mut rpc = daemon.rpc().await;
    let r = rpc.call("session/new", json!({"cwd": "/tmp", "mcpServers": []})).await;
    r["sessionId"].as_str().unwrap().to_owned()
}

async fn until_turn_restored(daemon: &Daemon, session: &str) {
    let mut rpc = daemon.rpc().await;
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        let all = rpc.call("_acpmux/sessions", json!({})).await;
        let entry = all["sessions"]
            .as_array()
            .and_then(|all| all.iter().find(|s| s["sessionId"] == session))
            .cloned()
            .unwrap_or(Value::Null);
        if !entry["turn"].is_null() {
            return;
        }
        assert!(Instant::now() < deadline, "the adopted turn never ran again: {entry}");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

fn fake_agy() -> &'static str {
    acpmux::manifest_path("/tests/fake_agy.py")
}

fn agy_daemon(tag: &str) -> Daemon {
    steering_daemon(tag, "1")
}

fn agy_daemon_with_env(tag: &str, extra_env: &[(&str, &str)]) -> Daemon {
    configured_daemon_with_env(tag, "1", false, extra_env)
}

fn steering_daemon(tag: &str, mode: &str) -> Daemon {
    configured_daemon(tag, mode, false)
}

fn configured_daemon(tag: &str, mode: &str, reachable: bool) -> Daemon {
    configured_daemon_with_env(tag, mode, reachable, &[])
}

fn configured_daemon_with_env(
    tag: &str,
    mode: &str,
    reachable: bool,
    extra_env: &[(&str, &str)],
) -> Daemon {
    let mut daemon = Daemon::with_env(tag, "approve-all", &[]);
    daemon.sigterm();
    let record = daemon.home.join("agy-record");
    let logs = daemon.home.join(".gemini/antigravity-cli/log");
    let mut argv = vec![
        "/usr/bin/env".to_owned(),
        format!("FAKE_AGY_RECORD={}", record.display()),
        format!("FAKE_AGY_LOGS={}", logs.display()),
        format!("FAKE_AGY_NO_LOG={}", if reachable { 0 } else { 1 }),
        format!("FAKE_AGY_FAIL_SECOND_MAIN_ONLY={}", u8::from(reachable)),
        format!("FAKE_AGY_STEER={mode}"),
    ];
    for (k, v) in extra_env {
        argv.push(format!("{k}={v}"));
    }
    argv.push("python3".to_owned());
    argv.push(fake_agy().to_owned());
    let mut profile = json!({"argv":argv});
    if reachable {
        profile["env"] = json!({"HOME":daemon.home});
    }
    std::fs::write(
        daemon.home.join("config.json"),
        json!({
            "harnesses": {"fakeagy": profile},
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

fn work_tool(e: &Value, id: &str) -> bool {
    e["kind"] == "tool_call"
        && e["msg"].pointer("/params/update/toolCallId").and_then(Value::as_str) == Some(id)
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
        json!({"sessionId": session, "prompt": [{"type": "text", "text": "go"}],"_meta":{"acpmux":{"promptId":"p-opening"}}}),
    )
    .await;
    daemon.wait_event(&session, "base prompt working", |e| work_tool(e, "work-1"));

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

    // The restored opening turn is visible, but the host is already
    // working on steer-one. A delayed Stop for "go" must not touch it.
    let mut control = daemon.rpc().await;
    let stop = control
        .reply(
            "session/cancel",
            json!({"sessionId":session,"_meta":{"acpmux":{"ifRunningPromptId":"p-opening"}}}),
        )
        .await;
    assert_eq!(stop["error"]["code"], -32030, "{stop}");
    assert!(
        !daemon
            .events(&session)
            .iter()
            .any(|e| e["kind"] == "prompt_stop_requested" || e["kind"] == "stopping")
    );

    // Wait for steer-one's work tool so the turn is in its steerable tool phase before steer-two.
    daemon.wait_event(&session, "steer-one working", |e| work_tool(e, "work-2"));
    let stale=control.reply("session/prompt",json!({
          "sessionId":session,"prompt":[{"type":"text","text":"do not deliver me"}],
          "_meta":{"acpmux":{"steer":true,"steerOnly":true,"promptId":"stale","ifRunningPromptId":"p-opening"}}
    })).await;
    assert_eq!(stale["error"]["data"]["reason"], "steer.unavailable", "{stale}");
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
    daemon.wait_event(&session, "base prompt working", |e| work_tool(e, "work-1"));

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

    daemon.wait_event(&session, "steer-after-restart working", |e| work_tool(e, "work-2"));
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
    daemon.wait_event(&session, "base prompt working", |e| work_tool(e, "work-1"));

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

    daemon.wait_event(&session, "steer-takeover working", |e| work_tool(e, "work-2"));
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
    let steer_reads: Vec<String> = kind_events(&daemon, &session, "steer_read")
        .into_iter()
        .filter_map(|e| e["msg"]["promptId"].as_str().map(str::to_owned))
        .collect();
    assert_eq!(
        steer_reads,
        vec!["p-steer-to-1", "p-steer-to-2"],
        "graceful takeover must preserve adopted steer promptId and emit steer_read once per handoff"
    );
}

/// Default mid-stream steer (`_meta.acpmux.steer: true`, no `sendNow`) over daemon RPC must steer
/// immediately into `agy acp` (no `queued` event) while keeping the in-flight streaming sentence in
/// one unbroken `reply_segment` and deferring `steer_read` until `cuts_reply`.
#[tokio::test]
async fn antigravity_default_mid_stream_steer_steers_and_keeps_reply_unbroken() {
    let daemon = agy_daemon_with_env(
        "agy-midstream-steer",
        &[("FAKE_AGY_STREAM_MODE", "midstream_handoff")],
    );
    let session = new_session(&daemon).await;

    let mut base = daemon.rpc().await;
    base.send(
        "session/prompt",
        json!({"sessionId": session, "prompt": [{"type": "text", "text": "go"}]}),
    )
    .await;
    daemon.wait_event(&session, "first streaming chunk", |e| {
        e["kind"] == "agent_message_chunk"
            && e["msg"]
                .pointer("/params/update/content/text")
                .and_then(Value::as_str)
                .is_some_and(|t| t.contains("0 µs guest CPU over"))
    });

    let mut steer = daemon.rpc().await;
    steer
        .send(
            "session/prompt",
            json!({
                "sessionId": session,
                "prompt": [{"type": "text", "text": "Annotation 1"}],
                "_meta": {"acpmux": {"steer": true, "promptId": "p-midstream-steer"}}
            }),
        )
        .await;
    let ended = wait_turn_result(&daemon, &session);
    assert_eq!(ended.len(), 1, "expected a single turn_result: {ended:#?}");
    assert_eq!(ended[0]["msg"]["status"], "completed", "{:#?}", ended[0]);

    let queued = kind_events(&daemon, &session, "queued");
    assert!(queued.is_empty(), "default mid-stream steer must not queue: {queued:#?}");

    let events = daemon.events(&session);
    let chunks: Vec<(u64, String)> = events
        .iter()
        .filter(|e| e["dir"] == "in" && e["kind"] == "agent_message_chunk")
        .map(|e| {
            let seq = e["seq"].as_u64().unwrap();
            let seg = e["msg"]
                .pointer("/params/_meta/acpmux/segment")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_owned();
            (seq, seg)
        })
        .collect();
    let steer_reads: Vec<(u64, String)> = kind_events(&daemon, &session, "steer_read")
        .into_iter()
        .map(|e| {
            (e["seq"].as_u64().unwrap(), e["msg"]["promptId"].as_str().unwrap_or("").to_owned())
        })
        .collect();
    assert_eq!(chunks.len(), 3, "expected 2 pre-cut chunks + 1 post-cut chunk: {chunks:#?}");
    assert_eq!(
        chunks[0].1, chunks[1].1,
        "in-flight sentence tail must keep the same reply_segment: {chunks:#?}"
    );
    assert_ne!(chunks[1].1, chunks[2].1, "post-cut steer reply must start a fresh reply_segment");
    assert_eq!(steer_reads.len(), 1, "expected one deferred steer_read: {steer_reads:#?}");
    assert_eq!(steer_reads[0].1, "p-midstream-steer");
    assert!(
        chunks[1].0 < steer_reads[0].0 && steer_reads[0].0 < chunks[2].0,
        "deferred steer_read must land after sentence tail and before steer reply: {chunks:#?} {steer_reads:#?}"
    );
}

#[tokio::test]
async fn guarded_yield_reaches_the_latest_antigravity_prompt() {
    yield_after_handoff(false).await;
}

#[tokio::test]
async fn guarded_yield_reaches_the_latest_antigravity_prompt_on_adoption() {
    yield_after_handoff(true).await;
}

async fn yield_after_handoff(restart: bool) {
    // A tool in flight is deliberately not a safe yield point. Model
    // streaming text and an explicit steer while that reply is open.
    let mut daemon = steering_daemon(if restart { "agy-yield-re" } else { "agy-yield" }, "text");
    let working = |e: &Value| {
        e["kind"] == "agent_message_chunk"
            && e["msg"].pointer("/params/update/content/text").and_then(Value::as_str)
                == Some("working")
    };
    let session = new_session(&daemon).await;
    let mut base = daemon.rpc().await;
    base.send(
        "session/prompt",
        json!({"sessionId":session,"prompt":[{"type":"text","text":"go"}]}),
    )
    .await;
    daemon.wait_event(&session, "initial reply", working);
    let mut steer = daemon.rpc().await;
    steer
        .send(
            "session/prompt",
            json!({"sessionId":session,"prompt":[{"type":"text","text":"new direction"}],
        "_meta":{"acpmux":{"steer":true,"steerOnly":true,"promptId":"p-yield"}}}),
        )
        .await;
    let early = daemon.wait_event(&session, "initial response", |e| {
        e["dir"] == "in"
            && e["kind"] == "response"
            && e["msg"].pointer("/result/stopReason").and_then(Value::as_str) == Some("end_turn")
    });
    daemon.wait_event(&session, "replacement reply", |e| {
        working(e) && e["seq"].as_u64() > early["seq"].as_u64()
    });
    if restart {
        daemon.sigkill();
        drop((base, steer));
        daemon.start();
        daemon.wait_event(&session, "host_adopted", |e| e["kind"] == "host_adopted");
        until_turn_restored(&daemon, &session).await;
    }
    let mut agent = daemon.rpc().await;
    let deadline = Instant::now() + Duration::from_secs(4);
    loop {
        let info = agent.call("_acpmux/info", json!({"sessionId":session})).await;
        let reply = agent
            .reply(
                "session/cancel",
                json!({"sessionId":session,
            "_meta":{"acpmux":{"ifTextAtRevision":info["lastSeq"]}}}),
            )
            .await;
        if reply.get("error").is_none() {
            break;
        }
        assert_eq!(reply["error"]["code"], -32030, "{reply}");
        assert!(Instant::now() < deadline, "latest text could not yield: {reply}");
        tokio::time::sleep(Duration::from_millis(60)).await;
    }
    let results = wait_turn_result(&daemon, &session);
    assert_eq!(results.len(), 1, "{results:?}");
    let ends = kind_events(&daemon, &session, "turn_end");
    assert_eq!(ends.len(), 1, "{ends:?}");
    assert!(ends[0].to_string().contains("cancelled"), "{ends:?}");
}

#[tokio::test]
async fn a_recovered_stop_never_cascades_on_antigravity_after_crash() {
    stop_across_crash(true).await;
}

#[tokio::test]
async fn a_recovered_stop_never_cascades_when_main_only_is_unavailable() {
    stop_across_crash(false).await;
}

async fn stop_across_crash(reachable: bool) {
    let mut daemon =
        configured_daemon(if reachable { "agy-main-crash" } else { "agy-no-main" }, "1", reachable);
    let session = new_session(&daemon).await;
    let mut base = daemon.rpc().await;
    base.send("session/prompt",json!({"sessionId":session,"prompt":[{"type":"text","text":"run"}],"_meta":{"acpmux":{"promptId":"p-exact"}}})).await;
    daemon.wait_event(&session, "working", |e| work_tool(e, "work-1"));
    let mut client = daemon.rpc().await;
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        let reply = client
            .reply(
                "session/cancel",
                json!({"sessionId":session,"_meta":{"acpmux":{"ifRunningPromptId":"p-exact"}}}),
            )
            .await;
        if reply["result"]["accepted"] == true {
            break;
        }
        assert_eq!(reply["error"]["code"], -32030, "{reply}");
        assert!(Instant::now() < deadline);
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    daemon.sigkill();
    drop((base, client));
    daemon.start();
    daemon.wait_event(&session, "adoption", |e| e["kind"] == "host_adopted");
    until_turn_restored(&daemon, &session).await;
    let mut control = daemon.rpc().await;
    control.call("session/cancel", json!({"sessionId":session})).await;
    let results = wait_turn_result(&daemon, &session);
    assert_eq!(results.len(), 1, "{results:?}");
    assert!(results[0].to_string().contains("cancelled"), "{results:?}");
    let record = daemon.home.join("agy-record");
    let writes =
        if record.exists() { std::fs::read_to_string(record).unwrap() } else { String::new() };
    assert_eq!(writes.lines().count(), usize::from(reachable), "{writes}");
    assert!(writes.lines().all(|line| line.starts_with("main_only ")), "{writes}");
    assert!(
        !daemon.events(&session).iter().any(|e| e["dir"] == "out" && e["kind"] == "session/cancel")
    );
    control.call("_acpmux/kill", json!({"sessionId":session})).await;
}
